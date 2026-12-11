using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA integer comparison & ConditionalSelect optimizer.
    // Every transformation below is Z3-proven UNSAT over all 2^32 32-bit bitvectors
    // and native booleans {-1, 0}. Never touches FP32/FP64 comparisons or FP32 min/max/abs
    // (preserving IEEE-754 NaN and -0.0f semantics), never reassociates integer adds
    // (preserving dmsh_wide.py:_ADD), and preserves dmsh_rewrite.py:bit0_mask.
    static class ComparisonSelectOptimizer
    {
        public static bool RunPass(BasicBlock[] blocks)
        {
            bool modified = false;

            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                BasicBlock block = blocks[blkIndex];

                for (LinkedListNode<INode> node = block.Operations.First; node != null;)
                {
                    LinkedListNode<INode> next = node.Next;

                    if (node.Value is not Operation op || op.Dest == null || op.Dest.Type != OperandType.LocalVariable)
                    {
                        node = next;
                        continue;
                    }

                    if (op.Inst is Instruction.ConditionalSelect or (Instruction.FP32 | Instruction.ConditionalSelect))
                    {
                        if (SimplifyConditionalSelect(block, node, op))
                        {
                            modified = true;
                        }
                    }
                    else if (op.Inst is Instruction.Minimum or Instruction.Maximum or Instruction.MinimumU32 or Instruction.MaximumU32)
                    {
                        if (TryRecognizeClamp(block, node, op))
                        {
                            modified = true;
                        }
                    }
                    else if (op.Inst is Instruction.LogicalNot or Instruction.BitwiseNot)
                    {
                        if (TryInvertIntegerComparison(block, node, op))
                        {
                            modified = true;
                        }
                    }
                    else if (IsIntegerRelationalCompare(op.Inst))
                    {
                        if (TrySimplifyBoundaryCompare(block, node, op))
                        {
                            modified = true;
                        }
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static bool SimplifyConditionalSelect(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            if (op.SourcesCount != 3)
            {
                return false;
            }

            bool modified = false;

            Operand cond = UnwrapCopy(op.GetSource(0));
            Operand src1 = UnwrapCopy(op.GetSource(1));
            Operand src2 = UnwrapCopy(op.GetSource(2));

            if (op.Inst == Instruction.ConditionalSelect &&
                cond != null &&
                cond.Type == OperandType.LocalVariable &&
                cond.AsgOp is Operation cmpOp &&
                cmpOp.SourcesCount == 2)
            {
                // Rule 1: Integer Min/Max idiom recognition (ISETP + SEL -> Minimum/Maximum[*U32]).
                if (IsIntegerRelationalCompare(cmpOp.Inst))
                {
                    Operand a = UnwrapCopy(cmpOp.GetSource(0));
                    Operand b = UnwrapCopy(cmpOp.GetSource(1));

                    bool direct = SameBitExactOperand(src1, a) && SameBitExactOperand(src2, b);
                    bool swapped = !direct && SameBitExactOperand(src1, b) && SameBitExactOperand(src2, a);

                    if ((direct || swapped) && IsSafeValueOperand(src1) && IsSafeValueOperand(src2))
                    {
                        bool cmpIsLess = cmpOp.Inst is
                            Instruction.CompareLess or
                            Instruction.CompareLessOrEqual or
                            Instruction.CompareLessU32 or
                            Instruction.CompareLessOrEqualU32;

                        bool isUnsigned = cmpOp.Inst is
                            Instruction.CompareLessU32 or
                            Instruction.CompareLessOrEqualU32 or
                            Instruction.CompareGreaterU32 or
                            Instruction.CompareGreaterOrEqualU32;

                        bool pickMin = direct ? cmpIsLess : !cmpIsLess;

                        Instruction minMaxInst = (pickMin, isUnsigned) switch
                        {
                            (true, false) => Instruction.Minimum,
                            (false, false) => Instruction.Maximum,
                            (true, true) => Instruction.MinimumU32,
                            (false, true) => Instruction.MaximumU32,
                        };

                        EmitBeforeAndCopy(block, node, op, minMaxInst, src1, src2);
                        return true;
                    }

                    // Rule 5a: Signed integer Abs idiom: Select(x < 0, -x, x) -> Absolute(x) (SAbs).
                    if (cmpOp.Inst is Instruction.CompareLess or Instruction.CompareLessOrEqual or Instruction.CompareGreater or Instruction.CompareGreaterOrEqual)
                    {
                        Operand x = null;
                        bool isNegSide = false;

                        if (IsConst(b, 0) && a != null && a.Type != OperandType.Constant)
                        {
                            x = a;
                            isNegSide = cmpOp.Inst is Instruction.CompareLess or Instruction.CompareLessOrEqual;
                        }
                        else if (IsConst(a, 0) && b != null && b.Type != OperandType.Constant)
                        {
                            x = b;
                            isNegSide = cmpOp.Inst is Instruction.CompareGreater or Instruction.CompareGreaterOrEqual;
                        }

                        if (x != null && IsSafeValueOperand(x))
                        {
                            bool matched = isNegSide
                                ? SameBitExactOperand(src2, x) && IsIntNegOf(src1, x)
                                : SameBitExactOperand(src1, x) && IsIntNegOf(src2, x);

                            if (matched)
                            {
                                EmitBeforeAndCopy(block, node, op, Instruction.Absolute, x);
                                return true;
                            }
                        }
                    }
                }
                // Rule 2: Integer equality-pinned Select collapse (never FP32/FP64 due to -0.0f == +0.0f).
                else if (cmpOp.Inst == Instruction.CompareEqual)
                {
                    Operand a = UnwrapCopy(cmpOp.GetSource(0));
                    Operand b = UnwrapCopy(cmpOp.GetSource(1));

                    if ((SameBitExactOperand(src1, a) && SameBitExactOperand(src2, b)) ||
                        (SameBitExactOperand(src1, b) && SameBitExactOperand(src2, a)))
                    {
                        op.TurnIntoCopy(src2);
                        return true;
                    }

                    if (TrySplitOpAndConst(cmpOp, out Operand nonConst, out int k) &&
                        SameBitExactOperand(src1, nonConst))
                    {
                        ReplaceSource(op, 1, Const(k));
                        src1 = UnwrapCopy(op.GetSource(1));
                        modified = true;
                    }
                }
                else if (cmpOp.Inst == Instruction.CompareNotEqual)
                {
                    Operand a = UnwrapCopy(cmpOp.GetSource(0));
                    Operand b = UnwrapCopy(cmpOp.GetSource(1));

                    if ((SameBitExactOperand(src1, a) && SameBitExactOperand(src2, b)) ||
                        (SameBitExactOperand(src1, b) && SameBitExactOperand(src2, a)))
                    {
                        op.TurnIntoCopy(src1);
                        return true;
                    }

                    if (TrySplitOpAndConst(cmpOp, out Operand nonConst, out int k) &&
                        SameBitExactOperand(src2, nonConst))
                    {
                        ReplaceSource(op, 2, Const(k));
                        src2 = UnwrapCopy(op.GetSource(2));
                        modified = true;
                    }
                }
            }

            // Rule 5b: Single-use cross-condition Select merge (valid for both int and FP32 ConditionalSelect,
            // since OpSelect forwards raw unmodified bits). Preserves dmsh_rewrite.py:bit0_mask.
            if (!SameBitExactOperand(src1, src2) &&
                IsNativeBool(cond) &&
                !IsBit0Test(cond) &&
                IsSafeValueOperand(cond))
            {
                // Select(c1, a, Select(c2, a, b)) -> Select(c1 || c2, a, b)
                Operand rawSrc2 = op.GetSource(2);
                if (ReferenceEquals(src2, rawSrc2) &&
                    src2 != null &&
                    src2.Type == OperandType.LocalVariable &&
                    src2.AsgOp is Operation inner2 &&
                    !ReferenceEquals(inner2, op) &&
                    inner2.Inst == op.Inst &&
                    inner2.SourcesCount == 3 &&
                    inner2.Dest.UseOps.Count == 1)
                {
                    Operand c2 = UnwrapCopy(inner2.GetSource(0));
                    Operand innerA = UnwrapCopy(inner2.GetSource(1));
                    Operand innerB = UnwrapCopy(inner2.GetSource(2));

                    if (IsNativeBool(c2) &&
                        !IsBit0Test(c2) &&
                        IsSafeValueOperand(c2) &&
                        IsSafeValueOperand(innerB) &&
                        SameBitExactOperand(src1, innerA))
                    {
                        Operand cOr = Local();
                        Operation orOp = new(Instruction.LogicalOr, cOr, cond, c2);
                        block.Operations.AddBefore(node, orOp);
                        ReplaceSource(op, 0, cOr);
                        ReplaceSource(op, 2, innerB);
                        return true;
                    }
                }

                // Select(c1, Select(c2, a, b), b) -> Select(c1 && c2, a, b)
                Operand rawSrc1 = op.GetSource(1);
                if (ReferenceEquals(src1, rawSrc1) &&
                    src1 != null &&
                    src1.Type == OperandType.LocalVariable &&
                    src1.AsgOp is Operation inner1 &&
                    !ReferenceEquals(inner1, op) &&
                    inner1.Inst == op.Inst &&
                    inner1.SourcesCount == 3 &&
                    inner1.Dest.UseOps.Count == 1)
                {
                    Operand c2 = UnwrapCopy(inner1.GetSource(0));
                    Operand innerA = UnwrapCopy(inner1.GetSource(1));
                    Operand innerB = UnwrapCopy(inner1.GetSource(2));

                    if (IsNativeBool(c2) &&
                        !IsBit0Test(c2) &&
                        IsSafeValueOperand(c2) &&
                        IsSafeValueOperand(innerA) &&
                        SameBitExactOperand(src2, innerB))
                    {
                        Operand cAnd = Local();
                        Operation andOp = new(Instruction.LogicalAnd, cAnd, cond, c2);
                        block.Operations.AddBefore(node, andOp);
                        ReplaceSource(op, 0, cAnd);
                        ReplaceSource(op, 1, innerA);
                        return true;
                    }
                }
            }

            return modified;
        }

        // Rule 1b: Constant-bounded integer Clamp recognition:
        //   Min(Max(x, c_lo), c_hi) / Max(Min(x, c_hi), c_lo) -> Clamp(x, c_lo, c_hi) when c_lo <= c_hi
        //   (and U32 equivalents -> ClampU32 when (uint)c_lo <= (uint)c_hi; collapses to Const(c_lo) if equal).
        private static bool TryRecognizeClamp(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            if (op.SourcesCount != 2)
            {
                return false;
            }

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            if (!TrySplitLocalAndConst(s0, s1, out Operand innerVal, out int outerConst))
            {
                return false;
            }

            if (innerVal.AsgOp is not Operation innerOp || innerOp.SourcesCount != 2)
            {
                return false;
            }

            bool isMinOuter = op.Inst is Instruction.Minimum or Instruction.MinimumU32;
            bool isUnsigned = op.Inst is Instruction.MinimumU32 or Instruction.MaximumU32;

            Instruction expectedInner = (isMinOuter, isUnsigned) switch
            {
                (true, false) => Instruction.Maximum,
                (false, false) => Instruction.Minimum,
                (true, true) => Instruction.MaximumU32,
                (false, true) => Instruction.MinimumU32,
            };

            if (innerOp.Inst != expectedInner)
            {
                return false;
            }

            if (!TrySplitOpAndConst(innerOp, out Operand x, out int innerConst) || !IsSafeValueOperand(x))
            {
                return false;
            }

            int cLo = isMinOuter ? innerConst : outerConst;
            int cHi = isMinOuter ? outerConst : innerConst;

            bool validRange = isUnsigned ? (uint)cLo <= (uint)cHi : cLo <= cHi;
            if (!validRange)
            {
                return false;
            }

            if (cLo == cHi)
            {
                op.TurnIntoCopy(Const(cLo));
                return true;
            }

            bool directInner = ReferenceEquals(innerVal, op.GetSource(0)) || ReferenceEquals(innerVal, op.GetSource(1));
            if (!directInner || innerOp.Dest.UseOps.Count != 1)
            {
                return false;
            }

            Instruction clampInst = isUnsigned ? Instruction.ClampU32 : Instruction.Clamp;
            EmitBeforeAndCopy(block, node, op, clampInst, x, Const(cLo), Const(cHi));
            return true;
        }

        // Rule 3: Single-use integer LogicalNot(ICmp(a, b)) / BitwiseNot(ICmp(a, b)) -> InvICmp(a, b).
        // Never touches FP32/FP64 comparisons (NaN breaks inversion) and preserves bit0_mask.
        private static bool TryInvertIntegerComparison(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            if (op.SourcesCount != 1)
            {
                return false;
            }

            Operand rawSrc = op.GetSource(0);
            Operand src = UnwrapCopy(rawSrc);

            if (!ReferenceEquals(src, rawSrc) ||
                src == null ||
                src.Type != OperandType.LocalVariable ||
                src.AsgOp is not Operation cmpOp ||
                cmpOp.SourcesCount != 2 ||
                cmpOp.Dest.UseOps.Count != 1)
            {
                return false;
            }

            if ((cmpOp.Inst & (Instruction.FP32 | Instruction.FP64)) != 0 || !cmpOp.Inst.IsComparison())
            {
                return false;
            }

            if (IsBit0Test(src))
            {
                return false;
            }

            Operand a = UnwrapCopy(cmpOp.GetSource(0));
            Operand b = UnwrapCopy(cmpOp.GetSource(1));
            if (!IsSafeValueOperand(a) || !IsSafeValueOperand(b))
            {
                return false;
            }

            Instruction invInst = cmpOp.Inst switch
            {
                Instruction.CompareEqual => Instruction.CompareNotEqual,
                Instruction.CompareNotEqual => Instruction.CompareEqual,
                Instruction.CompareLess => Instruction.CompareGreaterOrEqual,
                Instruction.CompareGreaterOrEqual => Instruction.CompareLess,
                Instruction.CompareGreater => Instruction.CompareLessOrEqual,
                Instruction.CompareLessOrEqual => Instruction.CompareGreater,
                Instruction.CompareLessU32 => Instruction.CompareGreaterOrEqualU32,
                Instruction.CompareGreaterOrEqualU32 => Instruction.CompareLessU32,
                Instruction.CompareGreaterU32 => Instruction.CompareLessOrEqualU32,
                Instruction.CompareLessOrEqualU32 => Instruction.CompareGreaterU32,
                _ => Instruction.Count,
            };

            if (invInst == Instruction.Count)
            {
                return false;
            }

            EmitBeforeAndCopy(block, node, op, invInst, a, b);
            return true;
        }

        // Rule 4: Tautological & single-point boundary integer range comparisons.
        private static bool TrySimplifyBoundaryCompare(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            if (op.SourcesCount != 2)
            {
                return false;
            }

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            Operand x;
            int c;
            Instruction cmp;

            if (s1 != null && s1.Type == OperandType.Constant && s0 != null && s0.Type != OperandType.Constant)
            {
                x = s0;
                c = s1.Value;
                cmp = op.Inst;
            }
            else if (s0 != null && s0.Type == OperandType.Constant && s1 != null && s1.Type != OperandType.Constant)
            {
                x = s1;
                c = s0.Value;
                cmp = FlipRelationalCompare(op.Inst);
            }
            else
            {
                return false;
            }

            if (!IsSafeValueOperand(x))
            {
                return false;
            }

            switch (cmp)
            {
                // Unsigned U32 boundaries: [0, 0xFFFFFFFF (-1)]
                case Instruction.CompareLessU32 when c == 0:
                case Instruction.CompareGreaterU32 when c == -1:
                    op.TurnIntoCopy(Const(0));
                    return true;

                case Instruction.CompareGreaterOrEqualU32 when c == 0:
                case Instruction.CompareLessOrEqualU32 when c == -1:
                    op.TurnIntoCopy(Const(-1));
                    return true;

                case Instruction.CompareLessOrEqualU32 when c == 0:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareEqual, x, Const(0));
                    return true;

                case Instruction.CompareGreaterU32 when c == 0:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareNotEqual, x, Const(0));
                    return true;

                case Instruction.CompareGreaterOrEqualU32 when c == -1:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareEqual, x, Const(-1));
                    return true;

                case Instruction.CompareLessU32 when c == -1:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareNotEqual, x, Const(-1));
                    return true;

                // Signed S32 boundaries: [int.MinValue, int.MaxValue]
                case Instruction.CompareLess when c == int.MinValue:
                case Instruction.CompareGreater when c == int.MaxValue:
                    op.TurnIntoCopy(Const(0));
                    return true;

                case Instruction.CompareGreaterOrEqual when c == int.MinValue:
                case Instruction.CompareLessOrEqual when c == int.MaxValue:
                    op.TurnIntoCopy(Const(-1));
                    return true;

                case Instruction.CompareLessOrEqual when c == int.MinValue:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareEqual, x, Const(int.MinValue));
                    return true;

                case Instruction.CompareGreater when c == int.MinValue:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareNotEqual, x, Const(int.MinValue));
                    return true;

                case Instruction.CompareGreaterOrEqual when c == int.MaxValue:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareEqual, x, Const(int.MaxValue));
                    return true;

                case Instruction.CompareLess when c == int.MaxValue:
                    EmitBeforeAndCopy(block, node, op, Instruction.CompareNotEqual, x, Const(int.MaxValue));
                    return true;

                default:
                    return false;
            }
        }

        private static bool IsIntegerRelationalCompare(Instruction inst)
        {
            return inst is
                Instruction.CompareLess or
                Instruction.CompareLessOrEqual or
                Instruction.CompareGreater or
                Instruction.CompareGreaterOrEqual or
                Instruction.CompareLessU32 or
                Instruction.CompareLessOrEqualU32 or
                Instruction.CompareGreaterU32 or
                Instruction.CompareGreaterOrEqualU32;
        }

        private static Instruction FlipRelationalCompare(Instruction inst)
        {
            return inst switch
            {
                Instruction.CompareLess => Instruction.CompareGreater,
                Instruction.CompareGreater => Instruction.CompareLess,
                Instruction.CompareLessOrEqual => Instruction.CompareGreaterOrEqual,
                Instruction.CompareGreaterOrEqual => Instruction.CompareLessOrEqual,
                Instruction.CompareLessU32 => Instruction.CompareGreaterU32,
                Instruction.CompareGreaterU32 => Instruction.CompareLessU32,
                Instruction.CompareLessOrEqualU32 => Instruction.CompareGreaterOrEqualU32,
                Instruction.CompareGreaterOrEqualU32 => Instruction.CompareLessOrEqualU32,
                _ => inst,
            };
        }

        private static bool IsIntNegOf(Operand candidate, Operand x)
        {
            if (candidate == null ||
                candidate.Type != OperandType.LocalVariable ||
                candidate.AsgOp is not Operation negOp)
            {
                return false;
            }

            if (negOp.Inst == Instruction.Negate && negOp.SourcesCount == 1)
            {
                return SameBitExactOperand(UnwrapCopy(negOp.GetSource(0)), x);
            }

            if (negOp.Inst == Instruction.Subtract && negOp.SourcesCount == 2)
            {
                return IsConst(UnwrapCopy(negOp.GetSource(0)), 0) &&
                       SameBitExactOperand(UnwrapCopy(negOp.GetSource(1)), x);
            }

            // Two's-complement negation ~x + 1 (emitted by Ampere IADD3 Rd, RZ, -Ra, RZ).
            if (negOp.Inst == Instruction.Add && negOp.SourcesCount == 2)
            {
                Operand s0 = UnwrapCopy(negOp.GetSource(0));
                Operand s1 = UnwrapCopy(negOp.GetSource(1));
                return (IsConst(s1, 1) && IsBitwiseNotOf(s0, x)) ||
                       (IsConst(s0, 1) && IsBitwiseNotOf(s1, x));
            }

            return false;
        }

        private static bool IsBitwiseNotOf(Operand maybeNot, Operand target)
        {
            return maybeNot != null &&
                   maybeNot.Type == OperandType.LocalVariable &&
                   maybeNot.AsgOp is Operation notOp &&
                   notOp.Inst == Instruction.BitwiseNot &&
                   notOp.SourcesCount == 1 &&
                   SameBitExactOperand(UnwrapCopy(notOp.GetSource(0)), target);
        }

        private static bool TrySplitLocalAndConst(Operand s0, Operand s1, out Operand local, out int c)
        {
            if (s1 != null && s1.Type == OperandType.Constant && s0 != null && s0.Type == OperandType.LocalVariable)
            {
                local = s0;
                c = s1.Value;
                return true;
            }

            if (s0 != null && s0.Type == OperandType.Constant && s1 != null && s1.Type == OperandType.LocalVariable)
            {
                local = s1;
                c = s0.Value;
                return true;
            }

            local = null;
            c = 0;
            return false;
        }

        private static bool TrySplitOpAndConst(Operation op, out Operand x, out int c)
        {
            Operand a = UnwrapCopy(op.GetSource(0));
            Operand b = UnwrapCopy(op.GetSource(1));
            if (b != null && b.Type == OperandType.Constant && a != null && a.Type != OperandType.Constant)
            {
                x = a;
                c = b.Value;
                return true;
            }

            if (a != null && a.Type == OperandType.Constant && b != null && b.Type != OperandType.Constant)
            {
                x = b;
                c = a.Value;
                return true;
            }

            x = null;
            c = 0;
            return false;
        }

        private static bool IsNativeBool(Operand op, int depth = 0)
        {
            if (depth > 8)
            {
                return false;
            }

            op = UnwrapCopy(op);
            if (op == null || op.Type != OperandType.LocalVariable || op.AsgOp is not Operation def)
            {
                return false;
            }

            if (def.Inst.IsComparison() ||
                (def.Inst & Instruction.Mask) is
                    Instruction.IsNan or
                    Instruction.LogicalAnd or
                    Instruction.LogicalOr or
                    Instruction.LogicalExclusiveOr or
                    Instruction.LogicalNot or
                    Instruction.VoteAll or
                    Instruction.VoteAny or
                    Instruction.VoteAllEqual)
            {
                return true;
            }

            if (def.Inst == Instruction.BitwiseNot && def.SourcesCount == 1)
            {
                return IsNativeBool(def.GetSource(0), depth + 1);
            }

            if (def.Inst is Instruction.BitwiseAnd or Instruction.BitwiseOr or Instruction.BitwiseExclusiveOr &&
                def.SourcesCount == 2)
            {
                return IsNativeBoolOrConst(def.GetSource(0), depth + 1) &&
                       IsNativeBoolOrConst(def.GetSource(1), depth + 1);
            }

            return false;
        }

        private static bool IsNativeBoolOrConst(Operand op, int depth)
        {
            op = UnwrapCopy(op);
            return IsConst(op, 0) || IsConst(op, -1) || IsNativeBool(op, depth);
        }

        // Preserve dmsh_rewrite.py:bit0_mask (`(x & 1) != 0 ? -1 : 0`) to avoid Apple M3+ LLVM encode crashes.
        private static bool IsBit0Test(Operand cond)
        {
            cond = UnwrapCopy(cond);
            if (cond == null ||
                cond.Type != OperandType.LocalVariable ||
                cond.AsgOp is not Operation cmp ||
                cmp.Inst != Instruction.CompareNotEqual ||
                cmp.SourcesCount != 2)
            {
                return false;
            }

            Operand s0 = UnwrapCopy(cmp.GetSource(0));
            Operand s1 = UnwrapCopy(cmp.GetSource(1));

            Operand other;
            if (IsConst(s1, 0))
            {
                other = s0;
            }
            else if (IsConst(s0, 0))
            {
                other = s1;
            }
            else
            {
                return false;
            }

            if (other == null ||
                other.Type != OperandType.LocalVariable ||
                other.AsgOp is not Operation andOp ||
                andOp.Inst != Instruction.BitwiseAnd ||
                andOp.SourcesCount != 2)
            {
                return false;
            }

            return IsConst(UnwrapCopy(andOp.GetSource(0)), 1) || IsConst(UnwrapCopy(andOp.GetSource(1)), 1);
        }

        private static bool IsSafeValueOperand(Operand op)
        {
            return op != null && op.Type is OperandType.LocalVariable or OperandType.Constant or OperandType.ConstantBuffer;
        }

        private static bool SameBitExactOperand(Operand a, Operand b)
        {
            if (ReferenceEquals(a, b))
            {
                return a != null && a.Type != OperandType.Undefined;
            }

            return a != null &&
                   b != null &&
                   a.Type == b.Type &&
                   a.Type is OperandType.Constant or OperandType.ConstantBuffer &&
                   a.Value == b.Value;
        }

        private static bool IsConst(Operand op, int value)
        {
            return op != null && op.Type == OperandType.Constant && op.Value == value;
        }

        private static Operand UnwrapCopy(Operand op)
        {
            for (int depth = 0; depth < 16 && op is { Type: OperandType.LocalVariable, AsgOp: Operation asg } && asg.Inst == Instruction.Copy; depth++)
            {
                op = asg.GetSource(0);
            }

            return op;
        }

        private static void EmitBeforeAndCopy(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            Instruction newInst,
            Operand src)
        {
            Operand tmp = Local();
            Operation newOp = new(newInst, tmp, src);
            block.Operations.AddBefore(node, newOp);
            op.TurnIntoCopy(tmp);
        }

        private static void EmitBeforeAndCopy(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            Instruction newInst,
            Operand src0,
            Operand src1)
        {
            Operand tmp = Local();
            Operation newOp = new(newInst, tmp, src0, src1);
            block.Operations.AddBefore(node, newOp);
            op.TurnIntoCopy(tmp);
        }

        private static void EmitBeforeAndCopy(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            Instruction newInst,
            Operand src0,
            Operand src1,
            Operand src2)
        {
            Operand tmp = Local();
            Operation newOp = new(newInst, tmp, src0, src1, src2);
            block.Operations.AddBefore(node, newOp);
            op.TurnIntoCopy(tmp);
        }

        // Safe single-source update: Operand.UseOps is a HashSet<INode>, not a multiset,
        // so re-add op if oldSrc still appears at another source index of op.
        private static void ReplaceSource(Operation op, int idx, Operand newSrc)
        {
            Operand oldSrc = op.GetSource(idx);
            if (ReferenceEquals(oldSrc, newSrc))
            {
                return;
            }

            op.SetSource(idx, newSrc);

            if (oldSrc != null && oldSrc.Type == OperandType.LocalVariable)
            {
                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ReferenceEquals(op.GetSource(i), oldSrc))
                    {
                        oldSrc.UseOps.Add(op);
                        break;
                    }
                }
            }
        }
    }
}

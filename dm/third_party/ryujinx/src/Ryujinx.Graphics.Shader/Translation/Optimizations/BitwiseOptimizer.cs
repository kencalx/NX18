using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA bitwise, shift, integer-multiply, and integer min/max simplifier.
    // Every transformation below is Z3-proven UNSAT over all 2^32 32-bit bitvectors
    // and native booleans {-1, 0}. Never touches FP32/FP64 ops, never reassociates
    // integer adds (preserving dmsh_wide.py:_ADD), and preserves dmsh_rewrite.py:bit0_mask.
    static class BitwiseOptimizer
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

                    if (SimplifyBitwise(op))
                    {
                        modified = true;
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static bool SimplifyBitwise(Operation op)
        {
            if (op.SourcesCount != 2)
            {
                return false;
            }

            switch (op.Inst)
            {
                // Rule 1: Exact integer multiply by 0 -> 0 (NEVER FP32/FP64).
                case Instruction.Multiply:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (IsConst(s0, 0) || IsConst(s1, 0))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    return false;
                }

                // Rule 2 & Rule 3: BitwiseAnd nested constant masks, complement, and absorption.
                case Instruction.BitwiseAnd:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));

                    // Rule 3a: Complement law: x & ~x -> 0 (both orders).
                    if (IsBitwiseNotOf(s0, s1) || IsBitwiseNotOf(s1, s0))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    // Rule 3c: Absorption law: x & (x | y) -> x (all 4 operand orders).
                    if (IsBinaryOpContaining(s1, Instruction.BitwiseOr, s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsBinaryOpContaining(s0, Instruction.BitwiseOr, s1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    // Rule 2: Nested constant masks & cross-mask domination.
                    if (TrySplitLocalAndConst(s0, s1, out Operand innerVal, out int c2) &&
                        innerVal.AsgOp is Operation innerOp &&
                        innerOp.SourcesCount == 2)
                    {
                        if (innerOp.Inst == Instruction.BitwiseAnd &&
                            TrySplitOpAndConst(innerOp, out Operand x, out int c1))
                        {
                            int combined = c1 & c2;
                            if (combined == 0)
                            {
                                op.TurnIntoCopy(Const(0));
                                return true;
                            }

                            if (combined == -1)
                            {
                                op.TurnIntoCopy(x);
                                return true;
                            }

                            ReplaceSource(op, 0, x);
                            ReplaceSource(op, 1, Const(combined));
                            return true;
                        }

                        if (innerOp.Inst == Instruction.BitwiseOr &&
                            TrySplitOpAndConst(innerOp, out Operand ox, out int oc1))
                        {
                            int overlap = oc1 & c2;
                            if (overlap == c2)
                            {
                                op.TurnIntoCopy(Const(c2));
                                return true;
                            }

                            if (overlap == 0)
                            {
                                ReplaceSource(op, 0, ox);
                                ReplaceSource(op, 1, Const(c2));
                                return true;
                            }
                        }
                    }

                    return false;
                }

                // Rule 2 & Rule 3: BitwiseOr nested constant masks, complement, and absorption.
                case Instruction.BitwiseOr:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));

                    // Rule 3a: Complement law: x | ~x -> -1 (both orders).
                    if (IsBitwiseNotOf(s0, s1) || IsBitwiseNotOf(s1, s0))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    // Rule 3c: Absorption law: x | (x & y) -> x (all 4 operand orders).
                    if (IsBinaryOpContaining(s1, Instruction.BitwiseAnd, s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsBinaryOpContaining(s0, Instruction.BitwiseAnd, s1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    // Rule 2: Nested constant masks & cross-mask domination.
                    if (TrySplitLocalAndConst(s0, s1, out Operand innerVal, out int c2) &&
                        innerVal.AsgOp is Operation innerOp &&
                        innerOp.SourcesCount == 2)
                    {
                        if (innerOp.Inst == Instruction.BitwiseOr &&
                            TrySplitOpAndConst(innerOp, out Operand x, out int c1))
                        {
                            int combined = c1 | c2;
                            if (combined == -1)
                            {
                                op.TurnIntoCopy(Const(-1));
                                return true;
                            }

                            if (combined == 0)
                            {
                                op.TurnIntoCopy(x);
                                return true;
                            }

                            ReplaceSource(op, 0, x);
                            ReplaceSource(op, 1, Const(combined));
                            return true;
                        }

                        if (innerOp.Inst == Instruction.BitwiseAnd &&
                            TrySplitOpAndConst(innerOp, out Operand ax, out int ac1))
                        {
                            if ((ac1 & ~c2) == 0)
                            {
                                op.TurnIntoCopy(Const(c2));
                                return true;
                            }
                        }
                    }

                    return false;
                }

                // Rule 2 & Rule 3: BitwiseExclusiveOr nested constant masks and complement.
                case Instruction.BitwiseExclusiveOr:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));

                    // Rule 3a: Complement law: x ^ ~x -> -1 (both orders).
                    if (IsBitwiseNotOf(s0, s1) || IsBitwiseNotOf(s1, s0))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    // Rule 2: Nested constant XOR: (x ^ c1) ^ c2 -> x ^ (c1 ^ c2).
                    if (TrySplitLocalAndConst(s0, s1, out Operand innerVal, out int c2) &&
                        innerVal.AsgOp is Operation innerOp &&
                        innerOp.Inst == Instruction.BitwiseExclusiveOr &&
                        innerOp.SourcesCount == 2 &&
                        TrySplitOpAndConst(innerOp, out Operand x, out int c1))
                    {
                        int combined = c1 ^ c2;
                        if (combined == 0)
                        {
                            op.TurnIntoCopy(x);
                            return true;
                        }

                        ReplaceSource(op, 0, x);
                        ReplaceSource(op, 1, Const(combined));
                        return true;
                    }

                    return false;
                }

                // Rule 3b: Logical complement laws (native booleans, both orders).
                case Instruction.LogicalAnd:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if ((IsLogicalNotOf(s0, s1) && IsNativeBool(s1)) ||
                        (IsLogicalNotOf(s1, s0) && IsNativeBool(s0)))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    return false;
                }

                case Instruction.LogicalOr:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if ((IsLogicalNotOf(s0, s1) && IsNativeBool(s1)) ||
                        (IsLogicalNotOf(s1, s0) && IsNativeBool(s0)))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    return false;
                }

                // Rule 4: Nested constant shifts: (x op c1) op c2 -> x op (c1 + c2) when c1 > 0, c2 > 0, c1 + c2 < 32.
                case Instruction.ShiftLeft:
                case Instruction.ShiftRightU32:
                case Instruction.ShiftRightS32:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (s1.Type == OperandType.Constant &&
                        s0.Type == OperandType.LocalVariable &&
                        s0.AsgOp is Operation innerOp &&
                        innerOp.Inst == op.Inst &&
                        innerOp.SourcesCount == 2)
                    {
                        Operand innerAmt = UnwrapCopy(innerOp.GetSource(1));
                        if (innerAmt.Type == OperandType.Constant)
                        {
                            int c1 = innerAmt.Value;
                            int c2 = s1.Value;
                            if (c1 > 0 && c1 < 32 && c2 > 0 && c2 < 32 && c1 + c2 < 32)
                            {
                                Operand x = UnwrapCopy(innerOp.GetSource(0));
                                ReplaceSource(op, 0, x);
                                ReplaceSource(op, 1, Const(c1 + c2));
                                return true;
                            }
                        }
                    }

                    return false;
                }

                // Rule 5: Integer Min/Max identities (NEVER FP32/FP64).
                case Instruction.Minimum:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, int.MinValue) || IsConst(s1, int.MinValue))
                    {
                        op.TurnIntoCopy(Const(int.MinValue));
                        return true;
                    }

                    if (IsConst(s1, int.MaxValue))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, int.MaxValue))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                case Instruction.Maximum:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, int.MaxValue) || IsConst(s1, int.MaxValue))
                    {
                        op.TurnIntoCopy(Const(int.MaxValue));
                        return true;
                    }

                    if (IsConst(s1, int.MinValue))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, int.MinValue))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                case Instruction.MinimumU32:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, 0) || IsConst(s1, 0))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    if (IsConst(s1, -1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, -1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                case Instruction.MaximumU32:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, -1) || IsConst(s1, -1))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    if (IsConst(s1, 0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, 0))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                default:
                    return false;
            }
        }

        private static bool TrySplitLocalAndConst(Operand s0, Operand s1, out Operand local, out int c)
        {
            if (s1.Type == OperandType.Constant && s0.Type == OperandType.LocalVariable)
            {
                local = s0;
                c = s1.Value;
                return true;
            }

            if (s0.Type == OperandType.Constant && s1.Type == OperandType.LocalVariable)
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
            if (b.Type == OperandType.Constant && a.Type != OperandType.Constant)
            {
                x = a;
                c = b.Value;
                return true;
            }

            if (a.Type == OperandType.Constant && b.Type != OperandType.Constant)
            {
                x = b;
                c = a.Value;
                return true;
            }

            x = null;
            c = 0;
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

        private static bool IsLogicalNotOf(Operand maybeNot, Operand target)
        {
            return maybeNot != null &&
                   maybeNot.Type == OperandType.LocalVariable &&
                   maybeNot.AsgOp is Operation notOp &&
                   notOp.Inst == Instruction.LogicalNot &&
                   notOp.SourcesCount == 1 &&
                   SameBitExactOperand(UnwrapCopy(notOp.GetSource(0)), target);
        }

        private static bool IsBinaryOpContaining(Operand candidate, Instruction inst, Operand target)
        {
            if (candidate == null ||
                candidate.Type != OperandType.LocalVariable ||
                candidate.AsgOp is not Operation inner ||
                inner.Inst != inst ||
                inner.SourcesCount != 2)
            {
                return false;
            }

            return SameBitExactOperand(UnwrapCopy(inner.GetSource(0)), target) ||
                   SameBitExactOperand(UnwrapCopy(inner.GetSource(1)), target);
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

        private static bool SameBitExactOperand(Operand a, Operand b)
        {
            if (ReferenceEquals(a, b))
            {
                return true;
            }

            return a != null &&
                   b != null &&
                   a.Type == OperandType.Constant &&
                   b.Type == OperandType.Constant &&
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

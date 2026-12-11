using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA algebraic and boolean simplifier.
    // Every transformation below is Z3-proven UNSAT (exact across all 2^32 32-bit bitvectors,
    // native booleans {-1, 0}, and IEEE-754 binary32 bit patterns including NaN and +/-0.0).
    static class AlgebraicOptimizer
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

                        node = next;
                        continue;
                    }

                    if (SimplifyAlgebraic(block, node, op))
                    {
                        modified = true;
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

            Operand src1 = UnwrapCopy(op.GetSource(1));
            Operand src2 = UnwrapCopy(op.GetSource(2));

            // Rule 1: Identical-arm ConditionalSelect: Select(c, a, a) -> a (bit-exact; +0.0f != -0.0f).
            if (SameBitExactOperand(src1, src2))
            {
                op.TurnIntoCopy(src1);
                return true;
            }

            // Rule 2: Negated-condition ConditionalSelect:
            //   Select(LogicalNot(c), a, b) -> Select(c, b, a) (any 32-bit c)
            //   Select(BitwiseNot(b), a, b_arm) -> Select(b, b_arm, a) (native bool b in {-1, 0},
            //   as InstEmitHelper.GetPredicate emits BitwiseNot before StructuredIr converts it to LogicalNot).
            Operand cond = UnwrapCopy(op.GetSource(0));
            for (int depth = 0; depth < 8 &&
                 TryUnwrapBoolNot(cond, out Operand innerCond); depth++)
            {
                Operand arm1 = op.GetSource(1);
                Operand arm2 = op.GetSource(2);

                ReplaceSource(op, 0, innerCond);
                ReplaceSource(op, 1, arm2);
                ReplaceSource(op, 2, arm1);

                cond = innerCond;
                src1 = UnwrapCopy(op.GetSource(1));
                src2 = UnwrapCopy(op.GetSource(2));
                modified = true;
            }

            // Rule 3: Dominating same-condition nested ConditionalSelect:
            //   Select(c, Select(c, a, b), d) -> Select(c, a, d)
            //   Select(c, a, Select(c, b, d)) -> Select(c, a, d)
            if (src1.Type == OperandType.LocalVariable &&
                src1.AsgOp is Operation inner1 &&
                inner1.Inst == op.Inst &&
                inner1.SourcesCount == 3 &&
                ReferenceEquals(cond, UnwrapCopy(inner1.GetSource(0))))
            {
                Operand newSrc1 = UnwrapCopy(inner1.GetSource(1));
                if (!ReferenceEquals(newSrc1, op.GetSource(1)))
                {
                    ReplaceSource(op, 1, newSrc1);
                    src1 = newSrc1;
                    modified = true;
                }
            }

            if (src2.Type == OperandType.LocalVariable &&
                src2.AsgOp is Operation inner2 &&
                inner2.Inst == op.Inst &&
                inner2.SourcesCount == 3 &&
                ReferenceEquals(cond, UnwrapCopy(inner2.GetSource(0))))
            {
                Operand newSrc2 = UnwrapCopy(inner2.GetSource(2));
                if (!ReferenceEquals(newSrc2, op.GetSource(2)))
                {
                    ReplaceSource(op, 2, newSrc2);
                    src2 = newSrc2;
                    modified = true;
                }
            }

            // Re-check Rule 1 in case Rule 3 exposed identical arms (e.g. Select(c, Select(c, a, b), a) -> a).
            if (SameBitExactOperand(src1, src2))
            {
                op.TurnIntoCopy(src1);
                return true;
            }

            // Rule 4: Redundant native-bool -1/0 ConditionalSelect (preserving dmsh_rewrite.py:bit0_mask!).
            if (op.Inst == Instruction.ConditionalSelect && IsNativeBool(cond) && !IsBit0Test(cond))
            {
                if (IsConst(src1, -1) && IsConst(src2, 0))
                {
                    op.TurnIntoCopy(cond);
                    return true;
                }

                if (IsConst(src1, 0) && IsConst(src2, -1) && AllBooleanConsumers(op.Dest))
                {
                    EmitBeforeAndCopy(block, node, op, Instruction.LogicalNot, cond);
                    return true;
                }
            }

            return modified;
        }

        private static bool SimplifyAlgebraic(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            switch (op.Inst)
            {
                // Rule 5a: Double involutions.
                case Instruction.LogicalNot when op.SourcesCount == 1:
                {
                    Operand src = UnwrapCopy(op.GetSource(0));
                    if (src.Type == OperandType.LocalVariable &&
                        src.AsgOp is Operation inner &&
                        inner.Inst == Instruction.LogicalNot &&
                        inner.SourcesCount == 1)
                    {
                        Operand b = UnwrapCopy(inner.GetSource(0));
                        if (IsNativeBool(b))
                        {
                            op.TurnIntoCopy(b);
                            return true;
                        }
                    }

                    return false;
                }

                case Instruction.BitwiseNot when op.SourcesCount == 1:
                {
                    Operand src = UnwrapCopy(op.GetSource(0));
                    if (src.Type == OperandType.LocalVariable &&
                        src.AsgOp is Operation inner &&
                        inner.Inst == Instruction.BitwiseNot &&
                        inner.SourcesCount == 1)
                    {
                        op.TurnIntoCopy(UnwrapCopy(inner.GetSource(0)));
                        return true;
                    }

                    return false;
                }

                // Integer two's-complement Negate ONLY (never FP32/FP64).
                case Instruction.Negate when op.SourcesCount == 1:
                {
                    Operand src = UnwrapCopy(op.GetSource(0));
                    if (src.Type == OperandType.LocalVariable &&
                        src.AsgOp is Operation inner &&
                        inner.Inst == Instruction.Negate &&
                        inner.SourcesCount == 1)
                    {
                        op.TurnIntoCopy(UnwrapCopy(inner.GetSource(0)));
                        return true;
                    }

                    return false;
                }

                // Rule 5b: Idempotent integer/bitwise ops (never FP32/FP64).
                case Instruction.BitwiseAnd when op.SourcesCount == 2:
                case Instruction.BitwiseOr when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitwiseExclusiveOr when op.SourcesCount == 2:
                case Instruction.Subtract when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    return false;
                }

                // Rule 5c: Native-bool LogicalAnd / LogicalOr / LogicalExclusiveOr simplifications.
                case Instruction.LogicalAnd when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (IsConst(s0, 0) || IsConst(s1, 0))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    if (SameBitExactOperand(s0, s1) && IsNativeBool(s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s1, -1) && IsNativeBool(s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, -1) && IsNativeBool(s1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                case Instruction.LogicalOr when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (IsConst(s0, -1) || IsConst(s1, -1))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    if (SameBitExactOperand(s0, s1) && IsNativeBool(s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s1, 0) && IsNativeBool(s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, 0) && IsNativeBool(s1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    return false;
                }

                case Instruction.LogicalExclusiveOr when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    if (IsConst(s1, 0) && IsNativeBool(s0))
                    {
                        op.TurnIntoCopy(s0);
                        return true;
                    }

                    if (IsConst(s0, 0) && IsNativeBool(s1))
                    {
                        op.TurnIntoCopy(s1);
                        return true;
                    }

                    if (IsConst(s1, -1) && IsNativeBool(s0))
                    {
                        EmitBeforeAndCopy(block, node, op, Instruction.LogicalNot, s0);
                        return true;
                    }

                    if (IsConst(s0, -1) && IsNativeBool(s1))
                    {
                        EmitBeforeAndCopy(block, node, op, Instruction.LogicalNot, s1);
                        return true;
                    }

                    return false;
                }

                // Rule 5d: Integer self-comparisons and native-bool integer comparisons (never FP32/FP64).
                case Instruction.CompareEqual when op.SourcesCount == 2:
                case Instruction.CompareNotEqual when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    bool isEq = op.Inst == Instruction.CompareEqual;

                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(Const(isEq ? -1 : 0));
                        return true;
                    }

                    Operand b = null;
                    Operand c = null;
                    if (s1.Type == OperandType.Constant && IsNativeBool(s0))
                    {
                        b = s0;
                        c = s1;
                    }
                    else if (s0.Type == OperandType.Constant && IsNativeBool(s1))
                    {
                        b = s1;
                        c = s0;
                    }

                    if (b != null)
                    {
                        if ((isEq && c.Value == -1) || (!isEq && c.Value == 0))
                        {
                            op.TurnIntoCopy(b);
                            return true;
                        }

                        if ((isEq && c.Value == 0) || (!isEq && c.Value == -1))
                        {
                            EmitBeforeAndCopy(block, node, op, Instruction.LogicalNot, b);
                            return true;
                        }
                    }

                    return false;
                }

                case Instruction.CompareLessOrEqual when op.SourcesCount == 2:
                case Instruction.CompareLessOrEqualU32 when op.SourcesCount == 2:
                case Instruction.CompareGreaterOrEqual when op.SourcesCount == 2:
                case Instruction.CompareGreaterOrEqualU32 when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(Const(-1));
                        return true;
                    }

                    return false;
                }

                case Instruction.CompareLess when op.SourcesCount == 2:
                case Instruction.CompareLessU32 when op.SourcesCount == 2:
                case Instruction.CompareGreater when op.SourcesCount == 2:
                case Instruction.CompareGreaterU32 when op.SourcesCount == 2:
                {
                    Operand s0 = UnwrapCopy(op.GetSource(0));
                    Operand s1 = UnwrapCopy(op.GetSource(1));
                    if (SameBitExactOperand(s0, s1))
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    return false;
                }

                default:
                    return false;
            }
        }

        private static bool TryUnwrapBoolNot(Operand cond, out Operand inner)
        {
            inner = null;
            if (cond == null || cond.Type != OperandType.LocalVariable || cond.AsgOp is not Operation notOp || notOp.SourcesCount != 1)
            {
                return false;
            }

            if (notOp.Inst == Instruction.LogicalNot)
            {
                inner = UnwrapCopy(notOp.GetSource(0));
                return true;
            }

            if (notOp.Inst == Instruction.BitwiseNot)
            {
                Operand candidate = UnwrapCopy(notOp.GetSource(0));
                if (IsNativeBool(candidate))
                {
                    inner = candidate;
                    return true;
                }
            }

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

            // Predicate emitters (GetPredicate, GetPredLogicalOp) emit Bitwise* on native-bool values
            // prior to StructuredProgram converting them to Logical*; {-1, 0} is closed under ~, &, |, ^.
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

        private static bool AllBooleanConsumers(Operand dest)
        {
            if (dest == null || dest.Type != OperandType.LocalVariable || dest.UseOps.Count == 0)
            {
                return false;
            }

            foreach (INode use in dest.UseOps)
            {
                if (use is not Operation useOp || !IsBooleanConsumer(useOp, dest))
                {
                    return false;
                }
            }

            return true;
        }

        private static bool IsBooleanConsumer(Operation useOp, Operand val)
        {
            switch (useOp.Inst)
            {
                case Instruction.LogicalAnd:
                case Instruction.LogicalOr:
                case Instruction.LogicalExclusiveOr:
                case Instruction.LogicalNot:
                case Instruction.BranchIfTrue:
                case Instruction.BranchIfFalse:
                    return true;

                case Instruction.ConditionalSelect:
                case Instruction.FP32 | Instruction.ConditionalSelect:
                case Instruction.FP64 | Instruction.ConditionalSelect:
                    return useOp.SourcesCount == 3 &&
                           ReferenceEquals(useOp.GetSource(0), val) &&
                           !ReferenceEquals(useOp.GetSource(1), val) &&
                           !ReferenceEquals(useOp.GetSource(2), val);

                case Instruction.CompareEqual:
                case Instruction.CompareNotEqual:
                {
                    if (useOp.SourcesCount != 2)
                    {
                        return false;
                    }

                    Operand s0 = useOp.GetSource(0);
                    Operand s1 = useOp.GetSource(1);
                    if (ReferenceEquals(s0, val) && !ReferenceEquals(s1, val))
                    {
                        return IsConst(UnwrapCopy(s1), 0) || IsConst(UnwrapCopy(s1), -1);
                    }

                    if (ReferenceEquals(s1, val) && !ReferenceEquals(s0, val))
                    {
                        return IsConst(UnwrapCopy(s0), 0) || IsConst(UnwrapCopy(s0), -1);
                    }

                    return false;
                }

                default:
                    return false;
            }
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

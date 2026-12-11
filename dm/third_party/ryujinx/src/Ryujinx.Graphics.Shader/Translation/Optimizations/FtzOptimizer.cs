using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA optimizer for InstEmitAluHelper.FlushDenormal(x) sequences:
    //   abs = Absolute | FP32(x)
    //   sub = CompareLess | FP32(abs, 0x00800000 (+FLT_MIN))
    //   sel = ConditionalSelect(sub, +0.0f, x)
    // Every transformation below is Z3-proven UNSAT (exact across all 2^32 IEEE-754 binary32 values,
    // including NaN, +/-Inf, +/-0.0, all subnormals, and +/-FLT_MIN).
    static class FtzOptimizer
    {
        private const int PosFltMinBits = 0x00800000;
        private const int NegFltMinBits = unchecked((int)0x80800000);

        public static bool RunPass(BasicBlock[] blocks)
        {
            bool modified = false;

            // Phase 1: Per-block denorm-free source unwrap & exact-operand CSE of FlushDenormal(x).
            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                BasicBlock block = blocks[blkIndex];
                Dictionary<Operand, Operand> flushedInBlock = new(ReferenceEqualityComparer.Instance);

                for (LinkedListNode<INode> node = block.Operations.First; node != null; node = node.Next)
                {
                    if (node.Value is not Operation selOp || !TryMatchFlushDenormal(selOp, out Operand x, out _, out _))
                    {
                        continue;
                    }

                    // 1. Denorm-free source unwrap: already flushed, S32->F32, U32->F32, or F16->F32.
                    if (IsDenormFree(x))
                    {
                        selOp.TurnIntoCopy(x);
                        modified = true;
                        continue;
                    }

                    // 2. Per-block exact-operand CSE: reuse first FlushDenormal(x) in this block.
                    if (flushedInBlock.TryGetValue(x, out Operand firstSel))
                    {
                        selOp.TurnIntoCopy(firstSel);
                        modified = true;
                        continue;
                    }

                    flushedInBlock[x] = selOp.Dest;
                }
            }

            // Phase 2: Consumer rewrites (IsNan unwrap, normal non-zero const compare unwrap, zero-compare collapse).
            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                BasicBlock block = blocks[blkIndex];

                for (LinkedListNode<INode> node = block.Operations.First; node != null;)
                {
                    LinkedListNode<INode> next = node.Next;

                    if (node.Value is not Operation op)
                    {
                        node = next;
                        continue;
                    }

                    // 3. IsNan(ftz(x)) -> IsNan(x)
                    if (op.Inst == (Instruction.FP32 | Instruction.IsNan) || op.Inst == Instruction.IsNan)
                    {
                        Operand src = UnwrapCopy(op.GetSource(0));
                        if (TryMatchFlushDenormalOperand(src, out Operand x, out _, out _))
                        {
                            ReplaceSource(op, 0, x);
                            modified = true;
                        }

                        node = next;
                        continue;
                    }

                    // 4 & 5. Ordered FP32 compare between ftz(x) and a constant.
                    if (IsFP32Compare(op.Inst) && op.SourcesCount == 2)
                    {
                        Operand src0 = UnwrapCopy(op.GetSource(0));
                        Operand src1 = UnwrapCopy(op.GetSource(1));

                        int constIdx = -1;
                        Operand constOp = null;
                        Operand otherOp = null;

                        if (src1.Type == OperandType.Constant && src0.Type != OperandType.Constant)
                        {
                            constIdx = 1;
                            constOp = src1;
                            otherOp = src0;
                        }
                        else if (src0.Type == OperandType.Constant && src1.Type != OperandType.Constant)
                        {
                            constIdx = 0;
                            constOp = src0;
                            otherOp = src1;
                        }

                        if (constIdx >= 0 && TryMatchFlushDenormalOperand(otherOp, out Operand x, out Operand abs, out Operand sub))
                        {
                            int bits = constOp.Value;
                            int otherIdx = 1 - constIdx;

                            // 4. Normal non-zero constant compare unwrap: |c| >= FLT_MIN and not NaN.
                            if (IsNormalNonZeroConstF32(bits))
                            {
                                ReplaceSource(op, otherIdx, x);
                                modified = true;
                            }
                            // 5. Zero-compare collapse: c is +0.0f or -0.0f.
                            else if ((bits & 0x7fffffff) == 0)
                            {
                                Instruction cmpKind = op.Inst & Instruction.Mask;
                                if (constIdx == 0)
                                {
                                    cmpKind = FlipCompare(cmpKind);
                                }

                                switch (cmpKind)
                                {
                                    case Instruction.CompareEqual:
                                        op.TurnIntoCopy(sub);
                                        break;
                                    case Instruction.CompareNotEqual:
                                        EmitBeforeAndCopy(block, node, op, Instruction.CompareGreaterOrEqual | Instruction.FP32, abs, Const(PosFltMinBits));
                                        break;
                                    case Instruction.CompareGreater:
                                        EmitBeforeAndCopy(block, node, op, Instruction.CompareGreaterOrEqual | Instruction.FP32, x, Const(PosFltMinBits));
                                        break;
                                    case Instruction.CompareLess:
                                        EmitBeforeAndCopy(block, node, op, Instruction.CompareLessOrEqual | Instruction.FP32, x, Const(NegFltMinBits));
                                        break;
                                    case Instruction.CompareGreaterOrEqual:
                                        EmitBeforeAndCopy(block, node, op, Instruction.CompareGreater | Instruction.FP32, x, Const(NegFltMinBits));
                                        break;
                                    case Instruction.CompareLessOrEqual:
                                        EmitBeforeAndCopy(block, node, op, Instruction.CompareLess | Instruction.FP32, x, Const(PosFltMinBits));
                                        break;
                                }

                                modified = true;
                            }
                        }
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static bool TryMatchFlushDenormalOperand(Operand op, out Operand x, out Operand abs, out Operand sub)
        {
            if (op != null && op.Type == OperandType.LocalVariable && op.AsgOp is Operation selOp)
            {
                return TryMatchFlushDenormal(selOp, out x, out abs, out sub);
            }

            x = null;
            abs = null;
            sub = null;
            return false;
        }

        private static bool TryMatchFlushDenormal(Operation selOp, out Operand x, out Operand abs, out Operand sub)
        {
            x = null;
            abs = null;
            sub = null;

            if (selOp == null ||
                selOp.Inst != Instruction.ConditionalSelect ||
                selOp.SourcesCount != 3 ||
                selOp.Dest == null ||
                selOp.Dest.Type != OperandType.LocalVariable ||
                selOp.ForcePrecise)
            {
                return false;
            }

            Operand trueVal = UnwrapCopy(selOp.GetSource(1));
            if (trueVal.Type != OperandType.Constant || trueVal.Value != 0)
            {
                return false;
            }

            Operand cond = UnwrapCopy(selOp.GetSource(0));
            if (cond.Type != OperandType.LocalVariable ||
                cond.AsgOp is not Operation subOp ||
                subOp.Inst != (Instruction.CompareLess | Instruction.FP32) ||
                subOp.SourcesCount != 2 ||
                subOp.ForcePrecise)
            {
                return false;
            }

            Operand fltMin = UnwrapCopy(subOp.GetSource(1));
            if (fltMin.Type != OperandType.Constant || fltMin.Value != PosFltMinBits)
            {
                return false;
            }

            Operand absVal = UnwrapCopy(subOp.GetSource(0));
            if (absVal.Type != OperandType.LocalVariable ||
                absVal.AsgOp is not Operation absOp ||
                absOp.Inst != (Instruction.Absolute | Instruction.FP32) ||
                absOp.SourcesCount != 1 ||
                absOp.ForcePrecise)
            {
                return false;
            }

            Operand falseVal = UnwrapCopy(selOp.GetSource(2));
            Operand absSrc = UnwrapCopy(absOp.GetSource(0));
            if (!OperandsMatch(absSrc, falseVal))
            {
                return false;
            }

            x = falseVal;
            abs = absVal;
            sub = cond;
            return true;
        }

        private static bool IsDenormFree(Operand x)
        {
            x = UnwrapCopy(x);
            if (x == null || x.Type != OperandType.LocalVariable || x.AsgOp is not Operation asgOp)
            {
                return false;
            }

            switch (asgOp.Inst)
            {
                case Instruction.ConvertS32ToFP32:
                case Instruction.ConvertU32ToFP32:
                case Instruction.UnpackHalf2x16:
                    return true;
                default:
                    return TryMatchFlushDenormal(asgOp, out _, out _, out _);
            }
        }

        private static bool IsFP32Compare(Instruction inst)
        {
            if ((inst & ~Instruction.Mask) != Instruction.FP32)
            {
                return false;
            }

            return (inst & Instruction.Mask) is
                Instruction.CompareEqual or
                Instruction.CompareNotEqual or
                Instruction.CompareLess or
                Instruction.CompareLessOrEqual or
                Instruction.CompareGreater or
                Instruction.CompareGreaterOrEqual;
        }

        private static bool IsNormalNonZeroConstF32(int bits)
        {
            return (bits & 0x7f800000) != 0 && (bits & 0x7fffffff) <= 0x7f800000;
        }

        private static Instruction FlipCompare(Instruction cmpKind)
        {
            return cmpKind switch
            {
                Instruction.CompareLess => Instruction.CompareGreater,
                Instruction.CompareGreater => Instruction.CompareLess,
                Instruction.CompareLessOrEqual => Instruction.CompareGreaterOrEqual,
                Instruction.CompareGreaterOrEqual => Instruction.CompareLessOrEqual,
                _ => cmpKind,
            };
        }

        private static Operand UnwrapCopy(Operand op)
        {
            for (int depth = 0; depth < 16 && op is { Type: OperandType.LocalVariable, AsgOp: Operation asg } && asg.Inst == Instruction.Copy; depth++)
            {
                op = asg.GetSource(0);
            }

            return op;
        }

        private static bool OperandsMatch(Operand a, Operand b)
        {
            if (ReferenceEquals(a, b))
            {
                return true;
            }

            return a != null &&
                   b != null &&
                   a.Type == b.Type &&
                   a.Type is OperandType.Constant or OperandType.ConstantBuffer &&
                   a.Value == b.Value;
        }

        private static void EmitBeforeAndCopy(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            Instruction newInst,
            Operand lhs,
            Operand rhs)
        {
            Operand tmp = Local();
            Operation newOp = new(newInst, tmp, lhs, rhs);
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

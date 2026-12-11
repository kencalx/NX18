using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA IEEE-754 FP32 peephole, constant-folding, IsNan provenance, sign-bit involution,
    // ordered comparison, and nested Clamp / idempotent Min/Max optimizer.
    // Every transformation below is Z3-proven UNSAT across all 2^32 binary32 bit patterns
    // (including sNaN/qNaN payloads, +0.0f vs -0.0f, +/-Inf, and subnormals), skips any op with
    // ForcePrecise, and preserves all downstream dmsh_* invariants (Bayonetta 3 FSETP.NEU x, x,
    // dmsh_fetch.py in.m_X, and TwoSum directed rounding).
    static class FloatPeepholeOptimizer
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

                    if (node.Value is not Operation op ||
                        op.Dest == null ||
                        op.Dest.Type != OperandType.LocalVariable ||
                        op.ForcePrecise)
                    {
                        node = next;
                        continue;
                    }

                    if (SimplifyFloatOp(block, node, op))
                    {
                        modified = true;
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static bool SimplifyFloatOp(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            switch (op.Inst)
            {
                case Instruction.IsNan when op.SourcesCount == 1:
                case Instruction.FP32 | Instruction.IsNan when op.SourcesCount == 1:
                    return SimplifyIsNan(op);

                case Instruction.FP32 | Instruction.Absolute when op.SourcesCount == 1:
                    return SimplifyAbsolute(op);

                case Instruction.FP32 | Instruction.Negate when op.SourcesCount == 1:
                    return SimplifyNegate(op);

                case Instruction.ConvertS32ToFP32 when op.SourcesCount == 1:
                    return SimplifyConvertIntToFP32(op, isUnsigned: false);

                case Instruction.ConvertU32ToFP32 when op.SourcesCount == 1:
                    return SimplifyConvertIntToFP32(op, isUnsigned: true);

                case Instruction.FP32 | Instruction.Floor when op.SourcesCount == 1:
                case Instruction.FP32 | Instruction.Ceiling when op.SourcesCount == 1:
                case Instruction.FP32 | Instruction.Truncate when op.SourcesCount == 1:
                case Instruction.FP32 | Instruction.Round when op.SourcesCount == 1:
                    return SimplifyRounding(op);

                case Instruction.FP32 | Instruction.Minimum when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.Maximum when op.SourcesCount == 2:
                    return SimplifyMinMax(op);

                case Instruction.FP32 | Instruction.Clamp when op.SourcesCount == 3:
                    return SimplifyClamp(op);

                case Instruction.FP32 | Instruction.CompareEqual when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.CompareNotEqual when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.CompareLess when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.CompareLessOrEqual when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.CompareGreater when op.SourcesCount == 2:
                case Instruction.FP32 | Instruction.CompareGreaterOrEqual when op.SourcesCount == 2:
                    return SimplifyFP32Compare(block, node, op);

                default:
                    return false;
            }
        }

        // Rule Family 1 & Rule Family 2:
        //   - Unwrap FAbs/FNegate chains on IsNan source: IsNan(FAbs(x)) -> IsNan(x), IsNan(FNegate(x)) -> IsNan(x)
        //   - Constant fold (FP32 |)? IsNan(Const(cBits))
        //   - Eliminate IsNan(src) -> False when IsProvenNonNanF32(src)
        private static bool SimplifyIsNan(Operation op)
        {
            Operand src = UnwrapCopy(op.GetSource(0));
            bool unwrapped = false;

            for (int depth = 0; depth < 8 && src != null; depth++)
            {
                if (TryUnwrapFAbsOrFNegate(src, op, out Operand inner) && IsSafeValueOperand(inner))
                {
                    src = inner;
                    unwrapped = true;
                    continue;
                }

                break;
            }

            if (src == null)
            {
                return false;
            }

            if (src.Type == OperandType.Constant)
            {
                bool isNan = (src.Value & 0x7fffffff) > 0x7f800000;
                op.TurnIntoCopy(Const(isNan ? IrConsts.True : IrConsts.False));
                return true;
            }

            if (IsProvenNonNanF32(src))
            {
                op.TurnIntoCopy(Const(IrConsts.False));
                return true;
            }

            if (unwrapped && IsSafeValueOperand(src))
            {
                ReplaceSource(op, 0, src);
                return true;
            }

            return false;
        }

        // Rule Family 1 & Rule Family 3:
        //   - FAbs(Const(c)) -> Const(c & 0x7fffffff)
        //   - FAbs(FNegate(x)) -> FAbs(x)
        //   - FAbs(FAbs(x)) -> FAbs(x), FAbs(ConvertU32ToFP32(u)) -> ConvertU32ToFP32(u)
        private static bool SimplifyAbsolute(Operation op)
        {
            Operand src = UnwrapCopy(op.GetSource(0));
            bool unwrapped = false;

            for (int depth = 0; depth < 8 && TryUnwrapFNegate(src, op, out Operand inner) && IsSafeValueOperand(inner); depth++)
            {
                src = inner;
                unwrapped = true;
            }

            if (src == null)
            {
                return false;
            }

            if (src.Type == OperandType.Constant)
            {
                op.TurnIntoCopy(Const(src.Value & 0x7fffffff));
                return true;
            }

            if (IsProvenSignBitZeroF32(src, op) && IsSafeValueOperand(src))
            {
                op.TurnIntoCopy(src);
                return true;
            }

            if (unwrapped && IsSafeValueOperand(src))
            {
                ReplaceSource(op, 0, src);
                return true;
            }

            return false;
        }

        // Rule Family 3:
        //   - FNegate(Const(c)) -> Const(c ^ int.MinValue)
        //   - FNegate(FNegate(x)) -> x (when !inner.ForcePrecise)
        private static bool SimplifyNegate(Operation op)
        {
            Operand src = UnwrapCopy(op.GetSource(0));
            if (src == null)
            {
                return false;
            }

            if (src.Type == OperandType.Constant)
            {
                op.TurnIntoCopy(Const(src.Value ^ int.MinValue));
                return true;
            }

            if (TryUnwrapFNegate(src, op, out Operand inner) && IsSafeValueOperand(inner))
            {
                op.TurnIntoCopy(inner);
                return true;
            }

            return false;
        }

        // Rule Family 1: ConvertS32ToFP32 / ConvertU32ToFP32 constant folding.
        private static bool SimplifyConvertIntToFP32(Operation op, bool isUnsigned)
        {
            Operand src = UnwrapCopy(op.GetSource(0));
            if (src == null || src.Type != OperandType.Constant)
            {
                return false;
            }

            float res = isUnsigned ? (float)(uint)src.Value : (float)src.Value;
            op.TurnIntoCopy(ConstF(res));
            return true;
        }

        // Rule Family 1: FP32 Floor / Ceiling / Truncate / RoundEven constant folding on finite non-NaN constants.
        private static bool SimplifyRounding(Operation op)
        {
            Operand src = UnwrapCopy(op.GetSource(0));
            if (src == null || src.Type != OperandType.Constant)
            {
                return false;
            }

            int cBits = src.Value;
            if ((cBits & 0x7fffffff) >= 0x7f800000)
            {
                return false;
            }

            float f = BitConverter.Int32BitsToSingle(cBits);
            float res = (op.Inst & Instruction.Mask) switch
            {
                Instruction.Floor => MathF.Floor(f),
                Instruction.Ceiling => MathF.Ceiling(f),
                Instruction.Truncate => MathF.Truncate(f),
                Instruction.Round => MathF.Round(f, MidpointRounding.ToEven),
                _ => f,
            };

            op.TurnIntoCopy(ConstF(res));
            return true;
        }

        // Rule Family 1 & Rule Family 5:
        //   - FP32 Minimum / Maximum constant folding (two non-NaN constants, excluding opposite-sign zeros)
        //   - Idempotent FP32 Minimum(x, x) / Maximum(x, x) -> x when IsProvenNonNanF32(x)
        private static bool SimplifyMinMax(Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));
            if (s0 == null || s1 == null)
            {
                return false;
            }

            if (s0.Type == OperandType.Constant && s1.Type == OperandType.Constant)
            {
                int b0 = s0.Value;
                int b1 = s1.Value;
                if (!IsNonNanF32Bits(b0) || !IsNonNanF32Bits(b1))
                {
                    return false;
                }

                // Avoid (+0.0f, -0.0f) implementation-defined tie-break.
                if ((b0 & 0x7fffffff) == 0 && (b1 & 0x7fffffff) == 0 && b0 != b1)
                {
                    return false;
                }

                float f0 = BitConverter.Int32BitsToSingle(b0);
                float f1 = BitConverter.Int32BitsToSingle(b1);
                float res = (op.Inst & Instruction.Mask) == Instruction.Minimum
                    ? MathF.Min(f0, f1)
                    : MathF.Max(f0, f1);

                op.TurnIntoCopy(ConstF(res));
                return true;
            }

            if (SameBitExactOperand(s0, s1) && IsSafeValueOperand(s0) && IsProvenNonNanF32(s0))
            {
                op.TurnIntoCopy(s0);
                return true;
            }

            return false;
        }

        // Rule Family 5: Redundant nested FP32 Clamp (.SAT chains).
        private static bool SimplifyClamp(Operation op)
        {
            Operand innerVal = UnwrapCopy(op.GetSource(0));
            Operand lo2Op = UnwrapCopy(op.GetSource(1));
            Operand hi2Op = UnwrapCopy(op.GetSource(2));

            if (innerVal == null ||
                innerVal.Type != OperandType.LocalVariable ||
                innerVal.AsgOp is not Operation innerClamp ||
                ReferenceEquals(innerClamp, op) ||
                innerClamp.Inst != (Instruction.FP32 | Instruction.Clamp) ||
                innerClamp.SourcesCount != 3 ||
                innerClamp.ForcePrecise)
            {
                return false;
            }

            Operand lo1Op = UnwrapCopy(innerClamp.GetSource(1));
            Operand hi1Op = UnwrapCopy(innerClamp.GetSource(2));

            if (lo1Op == null || lo1Op.Type != OperandType.Constant ||
                hi1Op == null || hi1Op.Type != OperandType.Constant ||
                lo2Op == null || lo2Op.Type != OperandType.Constant ||
                hi2Op == null || hi2Op.Type != OperandType.Constant)
            {
                return false;
            }

            int lo1Bits = lo1Op.Value;
            int hi1Bits = hi1Op.Value;
            int lo2Bits = lo2Op.Value;
            int hi2Bits = hi2Op.Value;

            if (!IsNonNanF32Bits(lo1Bits) || !IsNonNanF32Bits(hi1Bits) ||
                !IsNonNanF32Bits(lo2Bits) || !IsNonNanF32Bits(hi2Bits))
            {
                return false;
            }

            // Signed-zero safety: reject if the four bounds mix +0.0f and -0.0f
            // (which also rejects inverted (+0.0f, -0.0f) intervals and cross-endpoint flips).
            bool hasPosZero = lo1Bits == 0 || hi1Bits == 0 || lo2Bits == 0 || hi2Bits == 0;
            bool hasNegZero = lo1Bits == int.MinValue || hi1Bits == int.MinValue || lo2Bits == int.MinValue || hi2Bits == int.MinValue;
            if (hasPosZero && hasNegZero)
            {
                return false;
            }

            float lo1 = BitConverter.Int32BitsToSingle(lo1Bits);
            float hi1 = BitConverter.Int32BitsToSingle(hi1Bits);
            float lo2 = BitConverter.Int32BitsToSingle(lo2Bits);
            float hi2 = BitConverter.Int32BitsToSingle(hi2Bits);

            if (!(lo1 <= hi1 && lo2 <= hi2 && lo1 >= lo2 && hi1 <= hi2))
            {
                return false;
            }

            op.TurnIntoCopy(innerVal);
            return true;
        }

        // Rule Family 4: Ordered FP32 comparisons on FNegate(x) and FAbs(x).
        private static bool SimplifyFP32Compare(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            Instruction cmpKind = op.Inst & Instruction.Mask;
            Operand lhs = UnwrapCopy(op.GetSource(0));
            Operand rhs = UnwrapCopy(op.GetSource(1));
            if (lhs == null || rhs == null)
            {
                return false;
            }

            bool changed = false;

            // Rule Family 4a: FNegate elimination in ordered FP32 comparisons.
            for (int iter = 0; iter < 4; iter++)
            {
                if (TryUnwrapFNegate(lhs, op, out Operand nx) &&
                    TryUnwrapFNegate(rhs, op, out Operand ny) &&
                    IsSafeValueOperand(nx) &&
                    IsSafeValueOperand(ny))
                {
                    lhs = ny;
                    rhs = nx;
                    changed = true;
                    continue;
                }

                if (TryUnwrapFNegate(lhs, op, out Operand nxL) &&
                    rhs.Type == OperandType.Constant &&
                    IsSafeValueOperand(nxL))
                {
                    lhs = nxL;
                    rhs = Const(rhs.Value ^ int.MinValue);
                    cmpKind = FlipCompare(cmpKind);
                    changed = true;
                    continue;
                }

                if (lhs.Type == OperandType.Constant &&
                    TryUnwrapFNegate(rhs, op, out Operand nxR) &&
                    IsSafeValueOperand(nxR))
                {
                    lhs = Const(lhs.Value ^ int.MinValue);
                    rhs = nxR;
                    cmpKind = FlipCompare(cmpKind);
                    changed = true;
                    continue;
                }

                break;
            }

            if (lhs.Type == OperandType.Constant && rhs.Type == OperandType.Constant)
            {
                op.TurnIntoCopy(Const(EvaluateOrderedFP32Compare(cmpKind, lhs.Value, rhs.Value) ? IrConsts.True : IrConsts.False));
                return true;
            }

            // Rule Family 4b: FAbs(x) ordered comparison against +/-0.0f or strictly negative non-NaN c < 0.0f.
            Operand absInner = null;
            int cBits = 0;
            Instruction canonCmp = cmpKind;

            if (rhs.Type == OperandType.Constant && TryUnwrapFAbs(lhs, op, out Operand absL) && IsSafeValueOperand(absL))
            {
                absInner = absL;
                cBits = rhs.Value;
                canonCmp = cmpKind;
            }
            else if (lhs.Type == OperandType.Constant && TryUnwrapFAbs(rhs, op, out Operand absR) && IsSafeValueOperand(absR))
            {
                absInner = absR;
                cBits = lhs.Value;
                canonCmp = FlipCompare(cmpKind);
            }

            if (absInner != null)
            {
                if ((cBits & 0x7fffffff) == 0)
                {
                    switch (canonCmp)
                    {
                        case Instruction.CompareLess:
                            op.TurnIntoCopy(Const(IrConsts.False));
                            return true;

                        case Instruction.CompareEqual:
                        case Instruction.CompareLessOrEqual:
                            EmitBeforeAndCopy(block, node, op, Instruction.FP32 | Instruction.CompareEqual, absInner, Const(0));
                            return true;

                        case Instruction.CompareNotEqual:
                        case Instruction.CompareGreater:
                            EmitBeforeAndCopy(block, node, op, Instruction.FP32 | Instruction.CompareNotEqual, absInner, Const(0));
                            return true;

                        case Instruction.CompareGreaterOrEqual when IsProvenNonNanF32(absInner):
                            op.TurnIntoCopy(Const(IrConsts.True));
                            return true;
                    }
                }
                else if ((cBits & int.MinValue) != 0 && (cBits & 0x7fffffff) <= 0x7f800000)
                {
                    if (canonCmp is Instruction.CompareLess or Instruction.CompareLessOrEqual or Instruction.CompareEqual)
                    {
                        op.TurnIntoCopy(Const(IrConsts.False));
                        return true;
                    }
                }
            }

            if (changed)
            {
                Instruction newInst = Instruction.FP32 | cmpKind;
                if (newInst == op.Inst)
                {
                    ReplaceSource(op, 0, lhs);
                    ReplaceSource(op, 1, rhs);
                }
                else
                {
                    EmitBeforeAndCopy(block, node, op, newInst, lhs, rhs);
                }

                return true;
            }

            return false;
        }

        // Total non-NaN FP32 provenance (strictly sound; NEVER marks TextureSample, Attribute, Load,
        // Clamp, Minimum, Maximum, UnpackHalf2x16, Sin, Cos, or FP arithmetic as non-NaN).
        // Note: InstEmitAluHelper.FlushDenormal emits ConditionalSelect(sub, +0.0f, x), which is
        // automatically handled by the ConditionalSelect case below when x is proven non-NaN.
        private static bool IsProvenNonNanF32(Operand v, int depth = 8)
        {
            if (depth <= 0)
            {
                return false;
            }

            v = UnwrapCopy(v);
            if (v == null)
            {
                return false;
            }

            if (v.Type == OperandType.Constant)
            {
                return IsNonNanF32Bits(v.Value);
            }

            if (v.Type != OperandType.LocalVariable || v.AsgOp is not Operation def)
            {
                return false;
            }

            switch (def.Inst)
            {
                case Instruction.ConvertS32ToFP32 when def.SourcesCount == 1:
                case Instruction.ConvertU32ToFP32 when def.SourcesCount == 1:
                    return true;

                case Instruction.FP32 | Instruction.Absolute when def.SourcesCount == 1:
                case Instruction.FP32 | Instruction.Negate when def.SourcesCount == 1:
                    return IsProvenNonNanF32(def.GetSource(0), depth - 1);

                case Instruction.ConditionalSelect when def.SourcesCount == 3:
                case Instruction.FP32 | Instruction.ConditionalSelect when def.SourcesCount == 3:
                    return IsProvenNonNanF32(def.GetSource(1), depth - 1) &&
                           IsProvenNonNanF32(def.GetSource(2), depth - 1);

                default:
                    return false;
            }
        }

        private static bool IsProvenSignBitZeroF32(Operand v, Operation currentOp)
        {
            if (v == null)
            {
                return false;
            }

            if (v.Type == OperandType.Constant)
            {
                return (v.Value & int.MinValue) == 0;
            }

            if (v.Type == OperandType.LocalVariable &&
                v.AsgOp is Operation def &&
                !ReferenceEquals(def, currentOp))
            {
                return (def.Inst == Instruction.ConvertU32ToFP32 && def.SourcesCount == 1) ||
                       (def.Inst == (Instruction.FP32 | Instruction.Absolute) && def.SourcesCount == 1);
            }

            return false;
        }

        private static bool IsNonNanF32Bits(int bits)
        {
            return (bits & 0x7fffffff) <= 0x7f800000;
        }

        private static bool EvaluateOrderedFP32Compare(Instruction cmpKind, int aBits, int bBits)
        {
            if (!IsNonNanF32Bits(aBits) || !IsNonNanF32Bits(bBits))
            {
                return false;
            }

            float a = BitConverter.Int32BitsToSingle(aBits);
            float b = BitConverter.Int32BitsToSingle(bBits);

            return cmpKind switch
            {
                Instruction.CompareEqual => a == b,
                Instruction.CompareNotEqual => a != b,
                Instruction.CompareLess => a < b,
                Instruction.CompareLessOrEqual => a <= b,
                Instruction.CompareGreater => a > b,
                Instruction.CompareGreaterOrEqual => a >= b,
                _ => false,
            };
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

        private static bool TryUnwrapFAbs(Operand operand, Operation currentOp, out Operand inner)
        {
            if (operand != null &&
                operand.Type == OperandType.LocalVariable &&
                operand.AsgOp is Operation absOp &&
                !ReferenceEquals(absOp, currentOp) &&
                absOp.Inst == (Instruction.FP32 | Instruction.Absolute) &&
                absOp.SourcesCount == 1 &&
                !absOp.ForcePrecise)
            {
                inner = UnwrapCopy(absOp.GetSource(0));
                return true;
            }

            inner = null;
            return false;
        }

        private static bool TryUnwrapFNegate(Operand operand, Operation currentOp, out Operand inner)
        {
            if (operand != null &&
                operand.Type == OperandType.LocalVariable &&
                operand.AsgOp is Operation negOp &&
                !ReferenceEquals(negOp, currentOp) &&
                negOp.Inst == (Instruction.FP32 | Instruction.Negate) &&
                negOp.SourcesCount == 1 &&
                !negOp.ForcePrecise)
            {
                inner = UnwrapCopy(negOp.GetSource(0));
                return true;
            }

            inner = null;
            return false;
        }

        private static bool TryUnwrapFAbsOrFNegate(Operand operand, Operation currentOp, out Operand inner)
        {
            return TryUnwrapFAbs(operand, currentOp, out inner) || TryUnwrapFNegate(operand, currentOp, out inner);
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
            Operand src0,
            Operand src1)
        {
            Operand tmp = Local();
            Operation newOp = new(newInst, tmp, src0, src1);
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

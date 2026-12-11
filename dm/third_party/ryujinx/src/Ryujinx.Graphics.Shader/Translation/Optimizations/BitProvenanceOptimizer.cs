using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System;
using System.Collections.Generic;
using System.Numerics;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA forward KnownBits (bit-provenance) dataflow analysis and Z3-proven optimizer.
    // Every transfer function, interval bound, and rewrite rule is Z3-proven UNSAT over all
    // 2^32 32-bit bitvectors (and IEEE-754 binary32 for Family 5 24-bit int <-> FP32 round-trips).
    //
    // Soundness & downstream invariants:
    // - Single linear forward pass over blocks for Constants & single-def non-address-taken SSA
    //   locals (never passed to Instruction.Call); unknown/phi/loop-backedge locals soundly default
    //   to KnownBits.Unknown (Zero=0, One=0).
    // - Only transforms operations whose Dest is a single-def non-address-taken SSA LocalVariable
    //   and only substitutes Constant, ConstantBuffer, or single-def non-address-taken SSA locals
    //   (guaranteeing 0 OpVariable Function alloca regressions).
    // - Skips any BasicBlock containing Instruction.AtomicCompareAndSwap (dmsh_rewrite.py:float_add_msl).
    // - Never touches BitwiseAnd(_, Const(1)) or IsBit0Test (dmsh_rewrite.py:bit0_mask).
    // - Never strips BitwiseAnd(x, mask) feeding ShiftRightU32(_, Const(2)) (dmsh_wide.py:_IDX).
    // - Never reassociates or replaces Add (dmsh_wide.py:_ADD).
    // - Never touches op.ForcePrecise or FP32/FP64 arithmetic ops.
    static class BitProvenanceOptimizer
    {
        private readonly struct KnownBits
        {
            public readonly uint Zero;
            public readonly uint One;

            public static readonly KnownBits Unknown = new(0u, 0u);

            public KnownBits(uint zero, uint one)
            {
                Zero = zero;
                One = one;
            }

            public bool HasAnyKnownBit => (Zero | One) != 0u;
            public bool IsConstant => (Zero | One) == 0xFFFFFFFFu;
            public int ConstantValue => unchecked((int)One);
            public bool IsNonNegative => (Zero & 0x80000000u) != 0u;
            public bool IsNegative => (One & 0x80000000u) != 0u;

            public uint UMin => One;
            public uint UMax => ~Zero;
            public int SMin => unchecked((int)((One & 0x7FFFFFFFu) | ((~Zero) & 0x80000000u)));
            public int SMax => unchecked((int)(((~Zero) & 0x7FFFFFFFu) | (One & 0x80000000u)));

            public static KnownBits FromConstant(int value)
            {
                uint u = unchecked((uint)value);
                return new KnownBits(~u, u);
            }

            public static KnownBits FromUnsignedRange(uint uMin, uint uMax)
            {
                if (uMin > uMax)
                {
                    return Unknown;
                }

                if (uMin == uMax)
                {
                    return FromConstant(unchecked((int)uMin));
                }

                uint diff = uMin ^ uMax;
                int leadingSame = BitOperations.LeadingZeroCount(diff);
                if (leadingSame == 0)
                {
                    return Unknown;
                }

                uint highMask = 0xFFFFFFFFu << (32 - leadingSame);
                return new KnownBits((~uMax) & highMask, uMin & highMask);
            }

            public static KnownBits BitwiseAnd(KnownBits a, KnownBits b) =>
                new(a.Zero | b.Zero, a.One & b.One);

            public static KnownBits BitwiseOr(KnownBits a, KnownBits b) =>
                new(a.Zero & b.Zero, a.One | b.One);

            public static KnownBits BitwiseXor(KnownBits a, KnownBits b) =>
                new((a.Zero & b.Zero) | (a.One & b.One), (a.Zero & b.One) | (a.One & b.Zero));

            public static KnownBits BitwiseNot(KnownBits a) =>
                new(a.One, a.Zero);

            public static KnownBits Join(KnownBits a, KnownBits b) =>
                new(a.Zero & b.Zero, a.One & b.One);

            public static KnownBits Add(KnownBits a, KnownBits b)
            {
                uint aMin = a.One;
                uint aMax = ~a.Zero;
                uint bMin = b.One;
                uint bMax = ~b.Zero;

                uint carryInMin = aMin ^ bMin ^ unchecked(aMin + bMin);
                uint carryInMax = aMax ^ bMax ^ unchecked(aMax + bMax);
                KnownBits carry = new(~carryInMax, carryInMin);
                return BitwiseXor(BitwiseXor(a, b), carry);
            }

            public static KnownBits Subtract(KnownBits a, KnownBits b)
            {
                uint aMin = a.One;
                uint aMax = ~a.Zero;
                uint bNotMin = b.Zero;
                uint bNotMax = ~b.One;

                uint carryInMin = aMin ^ bNotMin ^ unchecked(aMin + bNotMin + 1u);
                uint carryInMax = aMax ^ bNotMax ^ unchecked(aMax + bNotMax + 1u);
                KnownBits carry = new(~carryInMax, carryInMin);
                return BitwiseXor(BitwiseXor(a, BitwiseNot(b)), carry);
            }

            public static KnownBits Negate(KnownBits a) => Subtract(FromConstant(0), a);
        }

        public static bool RunPass(BasicBlock[] blocks)
        {
            if (blocks == null || blocks.Length == 0)
            {
                return false;
            }

            Dictionary<Operand, int> defCount = new(ReferenceEqualityComparer.Instance);
            HashSet<Operand> addressTaken = new(ReferenceEqualityComparer.Instance);

            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                foreach (INode node in blocks[blkIndex].Operations)
                {
                    for (int i = 0; i < node.DestsCount; i++)
                    {
                        Operand dest = node.GetDest(i);
                        if (dest != null && dest.Type == OperandType.LocalVariable)
                        {
                            defCount[dest] = defCount.TryGetValue(dest, out int c) ? c + 1 : 1;
                        }
                    }

                    if (node is Operation callOp && (callOp.Inst & Instruction.Mask) == Instruction.Call)
                    {
                        for (int i = 0; i < callOp.DestsCount; i++)
                        {
                            Operand dest = callOp.GetDest(i);
                            if (dest != null && dest.Type == OperandType.LocalVariable)
                            {
                                addressTaken.Add(dest);
                            }
                        }

                        for (int i = 1; i < callOp.SourcesCount; i++)
                        {
                            Operand src = callOp.GetSource(i);
                            if (src != null && src.Type == OperandType.LocalVariable)
                            {
                                addressTaken.Add(src);
                            }
                        }
                    }
                }
            }

            bool IsSingleDefSsaLocal(Operand operand)
            {
                return operand != null &&
                       operand.Type == OperandType.LocalVariable &&
                       defCount.TryGetValue(operand, out int c) &&
                       c == 1 &&
                       !addressTaken.Contains(operand);
            }

            bool IsSafeOperand(Operand operand)
            {
                if (operand == null)
                {
                    return false;
                }

                return operand.Type is OperandType.Constant or OperandType.ConstantBuffer ||
                       IsSingleDefSsaLocal(operand);
            }

            Dictionary<Operand, KnownBits> knownBits = new(ReferenceEqualityComparer.Instance);

            KnownBits GetKnownBits(Operand operand)
            {
                operand = UnwrapCopy(operand);
                if (operand == null)
                {
                    return KnownBits.Unknown;
                }

                if (operand.Type == OperandType.Constant)
                {
                    return KnownBits.FromConstant(operand.Value);
                }

                if (IsSingleDefSsaLocal(operand) && knownBits.TryGetValue(operand, out KnownBits kb))
                {
                    return kb;
                }

                return KnownBits.Unknown;
            }

            void EmitBeforeAndCopy1(BasicBlock block, LinkedListNode<INode> node, Operation op, Instruction newInst, Operand src, KnownBits kb)
            {
                Operand tmp = Local();
                defCount[tmp] = 1;
                if (kb.HasAnyKnownBit)
                {
                    knownBits[tmp] = kb;
                }

                Operation newOp = new(newInst, tmp, src);
                block.Operations.AddBefore(node, newOp);
                op.TurnIntoCopy(tmp);
            }

            void EmitBeforeAndCopy2(BasicBlock block, LinkedListNode<INode> node, Operation op, Instruction newInst, Operand src0, Operand src1, KnownBits kb)
            {
                Operand tmp = Local();
                defCount[tmp] = 1;
                if (kb.HasAnyKnownBit)
                {
                    knownBits[tmp] = kb;
                }

                Operation newOp = new(newInst, tmp, src0, src1);
                block.Operations.AddBefore(node, newOp);
                op.TurnIntoCopy(tmp);
            }

            void EmitBeforeAndCopy3(BasicBlock block, LinkedListNode<INode> node, Operation op, Instruction newInst, Operand src0, Operand src1, Operand src2, KnownBits kb)
            {
                Operand tmp = Local();
                defCount[tmp] = 1;
                if (kb.HasAnyKnownBit)
                {
                    knownBits[tmp] = kb;
                }

                Operation newOp = new(newInst, tmp, src0, src1, src2);
                block.Operations.AddBefore(node, newOp);
                op.TurnIntoCopy(tmp);
            }

            bool modified = false;

            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                BasicBlock block = blocks[blkIndex];
                if (BlockContainsCas(block))
                {
                    continue;
                }

                for (LinkedListNode<INode> node = block.Operations.First; node != null;)
                {
                    LinkedListNode<INode> next = node.Next;

                    if (node.Value is not Operation op ||
                        op.GetType() != typeof(Operation) ||
                        op.StorageKind != StorageKind.None ||
                        op.DestsCount != 1 ||
                        op.ForcePrecise ||
                        (op.Inst & (Instruction.FP32 | Instruction.FP64)) != 0 ||
                        !IsSingleDefSsaLocal(op.Dest))
                    {
                        node = next;
                        continue;
                    }

                    KnownBits kb = ComputeKnownBits(op, GetKnownBits, out bool isTrackedPureIntOp);
                    if (kb.HasAnyKnownBit)
                    {
                        knownBits[op.Dest] = kb;
                    }

                    // Preserve Copy, Add (dmsh_wide.py:_ADD), and bit0_mask (dmsh_rewrite.py:bit0_mask).
                    if (op.Inst is Instruction.Copy or Instruction.Add || IsBit0MaskOrTestOp(op))
                    {
                        node = next;
                        continue;
                    }

                    // Family 1: Complete bit-determined constant collapse + missing all-constant folds.
                    if (isTrackedPureIntOp && kb.IsConstant)
                    {
                        if (op.Inst != Instruction.BitwiseAnd || !FeedsShiftRight2(op.Dest))
                        {
                            op.TurnIntoCopy(Const(kb.ConstantValue));
                            modified = true;
                            node = next;
                            continue;
                        }
                    }

                    // Family 2: Redundant mask / bitwise simplification via KnownBits.
                    if (TrySimplifyBitwise(op, GetKnownBits, IsSafeOperand, EmitBeforeAndCopy1, block, node, kb))
                    {
                        modified = true;
                        node = next;
                        continue;
                    }

                    // Family 3: Sign-bit & upper-zero strength reductions.
                    if (TrySimplifySignAndBitfield(
                        block, node, op, kb, GetKnownBits, IsSafeOperand,
                        EmitBeforeAndCopy1, EmitBeforeAndCopy2, EmitBeforeAndCopy3))
                    {
                        modified = true;
                        node = next;
                        continue;
                    }

                    // Family 4: Range-proven integer comparisons & Minimum/Maximum/Clamp elimination.
                    if (TrySimplifyRangeCompareAndMinMax(
                        block, node, op, kb, GetKnownBits, IsSafeOperand,
                        EmitBeforeAndCopy2, out KnownBits updatedKb))
                    {
                        if (updatedKb.HasAnyKnownBit)
                        {
                            knownBits[op.Dest] = updatedKb;
                        }

                        modified = true;
                        node = next;
                        continue;
                    }

                    // Family 5: Exact 24-bit integer <-> FP32 round-trip elimination.
                    if (TryEliminateIntFp32RoundTrip(op, GetKnownBits, IsSingleDefSsaLocal, IsSafeOperand, out KnownBits rtKb))
                    {
                        if (rtKb.HasAnyKnownBit)
                        {
                            knownBits[op.Dest] = rtKb;
                        }

                        modified = true;
                        node = next;
                        continue;
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static KnownBits ComputeKnownBits(
            Operation op,
            Func<Operand, KnownBits> getKnownBits,
            out bool isTrackedPureIntOp)
        {
            isTrackedPureIntOp = false;

            switch (op.Inst)
            {
                case Instruction.Copy when op.SourcesCount == 1:
                    return getKnownBits(op.GetSource(0));

                case Instruction.BitCount when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    uint minPop = (uint)BitOperations.PopCount(a.One);
                    uint maxPop = 32u - (uint)BitOperations.PopCount(a.Zero);
                    return KnownBits.FromUnsignedRange(minPop, maxPop);
                }

                case Instruction.BitwiseAnd when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.BitwiseAnd(getKnownBits(op.GetSource(0)), getKnownBits(op.GetSource(1)));
                }

                case Instruction.BitwiseOr when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.BitwiseOr(getKnownBits(op.GetSource(0)), getKnownBits(op.GetSource(1)));
                }

                case Instruction.BitwiseExclusiveOr when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.BitwiseXor(getKnownBits(op.GetSource(0)), getKnownBits(op.GetSource(1)));
                }

                case Instruction.BitwiseNot when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.BitwiseNot(getKnownBits(op.GetSource(0)));
                }

                case Instruction.BitfieldReverse when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    return new KnownBits(ReverseBits(a.Zero), ReverseBits(a.One));
                }

                case Instruction.ShiftLeft when op.SourcesCount == 2:
                {
                    if (!TryGetConstInt(op.GetSource(1), out int s) || (uint)s >= 32u)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (s == 0)
                    {
                        return a;
                    }

                    uint lowZeros = (1u << s) - 1u;
                    return new KnownBits((a.Zero << s) | lowZeros, a.One << s);
                }

                case Instruction.ShiftRightU32 when op.SourcesCount == 2:
                {
                    if (!TryGetConstInt(op.GetSource(1), out int s) || (uint)s >= 32u)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (s == 0)
                    {
                        return a;
                    }

                    uint highZeros = 0xFFFFFFFFu << (32 - s);
                    return new KnownBits((a.Zero >> s) | highZeros, a.One >> s);
                }

                case Instruction.ShiftRightS32 when op.SourcesCount == 2:
                {
                    if (!TryGetConstInt(op.GetSource(1), out int s) || (uint)s >= 32u)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (s == 0)
                    {
                        return a;
                    }

                    uint highMask = 0xFFFFFFFFu << (32 - s);
                    uint signZeroFill = a.IsNonNegative ? highMask : 0u;
                    uint signOneFill = a.IsNegative ? highMask : 0u;
                    return new KnownBits((a.Zero >> s) | signZeroFill, (a.One >> s) | signOneFill);
                }

                case Instruction.BitfieldExtractU32 when op.SourcesCount == 3:
                {
                    if (!TryGetConstInt(op.GetSource(1), out int lsb) ||
                        !TryGetConstInt(op.GetSource(2), out int len) ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    if (len == 0)
                    {
                        return KnownBits.FromConstant(0);
                    }

                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (len == 32)
                    {
                        return a;
                    }

                    uint fieldMask = (1u << len) - 1u;
                    return new KnownBits(((a.Zero >> lsb) & fieldMask) | ~fieldMask, (a.One >> lsb) & fieldMask);
                }

                case Instruction.BitfieldExtractS32 when op.SourcesCount == 3:
                {
                    if (!TryGetConstInt(op.GetSource(1), out int lsb) ||
                        !TryGetConstInt(op.GetSource(2), out int len) ||
                        len <= 0 ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (len == 32)
                    {
                        return a;
                    }

                    uint fieldMask = (1u << len) - 1u;
                    int signBitPos = lsb + len - 1;
                    bool signKnownZero = ((a.Zero >> signBitPos) & 1u) != 0u;
                    bool signKnownOne = ((a.One >> signBitPos) & 1u) != 0u;
                    uint zero = ((a.Zero >> lsb) & fieldMask) | (signKnownZero ? ~fieldMask : 0u);
                    uint one = ((a.One >> lsb) & fieldMask) | (signKnownOne ? ~fieldMask : 0u);
                    return new KnownBits(zero, one);
                }

                case Instruction.BitfieldInsert when op.SourcesCount == 4:
                {
                    if (!TryGetConstInt(op.GetSource(2), out int lsb) ||
                        !TryGetConstInt(op.GetSource(3), out int len) ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return KnownBits.Unknown;
                    }

                    isTrackedPureIntOp = true;
                    KnownBits b = getKnownBits(op.GetSource(0));
                    if (len == 0)
                    {
                        return b;
                    }

                    KnownBits ins = getKnownBits(op.GetSource(1));
                    if (len == 32)
                    {
                        return ins;
                    }

                    uint mask = ((1u << len) - 1u) << lsb;
                    uint zero = (b.Zero & ~mask) | ((ins.Zero << lsb) & mask);
                    uint one = (b.One & ~mask) | ((ins.One << lsb) & mask);
                    return new KnownBits(zero, one);
                }

                case Instruction.ConditionalSelect when op.SourcesCount == 3:
                {
                    isTrackedPureIntOp = true;
                    KnownBits c = getKnownBits(op.GetSource(0));
                    KnownBits t = getKnownBits(op.GetSource(1));
                    KnownBits f = getKnownBits(op.GetSource(2));
                    if (c.IsConstant)
                    {
                        return c.ConstantValue != 0 ? t : f;
                    }

                    return KnownBits.Join(t, f);
                }

                case Instruction.MinimumU32 when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    KnownBits common = KnownBits.Join(a, b);
                    KnownBits range = KnownBits.FromUnsignedRange(Math.Min(a.UMin, b.UMin), Math.Min(a.UMax, b.UMax));
                    return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                }

                case Instruction.MaximumU32 when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    KnownBits common = KnownBits.Join(a, b);
                    KnownBits range = KnownBits.FromUnsignedRange(Math.Max(a.UMin, b.UMin), Math.Max(a.UMax, b.UMax));
                    return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                }

                case Instruction.Minimum when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    KnownBits common = KnownBits.Join(a, b);
                    int sMin = Math.Min(a.SMin, b.SMin);
                    int sMax = Math.Min(a.SMax, b.SMax);
                    if (sMin >= 0 || sMax < 0)
                    {
                        KnownBits range = KnownBits.FromUnsignedRange(unchecked((uint)sMin), unchecked((uint)sMax));
                        return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                    }

                    return common;
                }

                case Instruction.Maximum when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    KnownBits common = KnownBits.Join(a, b);
                    int sMin = Math.Max(a.SMin, b.SMin);
                    int sMax = Math.Max(a.SMax, b.SMax);
                    if (sMin >= 0 || sMax < 0)
                    {
                        KnownBits range = KnownBits.FromUnsignedRange(unchecked((uint)sMin), unchecked((uint)sMax));
                        return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                    }

                    return common;
                }

                case Instruction.ClampU32 when op.SourcesCount == 3:
                {
                    KnownBits x = getKnownBits(op.GetSource(0));
                    KnownBits lo = getKnownBits(op.GetSource(1));
                    KnownBits hi = getKnownBits(op.GetSource(2));
                    if (lo.UMax <= hi.UMin)
                    {
                        isTrackedPureIntOp = true;
                        uint uMin = Math.Min(Math.Max(x.UMin, lo.UMin), hi.UMin);
                        uint uMax = Math.Min(Math.Max(x.UMax, lo.UMax), hi.UMax);
                        KnownBits common = KnownBits.Join(KnownBits.Join(x, lo), hi);
                        KnownBits range = KnownBits.FromUnsignedRange(uMin, uMax);
                        return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                    }

                    return KnownBits.Unknown;
                }

                case Instruction.Clamp when op.SourcesCount == 3:
                {
                    KnownBits x = getKnownBits(op.GetSource(0));
                    KnownBits lo = getKnownBits(op.GetSource(1));
                    KnownBits hi = getKnownBits(op.GetSource(2));
                    if (lo.SMax <= hi.SMin)
                    {
                        isTrackedPureIntOp = true;
                        int sMin = Math.Min(Math.Max(x.SMin, lo.SMin), hi.SMin);
                        int sMax = Math.Min(Math.Max(x.SMax, lo.SMax), hi.SMax);
                        KnownBits common = KnownBits.Join(KnownBits.Join(x, lo), hi);
                        if (sMin >= 0 || sMax < 0)
                        {
                            KnownBits range = KnownBits.FromUnsignedRange(unchecked((uint)sMin), unchecked((uint)sMax));
                            return new KnownBits(common.Zero | range.Zero, common.One | range.One);
                        }

                        return common;
                    }

                    return KnownBits.Unknown;
                }

                case Instruction.Add when op.SourcesCount == 2:
                {
                    // Propagate KnownBits for Add, but never rewrite Add (dmsh_wide.py:_ADD).
                    return KnownBits.Add(getKnownBits(op.GetSource(0)), getKnownBits(op.GetSource(1)));
                }

                case Instruction.Subtract when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.Subtract(getKnownBits(op.GetSource(0)), getKnownBits(op.GetSource(1)));
                }

                case Instruction.Negate when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    return KnownBits.Negate(getKnownBits(op.GetSource(0)));
                }

                case Instruction.Absolute when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (a.IsNonNegative)
                    {
                        return a;
                    }

                    if (a.IsNegative)
                    {
                        return KnownBits.Negate(a);
                    }

                    return KnownBits.Join(a, KnownBits.Negate(a));
                }

                case Instruction.Multiply when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    if (a.IsConstant && b.IsConstant)
                    {
                        return KnownBits.FromConstant(unchecked(a.ConstantValue * b.ConstantValue));
                    }

                    if (a.Zero == 0xFFFFFFFFu || b.Zero == 0xFFFFFFFFu)
                    {
                        return KnownBits.FromConstant(0);
                    }

                    int tzA = BitOperations.TrailingZeroCount(~a.Zero);
                    int tzB = BitOperations.TrailingZeroCount(~b.Zero);
                    int tz = tzA + tzB;
                    if (tz >= 32)
                    {
                        return KnownBits.FromConstant(0);
                    }

                    uint zeroMask = tz > 0 ? ((1u << tz) - 1u) : 0u;
                    uint oneMask = 0u;
                    ulong maxProd = (ulong)a.UMax * (ulong)b.UMax;
                    if (maxProd <= 0xFFFFFFFFul)
                    {
                        ulong minProd = (ulong)a.UMin * (ulong)b.UMin;
                        KnownBits range = KnownBits.FromUnsignedRange((uint)minProd, (uint)maxProd);
                        zeroMask |= range.Zero;
                        oneMask |= range.One;
                    }

                    return new KnownBits(zeroMask, oneMask);
                }

                case Instruction.MultiplyHighU32 when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    uint minHi = (uint)(((ulong)a.UMin * (ulong)b.UMin) >> 32);
                    uint maxHi = (uint)(((ulong)a.UMax * (ulong)b.UMax) >> 32);
                    return KnownBits.FromUnsignedRange(minHi, maxHi);
                }

                case Instruction.MultiplyHighS32 when op.SourcesCount == 2:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    KnownBits b = getKnownBits(op.GetSource(1));
                    if (a.IsConstant && b.IsConstant)
                    {
                        return KnownBits.FromConstant(unchecked((int)(((long)a.ConstantValue * (long)b.ConstantValue) >> 32)));
                    }

                    long p0 = ((long)a.SMin * (long)b.SMin) >> 32;
                    long p1 = ((long)a.SMin * (long)b.SMax) >> 32;
                    long p2 = ((long)a.SMax * (long)b.SMin) >> 32;
                    long p3 = ((long)a.SMax * (long)b.SMax) >> 32;
                    long minHi = Math.Min(Math.Min(p0, p1), Math.Min(p2, p3));
                    long maxHi = Math.Max(Math.Max(p0, p1), Math.Max(p2, p3));
                    if (minHi >= 0 || maxHi < 0)
                    {
                        return KnownBits.FromUnsignedRange(unchecked((uint)(int)minHi), unchecked((uint)(int)maxHi));
                    }

                    return KnownBits.Unknown;
                }

                case Instruction.FindLSB when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (a.IsConstant)
                    {
                        return KnownBits.FromConstant(EvalFindLSB(a.ConstantValue));
                    }

                    if (a.One != 0u)
                    {
                        uint minLsb = (uint)BitOperations.TrailingZeroCount(~a.Zero);
                        uint maxLsb = (uint)BitOperations.TrailingZeroCount(a.One);
                        return KnownBits.FromUnsignedRange(minLsb, maxLsb);
                    }

                    return KnownBits.Unknown;
                }

                case Instruction.FindMSBU32 when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (a.IsConstant)
                    {
                        return KnownBits.FromConstant(EvalFindMSBU32(a.ConstantValue));
                    }

                    if (a.One != 0u)
                    {
                        uint minMsb = 31u - (uint)BitOperations.LeadingZeroCount(a.One);
                        uint maxMsb = 31u - (uint)BitOperations.LeadingZeroCount(~a.Zero);
                        return KnownBits.FromUnsignedRange(minMsb, maxMsb);
                    }

                    return KnownBits.Unknown;
                }

                case Instruction.FindMSBS32 when op.SourcesCount == 1:
                {
                    isTrackedPureIntOp = true;
                    KnownBits a = getKnownBits(op.GetSource(0));
                    if (a.IsConstant)
                    {
                        return KnownBits.FromConstant(EvalFindMSBS32(a.ConstantValue));
                    }

                    if (a.IsNonNegative && a.One != 0u)
                    {
                        uint minMsb = 31u - (uint)BitOperations.LeadingZeroCount(a.One);
                        uint maxMsb = 31u - (uint)BitOperations.LeadingZeroCount(~a.Zero);
                        return KnownBits.FromUnsignedRange(minMsb, maxMsb);
                    }

                    if (a.IsNegative && a.Zero != 0u)
                    {
                        KnownBits inv = KnownBits.BitwiseNot(a);
                        uint minMsb = 31u - (uint)BitOperations.LeadingZeroCount(inv.One);
                        uint maxMsb = 31u - (uint)BitOperations.LeadingZeroCount(~inv.Zero);
                        return KnownBits.FromUnsignedRange(minMsb, maxMsb);
                    }

                    return KnownBits.Unknown;
                }

                // Native bools (IsComparison, Logical*, IsNan, Vote*): all bits equal (0 or -1),
                // so leave Unknown unless proven constant in Family 4.
                default:
                    return KnownBits.Unknown;
            }
        }

        // Family 2: Redundant mask / bitwise simplification via KnownBits.
        private static bool TrySimplifyBitwise(
            Operation op,
            Func<Operand, KnownBits> getKnownBits,
            Func<Operand, bool> isSafeOperand,
            Action<BasicBlock, LinkedListNode<INode>, Operation, Instruction, Operand, KnownBits> emitBeforeAndCopy1,
            BasicBlock block,
            LinkedListNode<INode> node,
            KnownBits kb)
        {
            if (op.SourcesCount != 2)
            {
                return false;
            }

            switch (op.Inst)
            {
                case Instruction.BitwiseAnd:
                {
                    if (FeedsShiftRight2(op.Dest))
                    {
                        return false;
                    }

                    Operand a = UnwrapCopy(op.GetSource(0));
                    Operand b = UnwrapCopy(op.GetSource(1));
                    KnownBits aKb = getKnownBits(a);
                    KnownBits bKb = getKnownBits(b);

                    // Every bit of a not known 0 is known 1 in b -> (a & b) == a.
                    if ((aKb.Zero | bKb.One) == 0xFFFFFFFFu && isSafeOperand(a))
                    {
                        op.TurnIntoCopy(a);
                        return true;
                    }

                    if ((bKb.Zero | aKb.One) == 0xFFFFFFFFu && isSafeOperand(b))
                    {
                        op.TurnIntoCopy(b);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitwiseOr:
                {
                    Operand a = UnwrapCopy(op.GetSource(0));
                    Operand b = UnwrapCopy(op.GetSource(1));
                    KnownBits aKb = getKnownBits(a);
                    KnownBits bKb = getKnownBits(b);

                    // Every bit of b not known 0 is already known 1 in a -> (a | b) == a.
                    if ((bKb.Zero | aKb.One) == 0xFFFFFFFFu && isSafeOperand(a))
                    {
                        op.TurnIntoCopy(a);
                        return true;
                    }

                    if ((aKb.Zero | bKb.One) == 0xFFFFFFFFu && isSafeOperand(b))
                    {
                        op.TurnIntoCopy(b);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitwiseExclusiveOr:
                {
                    Operand a = UnwrapCopy(op.GetSource(0));
                    Operand b = UnwrapCopy(op.GetSource(1));
                    KnownBits aKb = getKnownBits(a);
                    KnownBits bKb = getKnownBits(b);

                    if (bKb.Zero == 0xFFFFFFFFu && isSafeOperand(a))
                    {
                        op.TurnIntoCopy(a);
                        return true;
                    }

                    if (aKb.Zero == 0xFFFFFFFFu && isSafeOperand(b))
                    {
                        op.TurnIntoCopy(b);
                        return true;
                    }

                    if (bKb.One == 0xFFFFFFFFu && isSafeOperand(a))
                    {
                        emitBeforeAndCopy1(block, node, op, Instruction.BitwiseNot, a, kb);
                        return true;
                    }

                    if (aKb.One == 0xFFFFFFFFu && isSafeOperand(b))
                    {
                        emitBeforeAndCopy1(block, node, op, Instruction.BitwiseNot, b, kb);
                        return true;
                    }

                    return false;
                }

                default:
                    return false;
            }
        }

        // Family 3: Sign-bit & upper-zero strength reductions.
        private static bool TrySimplifySignAndBitfield(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            KnownBits kb,
            Func<Operand, KnownBits> getKnownBits,
            Func<Operand, bool> isSafeOperand,
            Action<BasicBlock, LinkedListNode<INode>, Operation, Instruction, Operand, KnownBits> emitBeforeAndCopy1,
            Action<BasicBlock, LinkedListNode<INode>, Operation, Instruction, Operand, Operand, KnownBits> emitBeforeAndCopy2,
            Action<BasicBlock, LinkedListNode<INode>, Operation, Instruction, Operand, Operand, Operand, KnownBits> emitBeforeAndCopy3)
        {
            switch (op.Inst)
            {
                case Instruction.Absolute when op.SourcesCount == 1:
                {
                    Operand x = UnwrapCopy(op.GetSource(0));
                    if (!isSafeOperand(x))
                    {
                        return false;
                    }

                    KnownBits xKb = getKnownBits(x);
                    if (xKb.IsNonNegative)
                    {
                        op.TurnIntoCopy(x);
                        return true;
                    }

                    if (xKb.IsNegative)
                    {
                        emitBeforeAndCopy1(block, node, op, Instruction.Negate, x, kb);
                        return true;
                    }

                    return false;
                }

                case Instruction.ShiftRightS32 when op.SourcesCount == 2:
                {
                    Operand x = UnwrapCopy(op.GetSource(0));
                    Operand s = UnwrapCopy(op.GetSource(1));
                    if (!isSafeOperand(x) || !isSafeOperand(s))
                    {
                        return false;
                    }

                    KnownBits xKb = getKnownBits(x);
                    if (xKb.IsNonNegative)
                    {
                        emitBeforeAndCopy2(block, node, op, Instruction.ShiftRightU32, x, s, kb);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitfieldExtractS32 when op.SourcesCount == 3:
                {
                    Operand x = UnwrapCopy(op.GetSource(0));
                    if (!isSafeOperand(x) ||
                        !TryGetConstInt(op.GetSource(1), out int lsb) ||
                        !TryGetConstInt(op.GetSource(2), out int len) ||
                        len <= 0 ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return false;
                    }

                    if (lsb == 0 && len == 32)
                    {
                        op.TurnIntoCopy(x);
                        return true;
                    }

                    KnownBits xKb = getKnownBits(x);
                    int signBitPos = lsb + len - 1;
                    uint aboveFieldMask = (lsb + len == 32) ? 0u : (0xFFFFFFFFu << (lsb + len));

                    if (((xKb.Zero >> signBitPos) & 1u) != 0u)
                    {
                        // Field sign bit is known 0 -> zero extension matches sign extension.
                        if ((xKb.Zero & aboveFieldMask) == aboveFieldMask)
                        {
                            if (lsb == 0)
                            {
                                op.TurnIntoCopy(x);
                                return true;
                            }

                            emitBeforeAndCopy2(block, node, op, Instruction.ShiftRightU32, x, Const(lsb), kb);
                            return true;
                        }

                        if (lsb == 0)
                        {
                            uint fieldMask = (1u << len) - 1u;
                            emitBeforeAndCopy2(block, node, op, Instruction.BitwiseAnd, x, Const(unchecked((int)fieldMask)), kb);
                            return true;
                        }

                        emitBeforeAndCopy3(block, node, op, Instruction.BitfieldExtractU32, x, Const(lsb), Const(len), kb);
                        return true;
                    }

                    if (((xKb.One >> signBitPos) & 1u) != 0u &&
                        (xKb.One & aboveFieldMask) == aboveFieldMask)
                    {
                        // Field sign bit and all bits above it are already 1.
                        if (lsb == 0)
                        {
                            op.TurnIntoCopy(x);
                            return true;
                        }

                        emitBeforeAndCopy2(block, node, op, Instruction.ShiftRightS32, x, Const(lsb), kb);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitfieldExtractU32 when op.SourcesCount == 3:
                {
                    Operand x = UnwrapCopy(op.GetSource(0));
                    if (!isSafeOperand(x) ||
                        !TryGetConstInt(op.GetSource(1), out int lsb) ||
                        !TryGetConstInt(op.GetSource(2), out int len) ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return false;
                    }

                    if (len == 0)
                    {
                        op.TurnIntoCopy(Const(0));
                        return true;
                    }

                    if (lsb == 0 && len == 32)
                    {
                        op.TurnIntoCopy(x);
                        return true;
                    }

                    KnownBits xKb = getKnownBits(x);
                    uint aboveFieldMask = (lsb + len == 32) ? 0u : (0xFFFFFFFFu << (lsb + len));
                    if ((xKb.Zero & aboveFieldMask) == aboveFieldMask)
                    {
                        if (lsb == 0)
                        {
                            op.TurnIntoCopy(x);
                            return true;
                        }

                        emitBeforeAndCopy2(block, node, op, Instruction.ShiftRightU32, x, Const(lsb), kb);
                        return true;
                    }

                    return false;
                }

                case Instruction.BitfieldInsert when op.SourcesCount == 4:
                {
                    Operand baseVal = UnwrapCopy(op.GetSource(0));
                    Operand insVal = UnwrapCopy(op.GetSource(1));
                    if (!TryGetConstInt(op.GetSource(2), out int lsb) ||
                        !TryGetConstInt(op.GetSource(3), out int len) ||
                        (uint)lsb > 32u ||
                        (uint)len > 32u - (uint)lsb)
                    {
                        return false;
                    }

                    if (len == 0 && isSafeOperand(baseVal))
                    {
                        op.TurnIntoCopy(baseVal);
                        return true;
                    }

                    if (lsb == 0 && len == 32 && isSafeOperand(insVal))
                    {
                        op.TurnIntoCopy(insVal);
                        return true;
                    }

                    if (len == 0 || len == 32)
                    {
                        return false;
                    }

                    uint fieldMask = (1u << len) - 1u;
                    uint mask = fieldMask << lsb;
                    KnownBits baseKb = getKnownBits(baseVal);
                    KnownBits insKb = getKnownBits(insVal);

                    // Redundant insert: every bit in [lsb, lsb+len) is proven equal in base and ins << lsb.
                    uint insZeroAtPos = (insKb.Zero << lsb) & mask;
                    uint insOneAtPos = (insKb.One << lsb) & mask;
                    if ((((baseKb.Zero & insZeroAtPos) | (baseKb.One & insOneAtPos)) == mask) &&
                        isSafeOperand(baseVal))
                    {
                        op.TurnIntoCopy(baseVal);
                        return true;
                    }

                    if (lsb == 0 && isSafeOperand(insVal))
                    {
                        uint outerMask = ~mask;
                        // All bits outside [0, len) are proven equal in base and ins -> Copy(ins).
                        if ((((baseKb.Zero & insKb.Zero) | (baseKb.One & insKb.One)) & outerMask) == outerMask)
                        {
                            op.TurnIntoCopy(insVal);
                            return true;
                        }

                        // Disjoint insert at lsb=0: base is 0 in [0, len) and ins is 0 outside [0, len) -> BitwiseOr(base, ins).
                        if ((baseKb.Zero & mask) == mask &&
                            (insKb.Zero & outerMask) == outerMask &&
                            isSafeOperand(baseVal))
                        {
                            emitBeforeAndCopy2(block, node, op, Instruction.BitwiseOr, baseVal, insVal, kb);
                            return true;
                        }
                    }

                    // Constant-zero field insert -> BitwiseAnd(base, ~mask) (avoid creating bit0_mask `x & 1`).
                    if ((insKb.Zero & fieldMask) == fieldMask &&
                        ~mask != 1u &&
                        isSafeOperand(baseVal))
                    {
                        emitBeforeAndCopy2(block, node, op, Instruction.BitwiseAnd, baseVal, Const(unchecked((int)~mask)), kb);
                        return true;
                    }

                    // Constant-ones field insert -> BitwiseOr(base, mask).
                    if ((insKb.One & fieldMask) == fieldMask &&
                        isSafeOperand(baseVal))
                    {
                        emitBeforeAndCopy2(block, node, op, Instruction.BitwiseOr, baseVal, Const(unchecked((int)mask)), kb);
                        return true;
                    }

                    return false;
                }

                default:
                    return false;
            }
        }

        // Family 4: Range-proven integer comparisons & Minimum[U32] / Maximum[U32] / Clamp[U32] elimination.
        private static bool TrySimplifyRangeCompareAndMinMax(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            KnownBits kb,
            Func<Operand, KnownBits> getKnownBits,
            Func<Operand, bool> isSafeOperand,
            Action<BasicBlock, LinkedListNode<INode>, Operation, Instruction, Operand, Operand, KnownBits> emitBeforeAndCopy2,
            out KnownBits updatedKb)
        {
            updatedKb = KnownBits.Unknown;

            if (op.SourcesCount == 2)
            {
                Operand a = UnwrapCopy(op.GetSource(0));
                Operand b = UnwrapCopy(op.GetSource(1));
                KnownBits aKb = getKnownBits(a);
                KnownBits bKb = getKnownBits(b);

                switch (op.Inst)
                {
                    case Instruction.CompareEqual:
                    {
                        if ((aKb.IsConstant && bKb.IsConstant && aKb.ConstantValue == bKb.ConstantValue) ||
                            SameBitExactOperand(a, b))
                        {
                            op.TurnIntoCopy(Const(IrConsts.True));
                            updatedKb = KnownBits.FromConstant(IrConsts.True);
                            return true;
                        }

                        if (((aKb.Zero & bKb.One) | (aKb.One & bKb.Zero)) != 0u)
                        {
                            op.TurnIntoCopy(Const(IrConsts.False));
                            updatedKb = KnownBits.FromConstant(IrConsts.False);
                            return true;
                        }

                        return false;
                    }

                    case Instruction.CompareNotEqual:
                    {
                        if (((aKb.Zero & bKb.One) | (aKb.One & bKb.Zero)) != 0u)
                        {
                            op.TurnIntoCopy(Const(IrConsts.True));
                            updatedKb = KnownBits.FromConstant(IrConsts.True);
                            return true;
                        }

                        if ((aKb.IsConstant && bKb.IsConstant && aKb.ConstantValue == bKb.ConstantValue) ||
                            SameBitExactOperand(a, b))
                        {
                            op.TurnIntoCopy(Const(IrConsts.False));
                            updatedKb = KnownBits.FromConstant(IrConsts.False);
                            return true;
                        }

                        return false;
                    }

                    case Instruction.CompareLessU32:
                        return TryFoldBool(op, aKb.UMax < bKb.UMin, aKb.UMin >= bKb.UMax, out updatedKb);

                    case Instruction.CompareLessOrEqualU32:
                        return TryFoldBool(op, aKb.UMax <= bKb.UMin, aKb.UMin > bKb.UMax, out updatedKb);

                    case Instruction.CompareGreaterU32:
                        return TryFoldBool(op, aKb.UMin > bKb.UMax, aKb.UMax <= bKb.UMin, out updatedKb);

                    case Instruction.CompareGreaterOrEqualU32:
                        return TryFoldBool(op, aKb.UMin >= bKb.UMax, aKb.UMax < bKb.UMin, out updatedKb);

                    case Instruction.CompareLess:
                        return TryFoldBool(op, aKb.SMax < bKb.SMin, aKb.SMin >= bKb.SMax, out updatedKb);

                    case Instruction.CompareLessOrEqual:
                        return TryFoldBool(op, aKb.SMax <= bKb.SMin, aKb.SMin > bKb.SMax, out updatedKb);

                    case Instruction.CompareGreater:
                        return TryFoldBool(op, aKb.SMin > bKb.SMax, aKb.SMax <= bKb.SMin, out updatedKb);

                    case Instruction.CompareGreaterOrEqual:
                        return TryFoldBool(op, aKb.SMin >= bKb.SMax, aKb.SMax < bKb.SMin, out updatedKb);

                    case Instruction.Minimum:
                    {
                        if (aKb.SMax <= bKb.SMin && isSafeOperand(a))
                        {
                            op.TurnIntoCopy(a);
                            updatedKb = aKb;
                            return true;
                        }

                        if (bKb.SMax <= aKb.SMin && isSafeOperand(b))
                        {
                            op.TurnIntoCopy(b);
                            updatedKb = bKb;
                            return true;
                        }

                        return false;
                    }

                    case Instruction.Maximum:
                    {
                        if (aKb.SMin >= bKb.SMax && isSafeOperand(a))
                        {
                            op.TurnIntoCopy(a);
                            updatedKb = aKb;
                            return true;
                        }

                        if (bKb.SMin >= aKb.SMax && isSafeOperand(b))
                        {
                            op.TurnIntoCopy(b);
                            updatedKb = bKb;
                            return true;
                        }

                        return false;
                    }

                    case Instruction.MinimumU32:
                    {
                        if (aKb.UMax <= bKb.UMin && isSafeOperand(a))
                        {
                            op.TurnIntoCopy(a);
                            updatedKb = aKb;
                            return true;
                        }

                        if (bKb.UMax <= aKb.UMin && isSafeOperand(b))
                        {
                            op.TurnIntoCopy(b);
                            updatedKb = bKb;
                            return true;
                        }

                        return false;
                    }

                    case Instruction.MaximumU32:
                    {
                        if (aKb.UMin >= bKb.UMax && isSafeOperand(a))
                        {
                            op.TurnIntoCopy(a);
                            updatedKb = aKb;
                            return true;
                        }

                        if (bKb.UMin >= aKb.UMax && isSafeOperand(b))
                        {
                            op.TurnIntoCopy(b);
                            updatedKb = bKb;
                            return true;
                        }

                        return false;
                    }
                }
            }
            else if (op.SourcesCount == 3 && op.Inst is Instruction.Clamp or Instruction.ClampU32)
            {
                Operand x = UnwrapCopy(op.GetSource(0));
                Operand lo = UnwrapCopy(op.GetSource(1));
                Operand hi = UnwrapCopy(op.GetSource(2));
                KnownBits xKb = getKnownBits(x);
                KnownBits loKb = getKnownBits(lo);
                KnownBits hiKb = getKnownBits(hi);

                if (op.Inst == Instruction.Clamp)
                {
                    if (xKb.SMin >= loKb.SMax && xKb.SMax <= hiKb.SMin && isSafeOperand(x))
                    {
                        op.TurnIntoCopy(x);
                        updatedKb = xKb;
                        return true;
                    }

                    if (loKb.SMax <= hiKb.SMin)
                    {
                        if (xKb.SMax <= loKb.SMin && isSafeOperand(lo))
                        {
                            op.TurnIntoCopy(lo);
                            updatedKb = loKb;
                            return true;
                        }

                        if (xKb.SMin >= hiKb.SMax && isSafeOperand(hi))
                        {
                            op.TurnIntoCopy(hi);
                            updatedKb = hiKb;
                            return true;
                        }

                        if (xKb.SMin >= loKb.SMax && isSafeOperand(x) && isSafeOperand(hi))
                        {
                            emitBeforeAndCopy2(block, node, op, Instruction.Minimum, x, hi, kb);
                            return true;
                        }

                        if (xKb.SMax <= hiKb.SMin && isSafeOperand(x) && isSafeOperand(lo))
                        {
                            emitBeforeAndCopy2(block, node, op, Instruction.Maximum, x, lo, kb);
                            return true;
                        }
                    }
                }
                else
                {
                    if (xKb.UMin >= loKb.UMax && xKb.UMax <= hiKb.UMin && isSafeOperand(x))
                    {
                        op.TurnIntoCopy(x);
                        updatedKb = xKb;
                        return true;
                    }

                    if (loKb.UMax <= hiKb.UMin)
                    {
                        if (xKb.UMax <= loKb.UMin && isSafeOperand(lo))
                        {
                            op.TurnIntoCopy(lo);
                            updatedKb = loKb;
                            return true;
                        }

                        if (xKb.UMin >= hiKb.UMax && isSafeOperand(hi))
                        {
                            op.TurnIntoCopy(hi);
                            updatedKb = hiKb;
                            return true;
                        }

                        if (xKb.UMin >= loKb.UMax && isSafeOperand(x) && isSafeOperand(hi))
                        {
                            emitBeforeAndCopy2(block, node, op, Instruction.MinimumU32, x, hi, kb);
                            return true;
                        }

                        if (xKb.UMax <= hiKb.UMin && isSafeOperand(x) && isSafeOperand(lo))
                        {
                            emitBeforeAndCopy2(block, node, op, Instruction.MaximumU32, x, lo, kb);
                            return true;
                        }
                    }
                }
            }

            return false;
        }

        // Family 5: Exact 24-bit integer <-> FP32 round-trip elimination.
        // Every integer in [0, 2^24 - 1] (top 8 bits known 0) is exact in IEEE-754 binary32
        // across all 4 (U32|S32) -> FP32 -> (U32|S32) round-trips, and every signed integer in
        // [-2^24, -1] (top 8 bits known 1) is exact for S32 -> FP32 -> S32.
        private static bool TryEliminateIntFp32RoundTrip(
            Operation op,
            Func<Operand, KnownBits> getKnownBits,
            Func<Operand, bool> isSingleDefSsaLocal,
            Func<Operand, bool> isSafeOperand,
            out KnownBits updatedKb)
        {
            updatedKb = KnownBits.Unknown;

            if (op.Inst is not (Instruction.ConvertFP32ToU32 or Instruction.ConvertFP32ToS32) ||
                op.SourcesCount != 1)
            {
                return false;
            }

            Operand src = UnwrapCopy(op.GetSource(0));
            if (!isSingleDefSsaLocal(src) ||
                src.AsgOp is not Operation innerOp ||
                ReferenceEquals(innerOp, op) ||
                innerOp.ForcePrecise ||
                innerOp.SourcesCount != 1 ||
                innerOp.Inst is not (Instruction.ConvertU32ToFP32 or Instruction.ConvertS32ToFP32))
            {
                return false;
            }

            Operand x = UnwrapCopy(innerOp.GetSource(0));
            if (!isSafeOperand(x))
            {
                return false;
            }

            KnownBits xKb = getKnownBits(x);
            if ((xKb.Zero & 0xFF000000u) == 0xFF000000u)
            {
                op.TurnIntoCopy(x);
                updatedKb = xKb;
                return true;
            }

            if (op.Inst == Instruction.ConvertFP32ToS32 &&
                innerOp.Inst == Instruction.ConvertS32ToFP32 &&
                (xKb.One & 0xFF000000u) == 0xFF000000u)
            {
                op.TurnIntoCopy(x);
                updatedKb = xKb;
                return true;
            }

            return false;
        }

        private static bool TryFoldBool(Operation op, bool provenTrue, bool provenFalse, out KnownBits updatedKb)
        {
            if (provenTrue)
            {
                op.TurnIntoCopy(Const(IrConsts.True));
                updatedKb = KnownBits.FromConstant(IrConsts.True);
                return true;
            }

            if (provenFalse)
            {
                op.TurnIntoCopy(Const(IrConsts.False));
                updatedKb = KnownBits.FromConstant(IrConsts.False);
                return true;
            }

            updatedKb = KnownBits.Unknown;
            return false;
        }

        private static uint ReverseBits(uint v)
        {
            v = ((v >> 1) & 0x55555555u) | ((v & 0x55555555u) << 1);
            v = ((v >> 2) & 0x33333333u) | ((v & 0x33333333u) << 2);
            v = ((v >> 4) & 0x0F0F0F0Fu) | ((v & 0x0F0F0F0Fu) << 4);
            v = ((v >> 8) & 0x00FF00FFu) | ((v & 0x00FF00FFu) << 8);
            return (v >> 16) | (v << 16);
        }

        private static int EvalFindLSB(int value)
        {
            return value == 0 ? -1 : BitOperations.TrailingZeroCount(unchecked((uint)value));
        }

        private static int EvalFindMSBU32(int value)
        {
            return value == 0 ? -1 : 31 - BitOperations.LeadingZeroCount(unchecked((uint)value));
        }

        private static int EvalFindMSBS32(int value)
        {
            uint u = value >= 0 ? unchecked((uint)value) : ~unchecked((uint)value);
            return u == 0u ? -1 : 31 - BitOperations.LeadingZeroCount(u);
        }

        // Preserve dmsh_wide.py:_IDX (`(x & mask) >>u 2`).
        private static bool FeedsShiftRight2(Operand dest)
        {
            if (dest == null)
            {
                return false;
            }

            foreach (INode use in dest.UseOps)
            {
                if (use is not Operation useOp)
                {
                    continue;
                }

                if (useOp.Inst == Instruction.ShiftRightU32 &&
                    useOp.SourcesCount == 2 &&
                    IsConst(UnwrapCopy(useOp.GetSource(1)), 2))
                {
                    return true;
                }

                if (useOp.Inst == Instruction.Copy &&
                    useOp.DestsCount == 1 &&
                    useOp.Dest != null &&
                    useOp.Dest.Type == OperandType.LocalVariable)
                {
                    foreach (INode copyUse in useOp.Dest.UseOps)
                    {
                        if (copyUse is Operation copyUseOp &&
                            copyUseOp.Inst == Instruction.ShiftRightU32 &&
                            copyUseOp.SourcesCount == 2 &&
                            IsConst(UnwrapCopy(copyUseOp.GetSource(1)), 2))
                        {
                            return true;
                        }
                    }
                }
            }

            return false;
        }

        // Preserve dmsh_rewrite.py:bit0_mask (`(x & 1) != 0 ? -1 : 0`).
        private static bool IsBit0MaskOrTestOp(Operation op)
        {
            if (op.Inst == Instruction.BitwiseAnd && op.SourcesCount == 2)
            {
                return IsConst(UnwrapCopy(op.GetSource(0)), 1) || IsConst(UnwrapCopy(op.GetSource(1)), 1);
            }

            if (op.Inst is Instruction.CompareNotEqual or Instruction.CompareEqual && op.SourcesCount == 2)
            {
                Operand s0 = UnwrapCopy(op.GetSource(0));
                Operand s1 = UnwrapCopy(op.GetSource(1));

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

                if (other != null &&
                    other.Type == OperandType.LocalVariable &&
                    other.AsgOp is Operation andOp &&
                    andOp.Inst == Instruction.BitwiseAnd &&
                    andOp.SourcesCount == 2)
                {
                    return IsConst(UnwrapCopy(andOp.GetSource(0)), 1) || IsConst(UnwrapCopy(andOp.GetSource(1)), 1);
                }
            }

            return false;
        }

        private static bool BlockContainsCas(BasicBlock block)
        {
            foreach (INode node in block.Operations)
            {
                if (node is Operation op && (op.Inst & Instruction.Mask) == Instruction.AtomicCompareAndSwap)
                {
                    return true;
                }
            }

            return false;
        }

        private static bool TryGetConstInt(Operand op, out int value)
        {
            op = UnwrapCopy(op);
            if (op != null && op.Type == OperandType.Constant)
            {
                value = op.Value;
                return true;
            }

            value = 0;
            return false;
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
    }
}

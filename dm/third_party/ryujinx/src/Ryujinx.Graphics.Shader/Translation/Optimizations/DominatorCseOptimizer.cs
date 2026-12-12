using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System;
using System.Collections.Generic;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA lexically-dominated GVN/CSE, swapped-relational & complement integer compare
    // reuse, bit-exact PackDouble2x32 <-> UnpackDouble2x32 round-trip folding, and IEEE-754
    // RNE PackHalf2x16 constant folding.
    //
    // Soundness & downstream invariants:
    // - GVN is strictly scoped to function entry block blocks[0] (only when it has no
    //   predecessors, so it sits at the top of MainBlock and lexically dominates every
    //   AstBlock in SpirvGenerator.FindSsaLocals) plus block-local reuse, preventing any
    //   cross-block lexical dominance break or OpVariable Function alloca regression.
    // - Any block containing AtomicCompareAndSwap is skipped to preserve temp layout for
    //   dmsh_rewrite.py:float_add_msl.
    // - Only single-def non-address-taken SSA locals (never passed to Instruction.Call)
    //   and immutable Constant / ConstantBuffer operands participate in GVN.
    // - BitwiseAnd(..., Const(1)) and bit0 tests are excluded to preserve dmsh_rewrite.py:bit0_mask.
    // - FP32/FP64 Minimum & Maximum are never commuted ((+0.0, -0.0) & NaN tie-break).
    // - Complement comparison reuse is strictly integer-only (NaN breaks !(a < b) == (a >= b)).
    // - PackHalf2x16(UnpackHalf2x16(u, 0), UnpackHalf2x16(u, 1)) is never folded (sNaN quieting).
    static class DominatorCseOptimizer
    {
        private readonly struct OperandKey : IEquatable<OperandKey>, IComparable<OperandKey>
        {
            public readonly OperandType Type;
            public readonly int Data;

            public OperandKey(OperandType type, int data)
            {
                Type = type;
                Data = data;
            }

            public bool Equals(OperandKey other) => Type == other.Type && Data == other.Data;
            public override bool Equals(object obj) => obj is OperandKey other && Equals(other);
            public override int GetHashCode() => HashCode.Combine((int)Type, Data);

            public int CompareTo(OperandKey other)
            {
                int cmp = ((int)Type).CompareTo((int)other.Type);
                return cmp != 0 ? cmp : Data.CompareTo(other.Data);
            }
        }

        private readonly struct ExprKey : IEquatable<ExprKey>
        {
            public readonly Instruction Inst;
            public readonly StorageKind StorageKind;
            public readonly int Index;
            public readonly bool ForcePrecise;
            public readonly FmulRzFlags FmulRzFlags;
            public readonly int SourcesCount;
            public readonly OperandKey Src0;
            public readonly OperandKey Src1;
            public readonly OperandKey Src2;
            public readonly OperandKey Src3;

            public ExprKey(
                Instruction inst,
                StorageKind storageKind,
                int index,
                bool forcePrecise,
                FmulRzFlags fmulRzFlags,
                int sourcesCount,
                OperandKey src0,
                OperandKey src1,
                OperandKey src2,
                OperandKey src3)
            {
                Inst = inst;
                StorageKind = storageKind;
                Index = index;
                ForcePrecise = forcePrecise;
                FmulRzFlags = fmulRzFlags;
                SourcesCount = sourcesCount;
                Src0 = src0;
                Src1 = src1;
                Src2 = src2;
                Src3 = src3;
            }

            public bool Equals(ExprKey other) =>
                Inst == other.Inst &&
                StorageKind == other.StorageKind &&
                Index == other.Index &&
                ForcePrecise == other.ForcePrecise &&
                FmulRzFlags == other.FmulRzFlags &&
                SourcesCount == other.SourcesCount &&
                Src0.Equals(other.Src0) &&
                Src1.Equals(other.Src1) &&
                Src2.Equals(other.Src2) &&
                Src3.Equals(other.Src3);

            public override bool Equals(object obj) => obj is ExprKey other && Equals(other);

            public override int GetHashCode()
            {
                HashCode hc = new();
                hc.Add((int)Inst);
                hc.Add((int)StorageKind);
                hc.Add(Index);
                hc.Add(ForcePrecise);
                hc.Add((byte)FmulRzFlags);
                hc.Add(SourcesCount);
                hc.Add(Src0);
                hc.Add(Src1);
                hc.Add(Src2);
                hc.Add(Src3);
                return hc.ToHashCode();
            }
        }

        public static bool RunPass(BasicBlock[] blocks)
        {
            if (blocks == null || blocks.Length == 0)
            {
                return false;
            }

            Dictionary<Operand, int> defCount = new(ReferenceEqualityComparer.Instance);
            Dictionary<Operand, int> localIds = new(ReferenceEqualityComparer.Instance);
            HashSet<Operand> addressTaken = new(ReferenceEqualityComparer.Instance);
            int nextLocalId = 1;

            int GetOrAddLocalId(Operand local)
            {
                if (!localIds.TryGetValue(local, out int id))
                {
                    id = nextLocalId++;
                    localIds[local] = id;
                }

                return id;
            }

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
                            GetOrAddLocalId(dest);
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

            bool TryMakeOperandKey(Operand operand, out OperandKey key)
            {
                if (operand == null)
                {
                    key = default;
                    return false;
                }

                if (operand.Type is OperandType.Constant or OperandType.ConstantBuffer)
                {
                    key = new OperandKey(operand.Type, operand.Value);
                    return true;
                }

                if (IsSingleDefSsaLocal(operand) && localIds.TryGetValue(operand, out int id))
                {
                    key = new OperandKey(OperandType.LocalVariable, id);
                    return true;
                }

                key = default;
                return false;
            }

            bool modified = false;
            bool entryEligible = blocks[0].Predecessors.Count == 0 && !BlockHasPhiOrCas(blocks[0]);
            Dictionary<ExprKey, Operand> entryTable = new();

            for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
            {
                BasicBlock block = blocks[blkIndex];
                if (BlockContainsCas(block))
                {
                    continue;
                }

                bool isEntryBlock = blkIndex == 0 && entryEligible;
                Dictionary<ExprKey, Operand> blockTable = isEntryBlock ? entryTable : new Dictionary<ExprKey, Operand>();

                for (LinkedListNode<INode> node = block.Operations.First; node != null;)
                {
                    LinkedListNode<INode> next = node.Next;

                    if (node.Value is not Operation op)
                    {
                        node = next;
                        continue;
                    }

                    Instruction baseInst = op.Inst & Instruction.Mask;
                    if (baseInst is Instruction.Return or Instruction.Discard or Instruction.LoopBreak or Instruction.LoopContinue)
                    {
                        break;
                    }

                    if (op.GetType() != typeof(Operation) ||
                        op.StorageKind != StorageKind.None ||
                        op.DestsCount != 1 ||
                        !IsSingleDefSsaLocal(op.Dest))
                    {
                        node = next;
                        continue;
                    }

                    // 1. 64-bit PackDouble2x32 <-> UnpackDouble2x32 bit-exact round-trips.
                    if (TryFoldDoublePackUnpack(op, IsSingleDefSsaLocal))
                    {
                        modified = true;
                        node = next;
                        continue;
                    }

                    // 2. IEEE-754 RNE PackHalf2x16 & Half2 ALU constant folding (non-NaN inputs only).
                    if (TryFoldPackHalf2x16Const(op) || TryFoldHalf2Const(op))
                    {
                        modified = true;
                        node = next;
                        continue;
                    }

                    // 3. Pure SSA GVN/CSE + swapped-relational + complement integer compare reuse.
                    if (!IsPureCseInstruction(op.Inst, op.SourcesCount) ||
                        IsBit0MaskOrTestOp(op))
                    {
                        node = next;
                        continue;
                    }

                    if (!TryBuildExprKey(op, TryMakeOperandKey, out ExprKey key))
                    {
                        node = next;
                        continue;
                    }

                    if (entryTable.TryGetValue(key, out Operand existing) ||
                        (!isEntryBlock && blockTable.TryGetValue(key, out existing)))
                    {
                        op.TurnIntoCopy(existing);
                        modified = true;
                        node = next;
                        continue;
                    }

                    if (TryBuildComplementIntCompareKey(key, out ExprKey compKey) &&
                        (entryTable.TryGetValue(compKey, out Operand prevCmp) ||
                         (!isEntryBlock && blockTable.TryGetValue(compKey, out prevCmp))) &&
                        TryFlipComplementCompareConsumers(op.Dest, prevCmp))
                    {
                        modified = true;
                        node = next;
                        continue;
                    }

                    blockTable[key] = op.Dest;
                    node = next;
                }
            }

            return modified;
        }

        // Bit-exact 64-bit round-trip identities (pure bit reinterpretation, no NaN quieting):
        //   - UnpackDouble2x32(PackDouble2x32(lo, hi), 0) -> lo
        //   - UnpackDouble2x32(PackDouble2x32(lo, hi), 1) -> hi
        //   - PackDouble2x32(UnpackDouble2x32(d, 0), UnpackDouble2x32(d, 1)) -> d
        // Never folds PackHalf2x16(UnpackHalf2x16(u, 0), UnpackHalf2x16(u, 1)) because
        // FP16 -> FP32 -> FP16 quiets signaling NaNs.
        private static bool TryFoldDoublePackUnpack(Operation op, Func<Operand, bool> isSingleDefSsaLocal)
        {
            if (op.Inst == Instruction.UnpackDouble2x32 &&
                op.SourcesCount == 1 &&
                op.Index is 0 or 1)
            {
                Operand src = UnwrapCopy(op.GetSource(0));
                if (isSingleDefSsaLocal(src) &&
                    src.AsgOp is Operation packOp &&
                    !ReferenceEquals(packOp, op) &&
                    packOp.Inst == Instruction.PackDouble2x32 &&
                    packOp.SourcesCount == 2)
                {
                    Operand word = UnwrapCopy(packOp.GetSource(op.Index));
                    if (word != null && (word.Type is OperandType.Constant or OperandType.ConstantBuffer || isSingleDefSsaLocal(word)))
                    {
                        op.TurnIntoCopy(word);
                        return true;
                    }
                }

                return false;
            }

            if (op.Inst == Instruction.PackDouble2x32 && op.SourcesCount == 2)
            {
                Operand lo = UnwrapCopy(op.GetSource(0));
                Operand hi = UnwrapCopy(op.GetSource(1));

                if (isSingleDefSsaLocal(lo) &&
                    isSingleDefSsaLocal(hi) &&
                    lo.AsgOp is Operation uLo &&
                    hi.AsgOp is Operation uHi &&
                    !ReferenceEquals(uLo, op) &&
                    !ReferenceEquals(uHi, op) &&
                    uLo.Inst == Instruction.UnpackDouble2x32 &&
                    uHi.Inst == Instruction.UnpackDouble2x32 &&
                    uLo.SourcesCount == 1 &&
                    uHi.SourcesCount == 1 &&
                    uLo.Index == 0 &&
                    uHi.Index == 1)
                {
                    Operand d0 = UnwrapCopy(uLo.GetSource(0));
                    Operand d1 = UnwrapCopy(uHi.GetSource(0));

                    if (d0 != null && ReferenceEquals(d0, d1) && isSingleDefSsaLocal(d0))
                    {
                        op.TurnIntoCopy(d0);
                        return true;
                    }
                }
            }

            return false;
        }

        // Exact IEEE-754 RNE PackHalf2x16(Const(f0), Const(f1)) constant folding.
        // Skips NaN inputs so hardware NaN payload/quieting is never perturbed.
        private static bool TryFoldPackHalf2x16Const(Operation op)
        {
            if (op.Inst != Instruction.PackHalf2x16 || op.SourcesCount != 2 || op.ForcePrecise)
            {
                return false;
            }

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));
            if (s0 == null || s1 == null || s0.Type != OperandType.Constant || s1.Type != OperandType.Constant)
            {
                return false;
            }

            int b0 = s0.Value;
            int b1 = s1.Value;
            if (!IsNonNanF32Bits(b0) || !IsNonNanF32Bits(b1))
            {
                return false;
            }

            ushort h0 = BitConverter.HalfToUInt16Bits((Half)BitConverter.Int32BitsToSingle(b0));
            ushort h1 = BitConverter.HalfToUInt16Bits((Half)BitConverter.Int32BitsToSingle(b1));
            int packed = unchecked((int)((uint)h0 | ((uint)h1 << 16)));
            op.TurnIntoCopy(Const(packed));
            return true;
        }

        private static bool IsNonNanF16Bits(ushort bits)
        {
            return (bits & 0x7fff) <= 0x7c00;
        }

        private static bool TryEvalHalfLane(Instruction inst, ushort aBits, ushort bBits, ushort cBits, out ushort resBits)
        {
            resBits = 0;

            if (!IsNonNanF16Bits(aBits) || !IsNonNanF16Bits(bBits) || (inst == Instruction.Half2Fma && !IsNonNanF16Bits(cBits)))
            {
                return false;
            }

            Half ha = BitConverter.UInt16BitsToHalf(aBits);
            Half hb = BitConverter.UInt16BitsToHalf(bBits);

            if (inst == Instruction.Half2Add)
            {
                float r = (float)ha + (float)hb;
                if (float.IsNaN(r))
                {
                    return false;
                }

                resBits = BitConverter.HalfToUInt16Bits((Half)r);
                return true;
            }

            if (inst == Instruction.Half2Multiply)
            {
                float r = (float)ha * (float)hb;
                if (float.IsNaN(r))
                {
                    return false;
                }

                resBits = BitConverter.HalfToUInt16Bits((Half)r);
                return true;
            }

            double da = (double)ha;
            double db = (double)hb;
            double dc = (double)BitConverter.UInt16BitsToHalf(cBits);
            double d = Math.FusedMultiplyAdd(da, db, dc);

            if (double.IsNaN(d))
            {
                return false;
            }

            // Skip potential double-rounding midpoints when all three operands are non-zero.
            if (da != 0.0 && db != 0.0 && dc != 0.0)
            {
                ulong dBits = BitConverter.DoubleToUInt64Bits(d);
                if (Math.Abs(d) < 6.103515625e-5 || (dBits & 0x000003ffffffffffUL) == 0x0000020000000000UL)
                {
                    return false;
                }
            }

            resBits = BitConverter.HalfToUInt16Bits((Half)d);
            return true;
        }

        // Exact IEEE-754 RNE constant folding for Half2Add / Half2Multiply / Half2Fma (e.g. HADD2 -RZ, imm or HFMA2 -RZ, RZ, imm).
        private static bool TryFoldHalf2Const(Operation op)
        {
            if (op.ForcePrecise)
            {
                return false;
            }

            Instruction inst = op.Inst;
            if (inst is not (Instruction.Half2Add or Instruction.Half2Multiply or Instruction.Half2Fma))
            {
                return false;
            }

            int expectedSrcs = inst == Instruction.Half2Fma ? 3 : 2;
            if (op.SourcesCount != expectedSrcs)
            {
                return false;
            }

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));
            Operand s2 = expectedSrcs == 3 ? UnwrapCopy(op.GetSource(2)) : null;

            if (s0 is not { Type: OperandType.Constant } ||
                s1 is not { Type: OperandType.Constant } ||
                (expectedSrcs == 3 && s2 is not { Type: OperandType.Constant }))
            {
                return false;
            }

            uint u0 = (uint)s0.Value;
            uint u1 = (uint)s1.Value;
            uint u2 = expectedSrcs == 3 ? (uint)s2.Value : 0u;

            if (!TryEvalHalfLane(inst, (ushort)u0, (ushort)u1, (ushort)u2, out ushort rLo) ||
                !TryEvalHalfLane(inst, (ushort)(u0 >> 16), (ushort)(u1 >> 16), (ushort)(u2 >> 16), out ushort rHi))
            {
                return false;
            }

            op.TurnIntoCopy(Const(unchecked((int)((uint)rLo | ((uint)rHi << 16)))));
            return true;
        }

        private static bool TryBuildExprKey(
            Operation op,
            TryMakeOperandKeyDelegate tryMakeOperandKey,
            out ExprKey key)
        {
            OperandKey k0 = default;
            OperandKey k1 = default;
            OperandKey k2 = default;
            OperandKey k3 = default;

            int count = op.SourcesCount;
            if (count < 1 || count > 4)
            {
                key = default;
                return false;
            }

            if (!tryMakeOperandKey(UnwrapCopy(op.GetSource(0)), out k0))
            {
                key = default;
                return false;
            }

            if (count >= 2 && !tryMakeOperandKey(UnwrapCopy(op.GetSource(1)), out k1))
            {
                key = default;
                return false;
            }

            if (count >= 3 && !tryMakeOperandKey(UnwrapCopy(op.GetSource(2)), out k2))
            {
                key = default;
                return false;
            }

            if (count >= 4 && !tryMakeOperandKey(UnwrapCopy(op.GetSource(3)), out k3))
            {
                key = default;
                return false;
            }

            Instruction canonInst = op.Inst;

            if (count == 2)
            {
                if (IsCommutativeBinary(canonInst))
                {
                    if (k1.CompareTo(k0) < 0)
                    {
                        (k0, k1) = (k1, k0);
                    }
                }
                else
                {
                    // Swapped-relational comparison canonicalization (exact for S32, U32, FP32, FP64 incl. NaN & +/-0.0):
                    //   CompareGreater(a, b)           <-> CompareLess(b, a)
                    //   CompareGreaterOrEqual(a, b)    <-> CompareLessOrEqual(b, a)
                    //   CompareGreaterU32(a, b)        <-> CompareLessU32(b, a)
                    //   CompareGreaterOrEqualU32(a, b) <-> CompareLessOrEqualU32(b, a)
                    Instruction flags = canonInst & ~Instruction.Mask;
                    Instruction baseInst = canonInst & Instruction.Mask;

                    switch (baseInst)
                    {
                        case Instruction.CompareGreater:
                            canonInst = flags | Instruction.CompareLess;
                            (k0, k1) = (k1, k0);
                            break;

                        case Instruction.CompareGreaterOrEqual:
                            canonInst = flags | Instruction.CompareLessOrEqual;
                            (k0, k1) = (k1, k0);
                            break;

                        case Instruction.CompareGreaterU32:
                            canonInst = flags | Instruction.CompareLessU32;
                            (k0, k1) = (k1, k0);
                            break;

                        case Instruction.CompareGreaterOrEqualU32:
                            canonInst = flags | Instruction.CompareLessOrEqualU32;
                            (k0, k1) = (k1, k0);
                            break;
                    }
                }
            }
            else if (count == 3 && IsCommutativeFma(canonInst))
            {
                // IEEE-754 FMA: fma(a, b, c) == fma(b, a, c)
                if (k1.CompareTo(k0) < 0)
                {
                    (k0, k1) = (k1, k0);
                }
            }

            key = new ExprKey(
                canonInst,
                op.StorageKind,
                op.Index,
                op.ForcePrecise,
                op.FmulRzFlags,
                count,
                k0,
                k1,
                k2,
                k3);
            return true;
        }

        private delegate bool TryMakeOperandKeyDelegate(Operand operand, out OperandKey key);

        // Strictly integer-only complement comparison keys (NEVER FP32/FP64 due to NaN):
        //   CompareEqual(a, b)         <-> CompareNotEqual(a, b)
        //   CompareLess(a, b)          <-> CompareLessOrEqual(b, a)  (i.e. a >= b)
        //   CompareLessOrEqual(a, b)   <-> CompareLess(b, a)         (i.e. a > b)
        //   CompareLessU32(a, b)       <-> CompareLessOrEqualU32(b, a)
        //   CompareLessOrEqualU32(a,b) <-> CompareLessU32(b, a)
        private static bool TryBuildComplementIntCompareKey(ExprKey key, out ExprKey compKey)
        {
            if (key.SourcesCount != 2 ||
                key.ForcePrecise ||
                (key.Inst & (Instruction.FP32 | Instruction.FP64)) != 0)
            {
                compKey = default;
                return false;
            }

            Instruction compInst;
            OperandKey s0 = key.Src0;
            OperandKey s1 = key.Src1;

            switch (key.Inst)
            {
                case Instruction.CompareEqual:
                    compInst = Instruction.CompareNotEqual;
                    break;

                case Instruction.CompareNotEqual:
                    compInst = Instruction.CompareEqual;
                    break;

                case Instruction.CompareLess:
                    compInst = Instruction.CompareLessOrEqual;
                    (s0, s1) = (s1, s0);
                    break;

                case Instruction.CompareLessOrEqual:
                    compInst = Instruction.CompareLess;
                    (s0, s1) = (s1, s0);
                    break;

                case Instruction.CompareLessU32:
                    compInst = Instruction.CompareLessOrEqualU32;
                    (s0, s1) = (s1, s0);
                    break;

                case Instruction.CompareLessOrEqualU32:
                    compInst = Instruction.CompareLessU32;
                    (s0, s1) = (s1, s0);
                    break;

                default:
                    compKey = default;
                    return false;
            }

            compKey = new ExprKey(
                compInst,
                key.StorageKind,
                key.Index,
                key.ForcePrecise,
                key.FmulRzFlags,
                2,
                s0,
                s1,
                default,
                default);
            return true;
        }

        // Flip all consumers of a complement integer comparison with zero extra instructions:
        //   - ConditionalSelect(dest, t, f) -> ConditionalSelect(prevCmp, f, t) (only when dest is src0 only)
        //   - LogicalNot(dest) / BitwiseNot(dest) -> Copy(prevCmp)
        //   - BranchIfTrue(dest) -> BranchIfFalse(prevCmp)
        //   - BranchIfFalse(dest) -> BranchIfTrue(prevCmp)
        private static bool TryFlipComplementCompareConsumers(Operand dest, Operand prevCmp)
        {
            if (dest == null || dest.UseOps.Count == 0)
            {
                return false;
            }

            foreach (INode use in dest.UseOps)
            {
                if (use is not Operation useOp || !IsZeroCostFlippableConsumer(useOp, dest))
                {
                    return false;
                }
            }

            INode[] uses = new INode[dest.UseOps.Count];
            dest.UseOps.CopyTo(uses);

            foreach (INode use in uses)
            {
                Operation useOp = (Operation)use;
                switch (useOp.Inst)
                {
                    case Instruction.ConditionalSelect:
                    case Instruction.FP32 | Instruction.ConditionalSelect:
                    case Instruction.FP64 | Instruction.ConditionalSelect:
                    {
                        Operand oldSrc1 = useOp.GetSource(1);
                        Operand oldSrc2 = useOp.GetSource(2);
                        ReplaceSource(useOp, 0, prevCmp);
                        ReplaceSource(useOp, 1, oldSrc2);
                        ReplaceSource(useOp, 2, oldSrc1);
                        break;
                    }

                    case Instruction.LogicalNot:
                    case Instruction.BitwiseNot:
                        useOp.TurnIntoCopy(prevCmp);
                        break;

                    case Instruction.BranchIfTrue:
                        useOp.TurnInto(Instruction.BranchIfFalse, prevCmp);
                        break;

                    case Instruction.BranchIfFalse:
                        useOp.TurnInto(Instruction.BranchIfTrue, prevCmp);
                        break;
                }
            }

            return true;
        }

        private static bool IsZeroCostFlippableConsumer(Operation useOp, Operand val)
        {
            switch (useOp.Inst)
            {
                case Instruction.ConditionalSelect:
                case Instruction.FP32 | Instruction.ConditionalSelect:
                case Instruction.FP64 | Instruction.ConditionalSelect:
                    return useOp.SourcesCount == 3 &&
                           ReferenceEquals(useOp.GetSource(0), val) &&
                           !ReferenceEquals(useOp.GetSource(1), val) &&
                           !ReferenceEquals(useOp.GetSource(2), val);

                case Instruction.LogicalNot:
                case Instruction.BitwiseNot:
                case Instruction.BranchIfTrue:
                case Instruction.BranchIfFalse:
                    return useOp.SourcesCount == 1 &&
                           ReferenceEquals(useOp.GetSource(0), val);

                default:
                    return false;
            }
        }

        private static bool IsPureCseInstruction(Instruction inst, int sourcesCount)
        {
            Instruction flags = inst & ~Instruction.Mask;
            Instruction baseInst = inst & Instruction.Mask;

            if (flags == 0)
            {
                return baseInst switch
                {
                    Instruction.Absolute or
                    Instruction.BitCount or
                    Instruction.BitfieldReverse or
                    Instruction.BitwiseNot or
                    Instruction.ConvertFP32ToFP64 or
                    Instruction.ConvertFP32ToS32 or
                    Instruction.ConvertFP32ToU32 or
                    Instruction.ConvertFP64ToFP32 or
                    Instruction.ConvertFP64ToS32 or
                    Instruction.ConvertFP64ToU32 or
                    Instruction.ConvertS32ToFP32 or
                    Instruction.ConvertS32ToFP64 or
                    Instruction.ConvertU32ToFP32 or
                    Instruction.ConvertU32ToFP64 or
                    Instruction.FindLSB or
                    Instruction.FindMSBS32 or
                    Instruction.FindMSBU32 or
                    Instruction.IsNan or
                    Instruction.LogicalNot or
                    Instruction.Negate or
                    Instruction.UnpackDouble2x32 or
                    Instruction.UnpackHalf2x16 => sourcesCount == 1,

                    Instruction.Add or
                    Instruction.BitwiseAnd or
                    Instruction.BitwiseExclusiveOr or
                    Instruction.BitwiseOr or
                    Instruction.CompareEqual or
                    Instruction.CompareGreater or
                    Instruction.CompareGreaterOrEqual or
                    Instruction.CompareGreaterOrEqualU32 or
                    Instruction.CompareGreaterU32 or
                    Instruction.CompareLess or
                    Instruction.CompareLessOrEqual or
                    Instruction.CompareLessOrEqualU32 or
                    Instruction.CompareLessU32 or
                    Instruction.CompareNotEqual or
                    Instruction.Divide or
                    Instruction.Half2Add or
                    Instruction.Half2Multiply or
                    Instruction.LogicalAnd or
                    Instruction.LogicalExclusiveOr or
                    Instruction.LogicalOr or
                    Instruction.Maximum or
                    Instruction.MaximumU32 or
                    Instruction.Minimum or
                    Instruction.MinimumU32 or
                    Instruction.Multiply or
                    Instruction.MultiplyHighS32 or
                    Instruction.MultiplyHighU32 or
                    Instruction.PackDouble2x32 or
                    Instruction.PackHalf2x16 or
                    Instruction.ShiftLeft or
                    Instruction.ShiftRightS32 or
                    Instruction.ShiftRightU32 or
                    Instruction.Subtract => sourcesCount == 2,

                    Instruction.BitfieldExtractS32 or
                    Instruction.BitfieldExtractU32 or
                    Instruction.Clamp or
                    Instruction.ClampU32 or
                    Instruction.ConditionalSelect or
                    Instruction.HalfFusedMultiplyAdd or
                    Instruction.Half2Fma => sourcesCount == 3,

                    Instruction.BitfieldInsert => sourcesCount == 4,

                    _ => false,
                };
            }

            if (flags is Instruction.FP32 or Instruction.FP64)
            {
                return baseInst switch
                {
                    Instruction.Absolute or
                    Instruction.Ceiling or
                    Instruction.Cosine or
                    Instruction.ExponentB2 or
                    Instruction.Floor or
                    Instruction.HyperbolicTangent or
                    Instruction.IsNan or
                    Instruction.LogarithmB2 or
                    Instruction.Negate or
                    Instruction.ReciprocalSquareRoot or
                    Instruction.Round or
                    Instruction.Sine or
                    Instruction.SquareRoot or
                    Instruction.Truncate => sourcesCount == 1,

                    Instruction.Add or
                    Instruction.CompareEqual or
                    Instruction.CompareGreater or
                    Instruction.CompareGreaterOrEqual or
                    Instruction.CompareLess or
                    Instruction.CompareLessOrEqual or
                    Instruction.CompareNotEqual or
                    Instruction.Divide or
                    Instruction.Maximum or
                    Instruction.Minimum or
                    Instruction.Modulo or
                    Instruction.Multiply or
                    Instruction.Subtract => sourcesCount == 2,

                    Instruction.Clamp or
                    Instruction.ConditionalSelect or
                    Instruction.FusedMultiplyAdd => sourcesCount == 3,

                    _ => false,
                };
            }

            return false;
        }

        // Commutative binary operations.
        // CRITICAL: FP32/FP64 Minimum & Maximum are intentionally excluded ((+0.0, -0.0) & NaN tie-break).
        private static bool IsCommutativeBinary(Instruction inst)
        {
            return inst is
                Instruction.Add or
                Instruction.Multiply or
                Instruction.MultiplyHighS32 or
                Instruction.MultiplyHighU32 or
                Instruction.BitwiseAnd or
                Instruction.BitwiseOr or
                Instruction.BitwiseExclusiveOr or
                Instruction.LogicalAnd or
                Instruction.LogicalOr or
                Instruction.LogicalExclusiveOr or
                Instruction.Minimum or
                Instruction.MinimumU32 or
                Instruction.Maximum or
                Instruction.MaximumU32 or
                Instruction.CompareEqual or
                Instruction.CompareNotEqual or
                (Instruction.FP32 | Instruction.Add) or
                (Instruction.FP64 | Instruction.Add) or
                (Instruction.FP32 | Instruction.Multiply) or
                (Instruction.FP64 | Instruction.Multiply) or
                (Instruction.FP32 | Instruction.CompareEqual) or
                (Instruction.FP64 | Instruction.CompareEqual) or
                (Instruction.FP32 | Instruction.CompareNotEqual) or
                (Instruction.FP64 | Instruction.CompareNotEqual);
        }

        private static bool IsCommutativeFma(Instruction inst)
        {
            return inst is
                (Instruction.FP32 | Instruction.FusedMultiplyAdd) or
                (Instruction.FP64 | Instruction.FusedMultiplyAdd) or
                Instruction.HalfFusedMultiplyAdd;
        }

        // Preserve dmsh_rewrite.py:bit0_mask (`(x & 1) != 0 ? -1 : 0`) to avoid Apple M3+ LLVM encode crashes.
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

        private static bool BlockHasPhiOrCas(BasicBlock block)
        {
            foreach (INode node in block.Operations)
            {
                if (node is PhiNode)
                {
                    return true;
                }

                if (node is Operation op && (op.Inst & Instruction.Mask) == Instruction.AtomicCompareAndSwap)
                {
                    return true;
                }
            }

            return false;
        }

        private static bool IsNonNanF32Bits(int bits)
        {
            return (bits & 0x7fffffff) <= 0x7f800000;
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

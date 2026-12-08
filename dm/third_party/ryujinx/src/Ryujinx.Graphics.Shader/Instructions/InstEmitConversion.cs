using Ryujinx.Graphics.Shader.Decoders;
using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using Ryujinx.Graphics.Shader.Translation;
using System;
using static Ryujinx.Graphics.Shader.Instructions.InstEmitAluHelper;
using static Ryujinx.Graphics.Shader.Instructions.InstEmitHelper;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Instructions
{
    static partial class InstEmit
    {
        public static void F2fR(EmitterContext context)
        {
            InstF2fR op = context.GetOp<InstF2fR>();

            Operand src = UnpackReg(context, op.SrcFmt, op.Sh, op.SrcB);

            EmitF2F(context, op.SrcFmt, op.DstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB, op.Sat);
        }

        public static void F2fI(EmitterContext context)
        {
            InstF2fI op = context.GetOp<InstF2fI>();

            Operand src = UnpackImm(context, op.SrcFmt, op.Sh, Imm20ToFloat(op.Imm20));

            EmitF2F(context, op.SrcFmt, op.DstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB, op.Sat);
        }

        public static void F2fC(EmitterContext context)
        {
            InstF2fC op = context.GetOp<InstF2fC>();

            Operand src = UnpackCbuf(context, op.SrcFmt, op.Sh, op.CbufSlot, op.CbufOffset);

            EmitF2F(context, op.SrcFmt, op.DstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB, op.Sat);
        }

        public static void F2iR(EmitterContext context)
        {
            InstF2iR op = context.GetOp<InstF2iR>();

            Operand src = UnpackReg(context, op.SrcFmt, op.Sh, op.SrcB);

            EmitF2I(context, op.SrcFmt, op.IDstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB);
        }

        public static void F2iI(EmitterContext context)
        {
            InstF2iI op = context.GetOp<InstF2iI>();

            Operand src = UnpackImm(context, op.SrcFmt, op.Sh, Imm20ToFloat(op.Imm20));

            EmitF2I(context, op.SrcFmt, op.IDstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB);
        }

        public static void F2iC(EmitterContext context)
        {
            InstF2iC op = context.GetOp<InstF2iC>();

            Operand src = UnpackCbuf(context, op.SrcFmt, op.Sh, op.CbufSlot, op.CbufOffset);

            EmitF2I(context, op.SrcFmt, op.IDstFmt, op.RoundMode, src, op.Dest, op.AbsB, op.NegB);
        }

        public static void I2fR(EmitterContext context)
        {
            InstI2fR op = context.GetOp<InstI2fR>();

            Operand src = GetSrcReg(context, op.SrcB);

            EmitI2F(context, op.ISrcFmt, op.DstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.RoundMode);
        }

        public static void I2fI(EmitterContext context)
        {
            InstI2fI op = context.GetOp<InstI2fI>();

            Operand src = GetSrcImm(context, Imm20ToSInt(op.Imm20));

            EmitI2F(context, op.ISrcFmt, op.DstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.RoundMode);
        }

        public static void I2fC(EmitterContext context)
        {
            InstI2fC op = context.GetOp<InstI2fC>();

            Operand src = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitI2F(context, op.ISrcFmt, op.DstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.RoundMode);
        }

        public static void I2iR(EmitterContext context)
        {
            InstI2iR op = context.GetOp<InstI2iR>();

            Operand src = GetSrcReg(context, op.SrcB);

            EmitI2I(context, op.ISrcFmt, op.IDstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.Sat, op.WriteCC);
        }

        public static void I2iI(EmitterContext context)
        {
            InstI2iI op = context.GetOp<InstI2iI>();

            Operand src = GetSrcImm(context, Imm20ToSInt(op.Imm20));

            EmitI2I(context, op.ISrcFmt, op.IDstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.Sat, op.WriteCC);
        }

        public static void I2iC(EmitterContext context)
        {
            InstI2iC op = context.GetOp<InstI2iC>();

            Operand src = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitI2I(context, op.ISrcFmt, op.IDstFmt, src, op.ByteSel, op.Dest, op.AbsB, op.NegB, op.Sat, op.WriteCC);
        }

        private static void EmitF2F(
            EmitterContext context,
            DstFmt srcType,
            DstFmt dstType,
            IntegerRound roundingMode,
            Operand src,
            int rd,
            bool absolute,
            bool negate,
            bool saturate)
        {
            Operand srcB = context.FPAbsNeg(src, absolute, negate, srcType.ToInstFPType());

            if (srcType == dstType)
            {
                srcB = roundingMode switch
                {
                    IntegerRound.Round => context.FPRound(srcB, srcType.ToInstFPType()),
                    IntegerRound.Floor => context.FPFloor(srcB, srcType.ToInstFPType()),
                    IntegerRound.Ceil => context.FPCeiling(srcB, srcType.ToInstFPType()),
                    IntegerRound.Trunc => context.FPTruncate(srcB, srcType.ToInstFPType()),
                    _ => srcB,
                };
            }

            // We don't need to handle conversions between FP16 <-> FP32
            // since we do FP16 operations as FP32 directly.
            // FP16 <-> FP64 conversions are invalid.
            if (srcType == DstFmt.F32 && dstType == DstFmt.F64)
            {
                srcB = context.FP32ConvertToFP64(srcB);
            }
            else if (srcType == DstFmt.F64 && dstType == DstFmt.F32)
            {
                srcB = context.FP64ConvertToFP32(srcB);
            }

            srcB = context.FPSaturate(srcB, saturate, dstType.ToInstFPType());

            // nxnative: F2F.F16.F32.RZ (rounding field 3 with bit 42 clear) packs toward zero; the pack rounds to nearest, so a result that rounded away from zero
            // steps back one half ulp, as Ampere's F2FP.RZ does (AF2fpHalf). Final Fantasy Resonance, Monster Hunter Rise, Smash and Xenoblade 3 have it (5,659 in game code).
            // F2F's RM and RP to a half are not met in game code and still round to nearest
            if (srcType == DstFmt.F32 && dstType == DstFmt.F16 && (int)roundingMode == (int)RoundMode.Rz)
            {
                context.Copy(GetDest(rd), AF2fpHalf(context, srcB, context.PackHalf2x16(srcB, ConstF(0)), towardZero: true, relu: false));

                return;
            }

            WriteFP(context, dstType, srcB, rd);

            // TODO: CC.
        }

        private static void EmitF2I(
            EmitterContext context,
            DstFmt srcType,
            IDstFmt dstType,
            RoundMode2 roundingMode,
            Operand src,
            int rd,
            bool absolute,
            bool negate)
        {
            if (dstType == IDstFmt.U64)
            {
                context.TranslatorContext.GpuAccessor.Log("Unimplemented 64-bits F2I.");
            }

            Instruction fpType = srcType.ToInstFPType();

            bool isSignedInt = dstType is IDstFmt.S8 or IDstFmt.S16 or IDstFmt.S32 or IDstFmt.S64;
            bool isSmallInt = dstType is IDstFmt.U8 or IDstFmt.S8 or IDstFmt.U16 or IDstFmt.S16;

            Operand srcB = context.FPAbsNeg(src, absolute, negate, fpType);

            srcB = roundingMode switch
            {
                RoundMode2.Round => context.FPRound(srcB, fpType),
                RoundMode2.Floor => context.FPFloor(srcB, fpType),
                RoundMode2.Ceil => context.FPCeiling(srcB, fpType),
                RoundMode2.Trunc => context.FPTruncate(srcB, fpType),
                _ => srcB,
            };

            Operand u32Sat = null;
            Operand s32MaxSat = null;
            Operand sNotNan = null;

            if (!isSignedInt)
            {
                // nxnative: clamp unsigned float->int in float space before ConvertFToU to avoid MSL -ffast-math UB on out-of-range/NaN
                // (precise::max(NaN, 0) yields 0 -> 0u; for U32 values > 4294967040.0f, i.e. >= 2^32, saturate to UINT32_MAX).
                Operand c0 = srcType == DstFmt.F64 ? context.PackDouble2x32(0.0) : ConstF(0);
                if (isSmallInt)
                {
                    double maxVal = GetIntMax(dstType);
                    Operand cMax = srcType == DstFmt.F64 ? context.PackDouble2x32(maxVal) : ConstF((float)maxVal);
                    srcB = context.FPMinimum(context.FPMaximum(srcB, c0, fpType), cMax, fpType);
                }
                else
                {
                    Operand cLim = srcType == DstFmt.F64 ? context.PackDouble2x32(4294967295.0) : ConstF(4294967040.0f);
                    if (srcType != DstFmt.F64)
                    {
                        u32Sat = context.FPCompareLess(ConstF(4294967040.0f), srcB, fpType);
                    }
                    srcB = context.FPMinimum(context.FPMaximum(srcB, c0, fpType), cLim, fpType);
                }
            }
            else if (isSmallInt)
            {
                // nxnative: float-clamp signed small-int (S8/S16) before ConvertFToS so overflowing floats never hit UB; NaN maps to 0
                double minVal = GetIntMin(dstType);
                double maxVal = GetIntMax(dstType);
                if (srcType != DstFmt.F64)
                {
                    Operand absBits = context.BitwiseAnd(srcB, Const(0x7fffffff));
                    sNotNan = context.ICompareLessOrEqualUnsigned(absBits, Const(0x7f800000));
                }
                Operand cMin = srcType == DstFmt.F64 ? context.PackDouble2x32(minVal) : ConstF((float)minVal);
                Operand cMax = srcType == DstFmt.F64 ? context.PackDouble2x32(maxVal) : ConstF((float)maxVal);
                srcB = context.FPMinimum(context.FPMaximum(srcB, cMin, fpType), cMax, fpType);
            }
            else
            {
                // nxnative: float-clamp signed 32-bit F2I before ConvertFToS to avoid MSL -ffast-math UB on OOB/NaN (PC2 BUG-08):
                // NaN -> 0, > 2147483520.0f -> INT_MAX, < -2147483648.0f -> INT_MIN
                if (srcType != DstFmt.F64)
                {
                    Operand absBits = context.BitwiseAnd(srcB, Const(0x7fffffff));
                    sNotNan = context.ICompareLessOrEqualUnsigned(absBits, Const(0x7f800000));
                    s32MaxSat = context.FPCompareLess(ConstF(2147483520.0f), srcB, fpType);
                    srcB = context.FPMinimum(context.FPMaximum(srcB, ConstF(-2147483648.0f), fpType), ConstF(2147483520.0f), fpType);
                }
                else
                {
                    Operand cMin = context.PackDouble2x32(-2147483648.0);
                    Operand cMax = context.PackDouble2x32(2147483647.0);
                    srcB = context.FPMinimum(context.FPMaximum(srcB, cMin, fpType), cMax, fpType);
                }
            }

            if (srcType == DstFmt.F64)
            {
                srcB = isSignedInt
                    ? context.FP64ConvertToS32(srcB)
                    : context.FP64ConvertToU32(srcB);
            }
            else
            {
                srcB = isSignedInt
                    ? context.FP32ConvertToS32(srcB)
                    : context.FP32ConvertToU32(srcB);
            }

            if (u32Sat != null)
            {
                srcB = context.ConditionalSelect(u32Sat, Const(-1), srcB);
            }
            else
            {
                if (s32MaxSat != null)
                {
                    srcB = context.ConditionalSelect(s32MaxSat, Const(int.MaxValue), srcB);
                }

                if (sNotNan != null)
                {
                    srcB = context.ConditionalSelect(sNotNan, srcB, Const(0));
                }
                else if (isSmallInt && srcType == DstFmt.F64 && isSignedInt)
                {
                    int min = (int)GetIntMin(dstType);
                    int max = (int)GetIntMax(dstType);
                    srcB = context.IClampS32(srcB, Const(min), Const(max));
                }
            }

            Operand dest = GetDest(rd);

            context.Copy(dest, srcB);

            // TODO: CC.
        }

        private static void EmitI2F(
            EmitterContext context,
            ISrcFmt srcType,
            DstFmt dstType,
            Operand src,
            ByteSel byteSelection,
            int rd,
            bool absolute,
            bool negate,
            RoundMode roundMode = RoundMode.Rn)
        {
            bool isSignedInt =
                srcType is ISrcFmt.S8 or
                ISrcFmt.S16 or
                ISrcFmt.S32 or
                ISrcFmt.S64;
            bool isSmallInt =
                srcType is ISrcFmt.U16 or
                ISrcFmt.S16 or
                ISrcFmt.U8 or
                ISrcFmt.S8;

            // TODO: Handle S/U64.

            // nxnative: extract narrow S8/U8/S16/U16 BEFORE abs/neg (PC2 BUG-07), and apply FPAbsNeg in float space
            // so -0 -> -0.0f and |INT_MIN| -> +2^31 match NVIDIA hardware.
            Operand srcB = src;

            if (isSmallInt)
            {
                int size = srcType is ISrcFmt.U16 or ISrcFmt.S16 ? 16 : 8;

                srcB = isSignedInt
                    ? context.BitfieldExtractS32(srcB, Const((int)byteSelection * 8), Const(size))
                    : context.BitfieldExtractU32(srcB, Const((int)byteSelection * 8), Const(size));
            }

            // nxnative: directed rounding (.RM / .RP / .RZ) for 32-bit int -> F32 (PC2 BUG-12a).
            // Round to nearest first, compare back to the exact integer to detect |f| > |v| (magGt) or |f| < |v| (magLt),
            // apply FPAbsNeg, then step +/- 1 ULP on IEEE-754 float bits according to the final sign and directed rounding mode.
            if (roundMode != RoundMode.Rn && !isSmallInt && dstType == DstFmt.F32)
            {
                Operand f = isSignedInt ? context.IConvertS32ToFP32(srcB) : context.IConvertU32ToFP32(srcB);
                Operand limit = ConstF(isSignedInt ? 2147483648f : 4294967296f);
                Operand big = context.BitwiseNot(context.FPCompareLess(f, limit));
                Operand safeF = context.ConditionalSelect(big, ConstF(0f), f);
                Operand back = isSignedInt ? context.FP32ConvertToS32(safeF) : context.FP32ConvertToU32(safeF);
                Operand gt = context.BitwiseOr(big, isSignedInt ? context.ICompareGreater(back, srcB) : context.ICompareGreaterUnsigned(back, srcB));
                Operand lt = context.BitwiseAnd(context.BitwiseNot(big), isSignedInt ? context.ICompareLess(back, srcB) : context.ICompareLessUnsigned(back, srcB));

                Operand origNeg = isSignedInt ? context.ICompareLess(srcB, Const(0)) : null;
                Operand magGt = origNeg != null ? context.ConditionalSelect(origNeg, lt, gt) : gt;
                Operand magLt = origNeg != null ? context.ConditionalSelect(origNeg, gt, lt) : lt;

                Operand fSigned = context.FPAbsNeg(f, absolute, negate, Instruction.FP32);
                Operand resNeg = absolute
                    ? (negate ? Const(1) : null)
                    : (negate ? (origNeg != null ? context.BitwiseNot(origNeg) : Const(1)) : origNeg);

                Operand away = null, toward = null;
                if (roundMode == RoundMode.Rp)
                {
                    away = resNeg == null ? magLt : context.BitwiseAnd(context.BitwiseNot(resNeg), magLt);
                    toward = resNeg == null ? null : context.BitwiseAnd(resNeg, magGt);
                }
                else if (roundMode == RoundMode.Rm)
                {
                    away = resNeg == null ? null : context.BitwiseAnd(resNeg, magLt);
                    toward = resNeg == null ? magGt : context.BitwiseAnd(context.BitwiseNot(resNeg), magGt);
                }
                else // RoundMode.Rz
                {
                    toward = magGt;
                }

                if (away != null)
                {
                    fSigned = context.ConditionalSelect(away, context.IAdd(fSigned, Const(1)), fSigned);
                }

                if (toward != null)
                {
                    fSigned = context.ConditionalSelect(toward, context.IAdd(fSigned, Const(-1)), fSigned);
                }

                WriteFP(context, dstType, fSigned, rd);
                return;
            }

            if (dstType == DstFmt.F64)
            {
                srcB = isSignedInt
                    ? context.IConvertS32ToFP64(srcB)
                    : context.IConvertU32ToFP64(srcB);
                srcB = context.FPAbsNeg(srcB, absolute, negate, Instruction.FP64);
            }
            else
            {
                srcB = isSignedInt
                    ? context.IConvertS32ToFP32(srcB)
                    : context.IConvertU32ToFP32(srcB);
                srcB = context.FPAbsNeg(srcB, absolute, negate, Instruction.FP32);
            }

            WriteFP(context, dstType, srcB, rd);

            // TODO: CC.
        }

        private static void EmitI2I(
            EmitterContext context,
            ISrcDstFmt srcType,
            ISrcDstFmt dstType,
            Operand src,
            ByteSel byteSelection,
            int rd,
            bool absolute,
            bool negate,
            bool saturate,
            bool writeCC)
        {
            if ((srcType & ~ISrcDstFmt.S8) > ISrcDstFmt.U32 || (dstType & ~ISrcDstFmt.S8) > ISrcDstFmt.U32)
            {
                context.TranslatorContext.GpuAccessor.Log("Invalid I2I encoding.");
                return;
            }

            bool srcIsSignedInt =
                srcType is ISrcDstFmt.S8 or
                ISrcDstFmt.S16 or
                ISrcDstFmt.S32;
            bool dstIsSignedInt =
                dstType is ISrcDstFmt.S8 or
                ISrcDstFmt.S16 or
                ISrcDstFmt.S32;
            bool srcIsSmallInt =
                srcType is ISrcDstFmt.U16 or
                ISrcDstFmt.S16 or
                ISrcDstFmt.U8 or
                ISrcDstFmt.S8;

            if (srcIsSmallInt)
            {
                int size = srcType is ISrcDstFmt.U16 or ISrcDstFmt.S16 ? 16 : 8;

                src = srcIsSignedInt
                    ? context.BitfieldExtractS32(src, Const((int)byteSelection * 8), Const(size))
                    : context.BitfieldExtractU32(src, Const((int)byteSelection * 8), Const(size));
            }

            // nxnative: handle cross-sign I2I.*.SAT and |INT_MIN| saturation (PC2 BUG-04)
            Operand isIntMin = saturate && srcIsSignedInt && (absolute || negate)
                ? context.ICompareEqual(src, Const(int.MinValue))
                : null;
            src = context.IAbsNeg(src, absolute, negate);

            if (saturate)
            {
                int min = (int)GetIntMin(dstType);
                int max = (int)GetIntMax(dstType);

                if (srcIsSignedInt && !dstIsSignedInt)
                {
                    Operand neg = context.ICompareLess(src, Const(0));
                    src = context.ConditionalSelect(neg, Const(0), context.IMinimumU32(src, Const(max)));
                }
                else if (!srcIsSignedInt && dstIsSignedInt)
                {
                    src = context.IMinimumU32(src, Const(max));
                }
                else
                {
                    src = dstIsSignedInt
                        ? context.IClampS32(src, Const(min), Const(max))
                        : context.IClampU32(src, Const(min), Const(max));
                }

                if (isIntMin != null)
                {
                    int satVal = (absolute && negate)
                        ? (dstIsSignedInt ? min : 0)
                        : (dstType == ISrcDstFmt.U32 ? int.MinValue : max);
                    src = context.ConditionalSelect(isIntMin, Const(satVal), src);
                }
            }

            context.Copy(GetDest(rd), src);

            SetZnFlags(context, src, writeCC);
        }

        private static Operand UnpackReg(EmitterContext context, DstFmt floatType, bool h, int reg)
        {
            if (floatType == DstFmt.F32)
            {
                return GetSrcReg(context, reg);
            }
            else if (floatType == DstFmt.F16)
            {
                return GetHalfUnpacked(context, GetSrcReg(context, reg), HalfSwizzle.F16)[h ? 1 : 0];
            }
            else if (floatType == DstFmt.F64)
            {
                return GetSrcReg(context, reg, isFP64: true);
            }

            throw new ArgumentException($"Invalid floating point type \"{floatType}\".");
        }

        private static Operand UnpackCbuf(EmitterContext context, DstFmt floatType, bool h, int cbufSlot, int cbufOffset)
        {
            if (floatType == DstFmt.F32)
            {
                return GetSrcCbuf(context, cbufSlot, cbufOffset);
            }
            else if (floatType == DstFmt.F16)
            {
                return GetHalfUnpacked(context, GetSrcCbuf(context, cbufSlot, cbufOffset), HalfSwizzle.F16)[h ? 1 : 0];
            }
            else if (floatType == DstFmt.F64)
            {
                return GetSrcCbuf(context, cbufSlot, cbufOffset, isFP64: true);
            }

            throw new ArgumentException($"Invalid floating point type \"{floatType}\".");
        }

        private static Operand UnpackImm(EmitterContext context, DstFmt floatType, bool h, int imm)
        {
            if (floatType == DstFmt.F32)
            {
                return GetSrcImm(context, imm);
            }
            else if (floatType == DstFmt.F16)
            {
                return GetHalfUnpacked(context, GetSrcImm(context, imm), HalfSwizzle.F16)[h ? 1 : 0];
            }
            else if (floatType == DstFmt.F64)
            {
                return GetSrcImm(context, imm, isFP64: true);
            }

            throw new ArgumentException($"Invalid floating point type \"{floatType}\".");
        }

        private static void WriteFP(EmitterContext context, DstFmt type, Operand srcB, int rd)
        {
            Operand dest = GetDest(rd);

            if (type == DstFmt.F32)
            {
                context.Copy(dest, srcB);
            }
            else if (type == DstFmt.F16)
            {
                context.Copy(dest, context.PackHalf2x16(srcB, ConstF(0)));
            }
            else /* if (type == FPType.FP64) */
            {
                Operand dest2 = GetDest2(rd);

                context.Copy(dest, context.UnpackDouble2x32Low(srcB));
                context.Copy(dest2, context.UnpackDouble2x32High(srcB));
            }
        }

        private static Instruction ToInstFPType(this DstFmt type)
        {
            return type == DstFmt.F64 ? Instruction.FP64 : Instruction.FP32;
        }
    }
}

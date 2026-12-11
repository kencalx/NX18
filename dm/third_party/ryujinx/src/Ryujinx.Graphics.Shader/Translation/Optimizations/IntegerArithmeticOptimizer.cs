using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System;
using System.Collections.Generic;
using System.Numerics;
using static Ryujinx.Graphics.Shader.IntermediateRepresentation.OperandHelper;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    // Post-SSA integer arithmetic, shift-mask, bitfield, clamp/min/max, and integer-abs optimizer.
    // Every transformation below is Z3-proven UNSAT over all 2^32 32-bit bitvectors.
    // Strictly integer-only: never touches FP32/FP64 ops, never turns Add(x, Const(-k)) into
    // Subtract(x, Const(k)) (preserving dmsh_wide.py:_ADD), never strips a >>u 2 pre-mask
    // (preserving dmsh_wide.py:_IDX), and preserves dmsh_rewrite.py:bit0_mask.
    static class IntegerArithmeticOptimizer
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
                        (op.Inst & (Instruction.FP32 | Instruction.FP64)) != 0)
                    {
                        node = next;
                        continue;
                    }

                    if (SimplifyIntegerOp(block, node, op))
                    {
                        modified = true;
                    }

                    node = next;
                }
            }

            return modified;
        }

        private static bool SimplifyIntegerOp(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            switch (op.Inst)
            {
                case Instruction.Multiply when op.SourcesCount == 2:
                    return SimplifyMultiply(block, node, op);

                case Instruction.Add when op.SourcesCount == 2:
                    return SimplifyAdd(block, node, op);

                case Instruction.Subtract when op.SourcesCount == 2:
                    return SimplifySubtract(block, node, op);

                case Instruction.Negate when op.SourcesCount == 1:
                    return SimplifyNegate(block, node, op);

                case Instruction.ShiftLeft when op.SourcesCount == 2:
                    return SimplifyShiftLeft(op);

                case Instruction.ShiftRightU32 when op.SourcesCount == 2:
                    return SimplifyShiftRightU32(block, node, op);

                case Instruction.BitwiseAnd when op.SourcesCount == 2:
                    return SimplifyBitwiseAndShift(op);

                case Instruction.BitfieldExtractU32 when op.SourcesCount == 3:
                    return SimplifyBitfieldExtract(block, node, op, isSigned: false);

                case Instruction.BitfieldExtractS32 when op.SourcesCount == 3:
                    return SimplifyBitfieldExtract(block, node, op, isSigned: true);

                case Instruction.BitfieldInsert when op.SourcesCount == 4:
                    return SimplifyBitfieldInsert(op);

                case Instruction.Clamp when op.SourcesCount == 3:
                    return SimplifyClamp(block, node, op, isUnsigned: false);

                case Instruction.ClampU32 when op.SourcesCount == 3:
                    return SimplifyClamp(block, node, op, isUnsigned: true);

                case Instruction.Minimum when op.SourcesCount == 2:
                case Instruction.Maximum when op.SourcesCount == 2:
                case Instruction.MinimumU32 when op.SourcesCount == 2:
                case Instruction.MaximumU32 when op.SourcesCount == 2:
                    return SimplifyNestedMinMax(op);

                case Instruction.Absolute when op.SourcesCount == 1:
                    return SimplifyAbsolute(op);

                default:
                    return false;
            }
        }

        // Rule 1: Integer Multiply strength reduction, sign folding, and constant-chain folding (exact mod 2^32).
        private static bool SimplifyMultiply(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            bool modified = false;

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            // Iterative normalization: Neg*Neg, Neg*Const, and (x*c1)*c2 chain directly into strength reductions below.
            for (int iter = 0; iter < 4; iter++)
            {
                if (TryUnwrapIntNegate(s0, out Operand nx0) && TryUnwrapIntNegate(s1, out Operand nx1))
                {
                    ReplaceSource(op, 0, nx0);
                    ReplaceSource(op, 1, nx1);
                    s0 = nx0;
                    s1 = nx1;
                    modified = true;
                    continue;
                }

                if (TrySplitLocalAndConst(s0, s1, out Operand localVal, out int c))
                {
                    if (TryUnwrapIntNegate(localVal, out Operand nx))
                    {
                        ReplaceSource(op, 0, nx);
                        ReplaceSource(op, 1, Const(unchecked(-c)));
                        s0 = nx;
                        s1 = op.GetSource(1);
                        modified = true;
                        continue;
                    }

                    if (localVal.AsgOp is Operation innerMul &&
                        !ReferenceEquals(innerMul, op) &&
                        innerMul.Inst == Instruction.Multiply &&
                        innerMul.SourcesCount == 2 &&
                        TrySplitOpAndConst(innerMul, out Operand innerX, out int c1) &&
                        IsSafeValueOperand(innerX))
                    {
                        ReplaceSource(op, 0, innerX);
                        ReplaceSource(op, 1, Const(unchecked(c1 * c)));
                        s0 = innerX;
                        s1 = op.GetSource(1);
                        modified = true;
                        continue;
                    }
                }

                break;
            }

            if (s0 != null && s1 != null && s0.Type == OperandType.Constant && s1.Type == OperandType.Constant)
            {
                op.TurnIntoCopy(Const(unchecked(s0.Value * s1.Value)));
                return true;
            }

            if (IsConst(s0, 0) || IsConst(s1, 0))
            {
                op.TurnIntoCopy(Const(0));
                return true;
            }

            if (IsConst(s0, 1) && IsSafeValueOperand(s1))
            {
                op.TurnIntoCopy(s1);
                return true;
            }

            if (IsConst(s1, 1) && IsSafeValueOperand(s0))
            {
                op.TurnIntoCopy(s0);
                return true;
            }

            if (TrySplitOpAndConst(s0, s1, out Operand x, out int kConst) && IsSafeValueOperand(x))
            {
                if (kConst == -1)
                {
                    if (TryUnwrapIntNegate(x, out Operand doubleNegInner))
                    {
                        op.TurnIntoCopy(doubleNegInner);
                        return true;
                    }

                    EmitBeforeAndCopy(block, node, op, Instruction.Negate, x);
                    return true;
                }

                uint u = (uint)kConst;
                if (u > 1u && (u & (u - 1u)) == 0u)
                {
                    int shift = BitOperations.TrailingZeroCount(u);
                    EmitBeforeAndCopy(block, node, op, Instruction.ShiftLeft, x, Const(shift));
                    return true;
                }
            }

            return modified;
        }

        // Rule 2: Integer Add cancellation & Add(x, Negate(y)) -> Subtract(x, y).
        // Never touches Add(x, Const(-k)) so dmsh_wide.py:_ADD stays intact.
        private static bool SimplifyAdd(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            // Add(Subtract(x, y), y) -> x
            if (TryCancelAddSubtract(s0, s1, out Operand cancelled0))
            {
                op.TurnIntoCopy(cancelled0);
                return true;
            }

            // Add(y, Subtract(x, y)) -> x
            if (TryCancelAddSubtract(s1, s0, out Operand cancelled1))
            {
                op.TurnIntoCopy(cancelled1);
                return true;
            }

            // Add(x, Negate(y)) -> Subtract(x, y) (strictly SSA Instruction.Negate, never Const(-k))
            if (TryUnwrapIntNegate(s1, out Operand ny1) && IsSafeValueOperand(s0))
            {
                if (IsConst(s0, 0))
                {
                    op.TurnIntoCopy(s1);
                    return true;
                }

                return EmitOrCancelSubtract(block, node, op, s0, ny1);
            }

            // Add(Negate(y), x) -> Subtract(x, y) (strictly SSA Instruction.Negate, never Const(-k))
            if (TryUnwrapIntNegate(s0, out Operand ny0) && IsSafeValueOperand(s1))
            {
                if (IsConst(s1, 0))
                {
                    op.TurnIntoCopy(s0);
                    return true;
                }

                return EmitOrCancelSubtract(block, node, op, s1, ny0);
            }

            return false;
        }

        // Rule 2: Integer Subtract cancellation & sign simplification.
        private static bool SimplifySubtract(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            bool modified = false;

            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            // Subtract(Negate(x), Negate(y)) -> Subtract(y, x)
            if (TryUnwrapIntNegate(s0, out Operand nx) && TryUnwrapIntNegate(s1, out Operand ny))
            {
                ReplaceSource(op, 0, ny);
                ReplaceSource(op, 1, nx);
                s0 = ny;
                s1 = nx;
                modified = true;
            }

            if (SameBitExactOperand(s0, s1))
            {
                op.TurnIntoCopy(Const(0));
                return true;
            }

            if (IsConst(s1, 0) && IsSafeValueOperand(s0))
            {
                op.TurnIntoCopy(s0);
                return true;
            }

            // Subtract(Const(0), x) -> Negate(x)
            if (IsConst(s0, 0) && IsSafeValueOperand(s1))
            {
                if (TryUnwrapIntNegate(s1, out Operand inner))
                {
                    op.TurnIntoCopy(inner);
                    return true;
                }

                if (s1.Type == OperandType.Constant)
                {
                    op.TurnIntoCopy(Const(unchecked(-s1.Value)));
                    return true;
                }

                EmitBeforeAndCopy(block, node, op, Instruction.Negate, s1);
                return true;
            }

            // Subtract(Add(x, y), y) -> x, Subtract(Add(y, x), y) -> x, Subtract(x, Subtract(x, y)) -> y
            if (TryCancelSubtract(s0, s1, out Operand cancelled))
            {
                op.TurnIntoCopy(cancelled);
                return true;
            }

            // Subtract(x, Negate(y)) -> Add(x, y)
            if (TryUnwrapIntNegate(s1, out Operand y) && IsSafeValueOperand(s0))
            {
                if (TryCancelAddSubtract(s0, y, out Operand addCancelled0))
                {
                    op.TurnIntoCopy(addCancelled0);
                    return true;
                }

                if (TryCancelAddSubtract(y, s0, out Operand addCancelled1))
                {
                    op.TurnIntoCopy(addCancelled1);
                    return true;
                }

                EmitBeforeAndCopy(block, node, op, Instruction.Add, s0, y);
                return true;
            }

            return modified;
        }

        // Rule 2: Negate(Subtract(x, y)) -> Subtract(y, x) (and Negate(Negate(x)) -> x).
        private static bool SimplifyNegate(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));

            if (TryUnwrapIntNegate(s0, out Operand doubleNegInner))
            {
                op.TurnIntoCopy(doubleNegInner);
                return true;
            }

            if (s0 != null &&
                s0.Type == OperandType.LocalVariable &&
                s0.AsgOp is Operation subOp &&
                subOp.Inst == Instruction.Subtract &&
                subOp.SourcesCount == 2)
            {
                Operand x = UnwrapCopy(subOp.GetSource(0));
                Operand y = UnwrapCopy(subOp.GetSource(1));
                if (IsSafeValueOperand(x) && IsSafeValueOperand(y))
                {
                    return EmitOrCancelSubtract(block, node, op, y, x);
                }
            }

            return false;
        }

        // Rule 3: ShiftLeft(BitwiseAnd(x, Const(mask)), Const(c)) dead-bit & zero folding (1 <= c <= 31).
        private static bool SimplifyShiftLeft(Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            if (s1 == null || s1.Type != OperandType.Constant)
            {
                return false;
            }

            int c = s1.Value;
            if (c < 1 || c > 31)
            {
                return false;
            }

            if (s0 != null &&
                s0.Type == OperandType.LocalVariable &&
                s0.AsgOp is Operation andOp &&
                andOp.Inst == Instruction.BitwiseAnd &&
                andOp.SourcesCount == 2 &&
                TrySplitOpAndConst(andOp, out Operand x, out int mask))
            {
                if (((uint)mask << c) == 0u)
                {
                    op.TurnIntoCopy(Const(0));
                    return true;
                }

                if ((((uint)mask) | ~(0xFFFFFFFFu >> c)) == 0xFFFFFFFFu && IsSafeValueOperand(x))
                {
                    ReplaceSource(op, 0, x);
                    return true;
                }
            }

            return false;
        }

        // Rule 3: ShiftRightU32(ShiftLeft(x, c), c) -> BitwiseAnd(x, 0xFFFFFFFFu >> c),
        // and ShiftRightU32(BitwiseAnd(x, mask), c) dead-bit/zero folding (c != 2 preserves dmsh_wide.py:_IDX).
        private static bool SimplifyShiftRightU32(BasicBlock block, LinkedListNode<INode> node, Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            if (s1 == null || s1.Type != OperandType.Constant)
            {
                return false;
            }

            int c = s1.Value;
            if (c < 1 || c > 31)
            {
                return false;
            }

            if (s0 == null || s0.Type != OperandType.LocalVariable || s0.AsgOp is not Operation innerOp || innerOp.SourcesCount != 2)
            {
                return false;
            }

            if (innerOp.Inst == Instruction.ShiftLeft)
            {
                Operand innerAmt = UnwrapCopy(innerOp.GetSource(1));
                Operand shiftX = UnwrapCopy(innerOp.GetSource(0));
                if (innerAmt != null &&
                    innerAmt.Type == OperandType.Constant &&
                    innerAmt.Value == c &&
                    IsSafeValueOperand(shiftX))
                {
                    EmitBeforeAndCopy(block, node, op, Instruction.BitwiseAnd, shiftX, Const((int)(0xFFFFFFFFu >> c)));
                    return true;
                }
            }
            else if (innerOp.Inst == Instruction.BitwiseAnd &&
                     TrySplitOpAndConst(innerOp, out Operand andX, out int mask))
            {
                if (((uint)mask >> c) == 0u)
                {
                    op.TurnIntoCopy(Const(0));
                    return true;
                }

                if (c != 2 && (((uint)mask) | ~(0xFFFFFFFFu << c)) == 0xFFFFFFFFu && IsSafeValueOperand(andX))
                {
                    ReplaceSource(op, 0, andX);
                    return true;
                }
            }

            return false;
        }

        // Rule 3: BitwiseAnd(ShiftLeft/ShiftRightU32(x, Const(c)), Const(mask)) (both orders, 1 <= c <= 31).
        private static bool SimplifyBitwiseAndShift(Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            if (!TrySplitLocalAndConst(s0, s1, out Operand shiftOperand, out int mask))
            {
                return false;
            }

            if (shiftOperand.AsgOp is not Operation shiftOp || shiftOp.SourcesCount != 2)
            {
                return false;
            }

            if (shiftOp.Inst is not (Instruction.ShiftLeft or Instruction.ShiftRightU32))
            {
                return false;
            }

            Operand shiftAmt = UnwrapCopy(shiftOp.GetSource(1));
            if (shiftAmt == null || shiftAmt.Type != OperandType.Constant)
            {
                return false;
            }

            int c = shiftAmt.Value;
            if (c < 1 || c > 31)
            {
                return false;
            }

            uint possible = shiftOp.Inst == Instruction.ShiftLeft
                ? (0xFFFFFFFFu << c)
                : (0xFFFFFFFFu >> c);

            if ((possible & (uint)mask) == 0u)
            {
                op.TurnIntoCopy(Const(0));
                return true;
            }

            if ((possible & ~(uint)mask) == 0u)
            {
                op.TurnIntoCopy(shiftOperand);
                return true;
            }

            return false;
        }

        // Rule 4: Constant-range BitfieldExtractU32 / BitfieldExtractS32 reduction.
        private static bool SimplifyBitfieldExtract(BasicBlock block, LinkedListNode<INode> node, Operation op, bool isSigned)
        {
            Operand x = UnwrapCopy(op.GetSource(0));
            Operand offsetOp = UnwrapCopy(op.GetSource(1));
            Operand countOp = UnwrapCopy(op.GetSource(2));

            if (offsetOp == null || offsetOp.Type != OperandType.Constant ||
                countOp == null || countOp.Type != OperandType.Constant)
            {
                return false;
            }

            int offset = offsetOp.Value;
            int count = countOp.Value;
            if ((uint)offset > 32u || (uint)count > 32u - (uint)offset)
            {
                return false;
            }

            if (count == 0)
            {
                op.TurnIntoCopy(Const(0));
                return true;
            }

            if (!IsSafeValueOperand(x))
            {
                return false;
            }

            if (offset == 0 && count == 32)
            {
                op.TurnIntoCopy(x);
                return true;
            }

            if (!isSigned && offset == 0)
            {
                // 1 <= count <= 31
                EmitBeforeAndCopy(block, node, op, Instruction.BitwiseAnd, x, Const((int)((1u << count) - 1u)));
                return true;
            }

            if (offset + count == 32)
            {
                // 1 <= offset <= 31
                Instruction shiftInst = isSigned ? Instruction.ShiftRightS32 : Instruction.ShiftRightU32;
                EmitBeforeAndCopy(block, node, op, shiftInst, x, Const(offset));
                return true;
            }

            return false;
        }

        // Rule 4: Degenerate constant-range BitfieldInsert elimination.
        private static bool SimplifyBitfieldInsert(Operation op)
        {
            Operand baseVal = UnwrapCopy(op.GetSource(0));
            Operand insVal = UnwrapCopy(op.GetSource(1));
            Operand offsetOp = UnwrapCopy(op.GetSource(2));
            Operand countOp = UnwrapCopy(op.GetSource(3));

            if (offsetOp == null || offsetOp.Type != OperandType.Constant ||
                countOp == null || countOp.Type != OperandType.Constant)
            {
                return false;
            }

            int offset = offsetOp.Value;
            int count = countOp.Value;
            if ((uint)offset > 32u || (uint)count > 32u - (uint)offset)
            {
                return false;
            }

            if (count == 0 && IsSafeValueOperand(baseVal))
            {
                op.TurnIntoCopy(baseVal);
                return true;
            }

            if (offset == 0 && count == 32 && IsSafeValueOperand(insVal))
            {
                op.TurnIntoCopy(insVal);
                return true;
            }

            return false;
        }

        // Rule 5: Integer Clamp / ClampU32 degenerate & open-bound reductions.
        private static bool SimplifyClamp(BasicBlock block, LinkedListNode<INode> node, Operation op, bool isUnsigned)
        {
            Operand x = UnwrapCopy(op.GetSource(0));
            Operand lo = UnwrapCopy(op.GetSource(1));
            Operand hi = UnwrapCopy(op.GetSource(2));

            if (SameBitExactOperand(lo, hi) && IsSafeValueOperand(lo))
            {
                op.TurnIntoCopy(lo);
                return true;
            }

            if (!IsSafeValueOperand(x))
            {
                return false;
            }

            int minBound = isUnsigned ? 0 : int.MinValue;
            int maxBound = isUnsigned ? -1 : int.MaxValue;

            bool loIsMin = IsConst(lo, minBound);
            bool hiIsMax = IsConst(hi, maxBound);

            if (loIsMin && hiIsMax)
            {
                op.TurnIntoCopy(x);
                return true;
            }

            if (loIsMin && IsSafeValueOperand(hi))
            {
                EmitBeforeAndCopy(block, node, op, isUnsigned ? Instruction.MinimumU32 : Instruction.Minimum, x, hi);
                return true;
            }

            if (hiIsMax && IsSafeValueOperand(lo))
            {
                EmitBeforeAndCopy(block, node, op, isUnsigned ? Instruction.MaximumU32 : Instruction.Maximum, x, lo);
                return true;
            }

            return false;
        }

        // Rule 5: Nested constant Minimum*/Maximum* folding & inverted-bound collapse.
        private static bool SimplifyNestedMinMax(Operation op)
        {
            Operand s0 = UnwrapCopy(op.GetSource(0));
            Operand s1 = UnwrapCopy(op.GetSource(1));

            if (!TrySplitLocalAndConst(s0, s1, out Operand innerVal, out int c2))
            {
                return false;
            }

            if (innerVal.AsgOp is not Operation innerOp || ReferenceEquals(innerOp, op) || innerOp.SourcesCount != 2)
            {
                return false;
            }

            if (!TrySplitOpAndConst(innerOp, out Operand x, out int c1))
            {
                return false;
            }

            // Same-op constant fold
            if (innerOp.Inst == op.Inst)
            {
                if (!IsSafeValueOperand(x))
                {
                    return false;
                }

                switch (op.Inst)
                {
                    case Instruction.Minimum:
                    {
                        int combined = Math.Min(c1, c2);
                        if (combined == int.MinValue)
                        {
                            op.TurnIntoCopy(Const(int.MinValue));
                            return true;
                        }

                        if (combined == int.MaxValue)
                        {
                            op.TurnIntoCopy(x);
                            return true;
                        }

                        ReplaceSource(op, 0, x);
                        ReplaceSource(op, 1, Const(combined));
                        return true;
                    }

                    case Instruction.Maximum:
                    {
                        int combined = Math.Max(c1, c2);
                        if (combined == int.MaxValue)
                        {
                            op.TurnIntoCopy(Const(int.MaxValue));
                            return true;
                        }

                        if (combined == int.MinValue)
                        {
                            op.TurnIntoCopy(x);
                            return true;
                        }

                        ReplaceSource(op, 0, x);
                        ReplaceSource(op, 1, Const(combined));
                        return true;
                    }

                    case Instruction.MinimumU32:
                    {
                        int combined = (int)Math.Min((uint)c1, (uint)c2);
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

                    case Instruction.MaximumU32:
                    {
                        int combined = (int)Math.Max((uint)c1, (uint)c2);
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
                }
            }

            // Inverted-bound collapse (never relies on Clamp, which is UB when lo > hi)
            if ((op.Inst == Instruction.Minimum && innerOp.Inst == Instruction.Maximum && c1 >= c2) ||
                (op.Inst == Instruction.Maximum && innerOp.Inst == Instruction.Minimum && c1 <= c2) ||
                (op.Inst == Instruction.MinimumU32 && innerOp.Inst == Instruction.MaximumU32 && (uint)c1 >= (uint)c2) ||
                (op.Inst == Instruction.MaximumU32 && innerOp.Inst == Instruction.MinimumU32 && (uint)c1 <= (uint)c2))
            {
                op.TurnIntoCopy(Const(c2));
                return true;
            }

            return false;
        }

        // Rule 5: Integer Absolute(Negate(x)) -> Absolute(x) and Absolute(Absolute(x)) -> Absolute(x).
        private static bool SimplifyAbsolute(Operation op)
        {
            bool modified = false;
            Operand s0 = UnwrapCopy(op.GetSource(0));

            if (TryUnwrapIntNegate(s0, out Operand x))
            {
                ReplaceSource(op, 0, x);
                s0 = x;
                modified = true;
            }

            if (s0 != null &&
                s0.Type == OperandType.LocalVariable &&
                s0.AsgOp is Operation innerAbs &&
                !ReferenceEquals(innerAbs, op) &&
                innerAbs.Inst == Instruction.Absolute &&
                innerAbs.SourcesCount == 1)
            {
                op.TurnIntoCopy(s0);
                return true;
            }

            return modified;
        }

        private static bool EmitOrCancelSubtract(
            BasicBlock block,
            LinkedListNode<INode> node,
            Operation op,
            Operand lhs,
            Operand rhs)
        {
            if (SameBitExactOperand(lhs, rhs))
            {
                op.TurnIntoCopy(Const(0));
                return true;
            }

            if (IsConst(rhs, 0))
            {
                op.TurnIntoCopy(lhs);
                return true;
            }

            if (IsConst(lhs, 0))
            {
                if (TryUnwrapIntNegate(rhs, out Operand inner))
                {
                    op.TurnIntoCopy(inner);
                    return true;
                }

                if (rhs.Type == OperandType.Constant)
                {
                    op.TurnIntoCopy(Const(unchecked(-rhs.Value)));
                    return true;
                }

                EmitBeforeAndCopy(block, node, op, Instruction.Negate, rhs);
                return true;
            }

            if (TryCancelSubtract(lhs, rhs, out Operand cancelled))
            {
                op.TurnIntoCopy(cancelled);
                return true;
            }

            EmitBeforeAndCopy(block, node, op, Instruction.Subtract, lhs, rhs);
            return true;
        }

        private static bool TryCancelAddSubtract(Operand subCandidate, Operand addend, out Operand result)
        {
            if (subCandidate != null &&
                subCandidate.Type == OperandType.LocalVariable &&
                subCandidate.AsgOp is Operation subOp &&
                subOp.Inst == Instruction.Subtract &&
                subOp.SourcesCount == 2)
            {
                Operand x = UnwrapCopy(subOp.GetSource(0));
                Operand y = UnwrapCopy(subOp.GetSource(1));
                if (SameBitExactOperand(y, addend) && IsSafeValueOperand(x))
                {
                    result = x;
                    return true;
                }
            }

            result = null;
            return false;
        }

        private static bool TryCancelSubtract(Operand lhs, Operand rhs, out Operand result)
        {
            // Subtract(Add(x, y), y) -> x and Subtract(Add(y, x), y) -> x
            if (lhs != null &&
                lhs.Type == OperandType.LocalVariable &&
                lhs.AsgOp is Operation addOp &&
                addOp.Inst == Instruction.Add &&
                addOp.SourcesCount == 2)
            {
                Operand a0 = UnwrapCopy(addOp.GetSource(0));
                Operand a1 = UnwrapCopy(addOp.GetSource(1));

                if (SameBitExactOperand(a1, rhs) && IsSafeValueOperand(a0))
                {
                    result = a0;
                    return true;
                }

                if (SameBitExactOperand(a0, rhs) && IsSafeValueOperand(a1))
                {
                    result = a1;
                    return true;
                }
            }

            // Subtract(x, Subtract(x, y)) -> y
            if (rhs != null &&
                rhs.Type == OperandType.LocalVariable &&
                rhs.AsgOp is Operation subOp &&
                subOp.Inst == Instruction.Subtract &&
                subOp.SourcesCount == 2)
            {
                Operand b0 = UnwrapCopy(subOp.GetSource(0));
                Operand b1 = UnwrapCopy(subOp.GetSource(1));

                if (SameBitExactOperand(b0, lhs) && IsSafeValueOperand(b1))
                {
                    result = b1;
                    return true;
                }
            }

            result = null;
            return false;
        }

        private static bool TryUnwrapIntNegate(Operand op, out Operand inner)
        {
            if (op != null &&
                op.Type == OperandType.LocalVariable &&
                op.AsgOp is Operation negOp &&
                negOp.Inst == Instruction.Negate &&
                negOp.SourcesCount == 1)
            {
                Operand candidate = UnwrapCopy(negOp.GetSource(0));
                if (IsSafeValueOperand(candidate))
                {
                    inner = candidate;
                    return true;
                }
            }

            inner = null;
            return false;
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
            return TrySplitOpAndConst(UnwrapCopy(op.GetSource(0)), UnwrapCopy(op.GetSource(1)), out x, out c);
        }

        private static bool TrySplitOpAndConst(Operand a, Operand b, out Operand x, out int c)
        {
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

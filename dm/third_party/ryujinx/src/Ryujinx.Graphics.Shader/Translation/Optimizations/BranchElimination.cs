using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using System;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    static class BranchElimination
    {
        public static bool RunPass(BasicBlock block)
        {
            BasicBlock nextBlock = Next(block);

            if (block.HasBranch && IsRedundantBranch(block, (Operation)block.GetLastOp(), nextBlock) &&
                SamePhiSources(block.Branch, block, nextBlock))
            {
                block.Branch = null;

                return true;
            }

            return false;
        }

        private static bool IsRedundantBranch(BasicBlock block, Operation current, BasicBlock nextBlock)
        {
            // Here we check that:
            // - The current block ends with a branch.
            // - The next block only contains a branch.
            // - The branch on the next block is unconditional.
            // - Both branches are jumping to the same location.
            // - Target block has no PhiNode distinguishing direct jump from block vs fallthrough via nextBlock.
            // In this case, the branch on the current block can be removed,
            // as the next block is going to jump to the same place anyway.

            if (nextBlock?.Operations.First?.Value is not Operation next)
            {
                return false;
            }

            if (next.Inst != Instruction.Branch)
            {
                return false;
            }

            return current.Dest == next.Dest && !HasPhiConflict(block, nextBlock, block.Branch);
        }

        private static bool HasPhiConflict(BasicBlock block, BasicBlock nextBlock, BasicBlock target)
        {
            if (target == null)
            {
                return false;
            }

            foreach (INode node in target.Operations)
            {
                if (node is not PhiNode phi)
                {
                    if (node is CommentNode)
                    {
                        continue;
                    }

                    break;
                }

                Operand blockSrc = null;
                Operand nextSrc = null;

                for (int i = 0; i < phi.SourcesCount; i++)
                {
                    BasicBlock pred = phi.GetBlock(i);

                    if (pred == block)
                    {
                        blockSrc = phi.GetSource(i);
                    }
                    else if (pred == nextBlock)
                    {
                        nextSrc = phi.GetSource(i);
                    }
                }

                if ((blockSrc != null || nextSrc != null) &&
                    (blockSrc == null || nextSrc == null || !Utils.IsSameOperand(blockSrc, nextSrc)))
                {
                    return true;
                }
            }

            return false;
        }

        private static bool SamePhiSources(BasicBlock target, BasicBlock current, BasicBlock nextBlock)
        {
            // nxnative (upstream b1c871552): we are in SSA form before PhiFunctions.Remove appends a copy to each phi's source block.
            // Removing the branch makes `current` fall through `current.Next .. nextBlock` into `target`.
            // Any block on that fallthrough path that appears in a target phi will execute its phi copy
            // unconditionally, overwriting whatever value the direct edge `current -> target` carried.
            // Ssa.InsertPhi records the defining dominator (not always `current` itself), so resolve
            // `current`'s incoming operand along its immediate-dominator chain.
            // NX 18: runs beside HasPhiConflict above (S2Arm df2c0ccbc), which compares only the sources recorded under `current`
            // and `nextBlock`; this one also covers the empty blocks Next skips and a source recorded under `current`'s dominator.

            foreach (INode node in target.Operations)
            {
                if (node is not PhiNode phi)
                {
                    continue;
                }

                Operand fromCurrent = null;
                bool resolvedCurrent = false;

                for (int index = 0; index < phi.SourcesCount; index++)
                {
                    if (!IsOnFallthroughPath(phi.GetBlock(index), current.Next, nextBlock))
                    {
                        continue;
                    }

                    if (!resolvedCurrent)
                    {
                        fromCurrent = FindIncomingPhiSource(phi, current);
                        resolvedCurrent = true;
                    }

                    Operand fromPath = phi.GetSource(index);

                    if (fromCurrent == null || fromPath == null || !Utils.IsSameOperand(fromCurrent, fromPath))
                    {
                        return false;
                    }
                }
            }

            return true;
        }

        private static bool IsOnFallthroughPath(BasicBlock candidate, BasicBlock first, BasicBlock last)
        {
            for (BasicBlock p = first; p != null; p = p.Next)
            {
                if (p == candidate)
                {
                    return true;
                }

                if (p == last)
                {
                    break;
                }
            }

            return false;
        }

        private static Operand FindIncomingPhiSource(PhiNode phi, BasicBlock current)
        {
            for (BasicBlock dom = current; dom != null; dom = dom.ImmediateDominator == dom ? null : dom.ImmediateDominator)
            {
                for (int index = 0; index < phi.SourcesCount; index++)
                {
                    if (phi.GetBlock(index) == dom)
                    {
                        return phi.GetSource(index);
                    }
                }
            }

            return null;
        }

        private static BasicBlock Next(BasicBlock block)
        {
            block = block.Next;

            while (block != null && block.Operations.Count == 0)
            {
                if (block.HasBranch)
                {
                    throw new InvalidOperationException("Found a bogus empty block that \"ends with a branch\".");
                }

                block = block.Next;
            }

            return block;
        }
    }
}

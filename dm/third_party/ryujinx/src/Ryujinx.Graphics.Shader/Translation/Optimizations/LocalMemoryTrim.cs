using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using Ryujinx.Graphics.Shader.StructuredIr;
using System.Collections.Generic;

namespace Ryujinx.Graphics.Shader.Translation.Optimizations
{
    static class LocalMemoryTrim
    {
        // nxnative: After optimization and bindless local-memory recovery, dead stores to thread-local spill
        // slots often keep a large Private array alive in SPIR-V/MSL (increasing GPU thread register/stack
        // footprint). When every access to the shader's local_memory array uses a constant in-range word
        // index, drop stores to words that are never loaded (plus their newly-dead pure producers), remove
        // the array altogether if no loads remain, or shrink its length to max(loadedWords) + 1.
        public static void RunPass(ControlFlowGraph[] cfgs, ResourceManager resourceManager)
        {
            int lmemId = resourceManager.LocalMemoryId;
            if (lmemId < 0 ||
                !resourceManager.Properties.LocalMemories.TryGetValue(lmemId, out MemoryDefinition def) ||
                !def.Type.HasFlag(AggregateType.Array) ||
                def.ArrayLength <= 0)
            {
                return;
            }

            HashSet<int> loadedWords = new();
            List<(BasicBlock Block, LinkedListNode<INode> Node, int WordIdx)> stores = new();
            Dictionary<INode, (BasicBlock Block, LinkedListNode<INode> Node)> nodeLoc = null;
            Queue<INode> deadCandidates = new();
            bool removedAny;

            do
            {
                loadedWords.Clear();
                stores.Clear();
                removedAny = false;

                for (int i = 0; i < cfgs.Length; i++)
                {
                    BasicBlock[] blocks = cfgs[i].Blocks;

                    for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
                    {
                        BasicBlock block = blocks[blkIndex];

                        for (LinkedListNode<INode> node = block.Operations.First; node != null; node = node.Next)
                        {
                            if (node.Value is not Operation op || op.StorageKind != StorageKind.LocalMemory)
                            {
                                continue;
                            }

                            if (op.SourcesCount == 0 || op.GetSource(0).Type != OperandType.Constant)
                            {
                                return;
                            }

                            if (op.GetSource(0).Value != lmemId)
                            {
                                continue;
                            }

                            if (op.Inst == Instruction.Load && op.SourcesCount == 2)
                            {
                                Operand idx = op.GetSource(1);
                                if (idx.Type != OperandType.Constant || (uint)idx.Value >= (uint)def.ArrayLength)
                                {
                                    return;
                                }

                                loadedWords.Add(idx.Value);
                            }
                            else if (op.Inst == Instruction.Store && op.SourcesCount == 3)
                            {
                                Operand idx = op.GetSource(1);
                                if (idx.Type != OperandType.Constant || (uint)idx.Value >= (uint)def.ArrayLength)
                                {
                                    return;
                                }

                                stores.Add((block, node, idx.Value));
                            }
                            else
                            {
                                return;
                            }
                        }
                    }
                }

                foreach ((BasicBlock block, LinkedListNode<INode> node, int wordIdx) in stores)
                {
                    if (!loadedWords.Contains(wordIdx))
                    {
                        RemoveNodeAndEnqueueDead(block, node, deadCandidates);
                        removedAny = true;
                    }
                }

                if (deadCandidates.Count > 0)
                {
                    nodeLoc ??= BuildNodeLocations(cfgs);

                    while (deadCandidates.TryDequeue(out INode cand))
                    {
                        if (!IsUnused(cand) || !nodeLoc.TryGetValue(cand, out (BasicBlock Block, LinkedListNode<INode> Node) loc) || loc.Node.List == null)
                        {
                            continue;
                        }

                        RemoveNodeAndEnqueueDead(loc.Block, loc.Node, deadCandidates);
                    }
                }
            }
            while (removedAny);

            if (loadedWords.Count == 0)
            {
                resourceManager.Properties.RemoveLocalMemory(lmemId);
            }
            else
            {
                int maxWord = -1;
                foreach (int w in loadedWords)
                {
                    if (w > maxWord)
                    {
                        maxWord = w;
                    }
                }

                int needed = maxWord + 1;
                if (needed < def.ArrayLength)
                {
                    resourceManager.Properties.ResizeLocalMemory(lmemId, needed);
                }
            }
        }

        private static Dictionary<INode, (BasicBlock Block, LinkedListNode<INode> Node)> BuildNodeLocations(ControlFlowGraph[] cfgs)
        {
            Dictionary<INode, (BasicBlock Block, LinkedListNode<INode> Node)> map = new();

            for (int i = 0; i < cfgs.Length; i++)
            {
                BasicBlock[] blocks = cfgs[i].Blocks;

                for (int blkIndex = 0; blkIndex < blocks.Length; blkIndex++)
                {
                    BasicBlock block = blocks[blkIndex];

                    for (LinkedListNode<INode> node = block.Operations.First; node != null; node = node.Next)
                    {
                        map[node.Value] = (block, node);
                    }
                }
            }

            return map;
        }

        private static void RemoveNodeAndEnqueueDead(BasicBlock block, LinkedListNode<INode> llNode, Queue<INode> deadCandidates)
        {
            block.Operations.Remove(llNode);

            INode node = llNode.Value;
            for (int index = 0; index < node.SourcesCount; index++)
            {
                Operand src = node.GetSource(index);
                if (src.Type != OperandType.LocalVariable)
                {
                    continue;
                }

                if (src.UseOps.Remove(node) && src.UseOps.Count == 0 && src.AsgOp != null)
                {
                    deadCandidates.Enqueue(src.AsgOp);
                }
            }
        }

        private static bool IsUnused(INode node)
        {
            return !HasSideEffects(node) && DestIsLocalVar(node) && DestHasNoUses(node);
        }

        private static bool HasSideEffects(INode node)
        {
            if (node is Operation operation)
            {
                switch (operation.Inst & Instruction.Mask)
                {
                    case Instruction.AtomicAdd:
                    case Instruction.AtomicAnd:
                    case Instruction.AtomicCompareAndSwap:
                    case Instruction.AtomicMaxS32:
                    case Instruction.AtomicMaxU32:
                    case Instruction.AtomicMinS32:
                    case Instruction.AtomicMinU32:
                    case Instruction.AtomicOr:
                    case Instruction.AtomicSwap:
                    case Instruction.AtomicXor:
                    case Instruction.Call:
                    case Instruction.ImageAtomic:
                        return true;
                }
            }

            return false;
        }

        private static bool DestIsLocalVar(INode node)
        {
            if (node.DestsCount == 0)
            {
                return false;
            }

            for (int index = 0; index < node.DestsCount; index++)
            {
                Operand dest = node.GetDest(index);
                if (dest != null && dest.Type != OperandType.LocalVariable)
                {
                    return false;
                }
            }

            return true;
        }

        private static bool DestHasNoUses(INode node)
        {
            for (int index = 0; index < node.DestsCount; index++)
            {
                Operand dest = node.GetDest(index);
                if (dest != null && dest.UseOps.Count != 0)
                {
                    return false;
                }
            }

            return true;
        }
    }
}

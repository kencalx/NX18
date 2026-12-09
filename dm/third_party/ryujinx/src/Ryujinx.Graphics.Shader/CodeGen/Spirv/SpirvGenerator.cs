using Ryujinx.Common;
using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using Ryujinx.Graphics.Shader.StructuredIr;
using Ryujinx.Graphics.Shader.Translation;
using System;
using System.Collections.Generic;
using System.Threading;
using static Spv.Specification;

namespace Ryujinx.Graphics.Shader.CodeGen.Spirv
{
    using SpvInstruction = Spv.Generator.Instruction;
    using SpvInstructionPool = Spv.Generator.GeneratorPool<Spv.Generator.Instruction>;
    using SpvLiteralInteger = Spv.Generator.LiteralInteger;
    using SpvLiteralIntegerPool = Spv.Generator.GeneratorPool<Spv.Generator.LiteralInteger>;

    static class SpirvGenerator
    {
        // Resource pools for Spirv generation. Note: Increase count when more threads are being used.
        private const int GeneratorPoolCount = 1;
        private static readonly ObjectPool<SpvInstructionPool> _instructionPool;
        private static readonly ObjectPool<SpvLiteralIntegerPool> _integerPool;
        private static readonly Lock _poolLock = new();

        static SpirvGenerator()
        {
            _instructionPool = new(() => new SpvInstructionPool(), GeneratorPoolCount);
            _integerPool = new(() => new SpvLiteralIntegerPool(), GeneratorPoolCount);
        }

        private const HelperFunctionsMask NeedsInvocationIdMask = HelperFunctionsMask.SwizzleAdd;

        public static byte[] Generate(StructuredProgramInfo info, CodeGenParameters parameters)
        {
            SpvInstructionPool instPool;
            SpvLiteralIntegerPool integerPool;

            lock (_poolLock)
            {
                instPool = _instructionPool.Allocate();
                integerPool = _integerPool.Allocate();
            }

            CodeGenContext context = new(info, parameters, instPool, integerPool);

            context.AddCapability(Capability.Shader);

            // nxnative: raw global memory goes through physical storage buffer pointers (ShaderProperties.UsesPhysicalPointers), which take 64-bit physical addressing
            if (context.Properties.UsesPhysicalPointers)
            {
                context.AddCapability(Capability.PhysicalStorageBufferAddresses);
                context.AddCapability(Capability.Int64);
                context.AddExtension("SPV_KHR_physical_storage_buffer");
                context.SetMemoryModel(AddressingModel.PhysicalStorageBuffer64, MemoryModel.GLSL450);
            }
            else
            {
                context.SetMemoryModel(AddressingModel.Logical, MemoryModel.GLSL450);
            }

            context.AddCapability(Capability.GroupNonUniformBallot);
            context.AddCapability(Capability.GroupNonUniformShuffle);
            context.AddCapability(Capability.GroupNonUniformVote);
            context.AddCapability(Capability.ImageBuffer);
            context.AddCapability(Capability.ImageGatherExtended);
            context.AddCapability(Capability.ImageQuery);
            context.AddCapability(Capability.SampledBuffer);

            if (parameters.HostCapabilities.SupportsShaderFloat64)
            {
                context.AddCapability(Capability.Float64);
            }

            if (parameters.Definitions.TransformFeedbackEnabled && parameters.Definitions.LastInVertexPipeline)
            {
                context.AddCapability(Capability.TransformFeedback);
            }

            if (parameters.Definitions.Stage == ShaderStage.Fragment)
            {
                if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.Layer)) ||
                    context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.PrimitiveId)))
                {
                    context.AddCapability(Capability.Geometry);
                }

                // nxnative: the sample index (PIXLD.MYINDEX) is a SampleRateShading input
                if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.SampleId)))
                {
                    context.AddCapability(Capability.SampleRateShading);
                }

                // nxnative: the barycentric coordinates (a[0x3a8], a[0x3b4]) are SPV_KHR_fragment_shader_barycentric built-ins
                if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.BaryCoord)) ||
                    context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.BaryCoordNoPersp)))
                {
                    context.AddExtension("SPV_KHR_fragment_shader_barycentric");
                    context.AddCapability(Capability.FragmentBarycentricKHR);
                }

                if (context.HostCapabilities.SupportsFragmentShaderInterlock)
                {
                    context.AddCapability(Capability.FragmentShaderPixelInterlockEXT);
                    context.AddExtension("SPV_EXT_fragment_shader_interlock");
                }
            }
            else if (parameters.Definitions.Stage == ShaderStage.Geometry)
            {
                context.AddCapability(Capability.Geometry);

                if (parameters.Definitions.GpPassthrough && context.HostCapabilities.SupportsGeometryShaderPassthrough)
                {
                    context.AddExtension("SPV_NV_geometry_shader_passthrough");
                    context.AddCapability(Capability.GeometryShaderPassthroughNV);
                }
            }
            else if (parameters.Definitions.Stage is ShaderStage.TessellationControl or
                     ShaderStage.TessellationEvaluation)
            {
                context.AddCapability(Capability.Tessellation);
            }
            else if (parameters.Definitions.Stage == ShaderStage.Vertex)
            {
                context.AddCapability(Capability.DrawParameters);
            }

            if (context.Definitions.Stage != ShaderStage.Fragment &&
                context.Definitions.Stage != ShaderStage.Geometry &&
                context.Definitions.Stage != ShaderStage.Compute &&
                (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.Layer)) ||
                context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.ViewportIndex))))
            {
                context.AddExtension("SPV_EXT_shader_viewport_index_layer");
                context.AddCapability(Capability.ShaderViewportIndexLayerEXT);
            }

            if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.ViewportMask)))
            {
                context.AddExtension("SPV_NV_viewport_array2");
                context.AddCapability(Capability.ShaderViewportMaskNV);
            }

            if ((info.HelperFunctionsMask & NeedsInvocationIdMask) != 0)
            {
                info.IoDefinitions.Add(new IoDefinition(StorageKind.Input, IoVariable.SubgroupLaneId));
            }

            Declarations.DeclareAll(context, info);

            for (int funcIndex = 0; funcIndex < info.Functions.Count; funcIndex++)
            {
                StructuredFunction function = info.Functions[funcIndex];
                SpvInstruction retType = context.GetType(function.ReturnType);

                SpvInstruction[] funcArgs = new SpvInstruction[function.InArguments.Length + function.OutArguments.Length];

                for (int argIndex = 0; argIndex < funcArgs.Length; argIndex++)
                {
                    SpvInstruction argType = context.GetType(function.GetArgumentType(argIndex));
                    SpvInstruction argPointerType = context.TypePointer(StorageClass.Function, argType);
                    funcArgs[argIndex] = argPointerType;
                }

                SpvInstruction funcType = context.TypeFunction(retType, false, funcArgs);
                SpvInstruction spvFunc = context.Function(retType, FunctionControlMask.MaskNone, funcType);

                // nxnative: helpers whose body the shader build replaces in the Metal source keep their name (dmsh_hmma16816_f16)
                if (function.Name.StartsWith("dmsh_"))
                {
                    context.Name(spvFunc, function.Name);
                }

                context.DeclareFunction(funcIndex, function, spvFunc);
            }

            for (int funcIndex = 0; funcIndex < info.Functions.Count; funcIndex++)
            {
                Generate(context, info, funcIndex);
            }

            byte[] result = context.Generate();

            lock (_poolLock)
            {
                _instructionPool.Release(instPool);
                _integerPool.Release(integerPool);
            }

            return result;
        }

        private static void Generate(CodeGenContext context, StructuredProgramInfo info, int funcIndex)
        {
            (StructuredFunction function, SpvInstruction spvFunc) = context.GetFunction(funcIndex);

            context.CurrentFunction = function;
            context.AddFunction(spvFunc);
            context.StartFunction(isMainFunction: funcIndex == 0);

            Declarations.DeclareParameters(context, function);

            context.EnterBlock(function.MainBlock);

            FindSsaLocals(context, function);

            Declarations.DeclareLocals(context, function);

            if (funcIndex == 0 && context.IndexedFragmentInputs != null)
            {
                SpvInstruction[] loaded = new SpvInstruction[context.IndexedFragmentInputs.Length];

                for (int i = 0; i < loaded.Length; i++)
                {
                    loaded[i] = context.Load(context.IndexedFragmentInputElemType, context.IndexedFragmentInputs[i]);
                }

                SpvInstruction composite = context.CompositeConstruct(context.IndexedFragmentInputArrayType, loaded);
                context.Store(context.IndexedFragmentInputArray, composite);
            }

            Generate(context, function.MainBlock);

            // Functions must always end with a return.
            if (function.MainBlock.Last is not AstOperation operation ||
                (operation.Inst != Instruction.Return && operation.Inst != Instruction.Discard))
            {
                context.Return();
            }

            context.FunctionEnd();

            if (funcIndex == 0)
            {
                context.AddEntryPoint(context.Definitions.Stage.Convert(), spvFunc, "main", context.GetMainInterface());

                if (context.Definitions.Stage == ShaderStage.TessellationControl)
                {
                    context.AddExecutionMode(spvFunc, ExecutionMode.OutputVertices, (SpvLiteralInteger)context.Definitions.ThreadsPerInputPrimitive);
                }
                else if (context.Definitions.Stage == ShaderStage.TessellationEvaluation)
                {
                    switch (context.Definitions.TessPatchType)
                    {
                        case TessPatchType.Isolines:
                            context.AddExecutionMode(spvFunc, ExecutionMode.Isolines);
                            break;
                        case TessPatchType.Triangles:
                            context.AddExecutionMode(spvFunc, ExecutionMode.Triangles);
                            break;
                        case TessPatchType.Quads:
                            context.AddExecutionMode(spvFunc, ExecutionMode.Quads);
                            break;
                    }

                    switch (context.Definitions.TessSpacing)
                    {
                        case TessSpacing.EqualSpacing:
                            context.AddExecutionMode(spvFunc, ExecutionMode.SpacingEqual);
                            break;
                        case TessSpacing.FractionalEventSpacing:
                            context.AddExecutionMode(spvFunc, ExecutionMode.SpacingFractionalEven);
                            break;
                        case TessSpacing.FractionalOddSpacing:
                            context.AddExecutionMode(spvFunc, ExecutionMode.SpacingFractionalOdd);
                            break;
                    }

                    bool tessCw = context.Definitions.TessCw;

                    if (context.TargetApi == TargetApi.Vulkan)
                    {
                        // We invert the front face on Vulkan backend, so we need to do that here as well.
                        tessCw = !tessCw;
                    }

                    if (tessCw)
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.VertexOrderCw);
                    }
                    else
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.VertexOrderCcw);
                    }
                }
                else if (context.Definitions.Stage == ShaderStage.Geometry)
                {
                    context.AddExecutionMode(spvFunc, context.Definitions.InputTopology switch
                    {
                        InputTopology.Points => ExecutionMode.InputPoints,
                        InputTopology.Lines => ExecutionMode.InputLines,
                        InputTopology.LinesAdjacency => ExecutionMode.InputLinesAdjacency,
                        InputTopology.Triangles => ExecutionMode.Triangles,
                        InputTopology.TrianglesAdjacency => ExecutionMode.InputTrianglesAdjacency,
                        _ => throw new InvalidOperationException($"Invalid input topology \"{context.Definitions.InputTopology}\"."),
                    });

                    context.AddExecutionMode(spvFunc, ExecutionMode.Invocations, (SpvLiteralInteger)context.Definitions.ThreadsPerInputPrimitive);

                    context.AddExecutionMode(spvFunc, context.Definitions.OutputTopology switch
                    {
                        OutputTopology.PointList => ExecutionMode.OutputPoints,
                        OutputTopology.LineStrip => ExecutionMode.OutputLineStrip,
                        OutputTopology.TriangleStrip => ExecutionMode.OutputTriangleStrip,
                        _ => throw new InvalidOperationException($"Invalid output topology \"{context.Definitions.OutputTopology}\"."),
                    });

                    context.AddExecutionMode(spvFunc, ExecutionMode.OutputVertices, (SpvLiteralInteger)context.Definitions.MaxOutputVertices);
                }
                else if (context.Definitions.Stage == ShaderStage.Fragment)
                {
                    context.AddExecutionMode(spvFunc, context.Definitions.OriginUpperLeft
                        ? ExecutionMode.OriginUpperLeft
                        : ExecutionMode.OriginLowerLeft);

                    if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.FragmentOutputDepth)))
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.DepthReplacing);
                    }

                    if (context.Definitions.EarlyZForce)
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.EarlyFragmentTests);
                    }

                    if ((info.HelperFunctionsMask & HelperFunctionsMask.FSI) != 0 &&
                        context.HostCapabilities.SupportsFragmentShaderInterlock)
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.PixelInterlockOrderedEXT);
                    }
                }
                else if (context.Definitions.Stage == ShaderStage.Compute)
                {
                    SpvLiteralInteger localSizeX = (SpvLiteralInteger)context.Definitions.ComputeLocalSizeX;
                    SpvLiteralInteger localSizeY = (SpvLiteralInteger)context.Definitions.ComputeLocalSizeY;
                    SpvLiteralInteger localSizeZ = (SpvLiteralInteger)context.Definitions.ComputeLocalSizeZ;

                    context.AddExecutionMode(
                        spvFunc,
                        ExecutionMode.LocalSize,
                        localSizeX,
                        localSizeY,
                        localSizeZ);
                }

                if (context.Definitions.TransformFeedbackEnabled && context.Definitions.LastInVertexPipeline)
                {
                    context.AddExecutionMode(spvFunc, ExecutionMode.Xfb);
                }
            }
        }

        private static void Generate(CodeGenContext context, AstBlock block)
        {
            AstBlockVisitor visitor = new(block);

            Dictionary<AstBlock, (SpvInstruction, SpvInstruction)> loopTargets = new();

            context.LoopTargets = loopTargets;

            visitor.BlockEntered += (sender, e) =>
            {
                AstBlock mergeBlock = e.Block.Parent;

                if (e.Block.Type == AstBlockType.If)
                {
                    AstBlock ifTrueBlock = e.Block;
                    AstBlock ifFalseBlock;

                    if (AstHelper.Next(e.Block) is AstBlock nextBlock && nextBlock.Type == AstBlockType.Else)
                    {
                        ifFalseBlock = nextBlock;
                    }
                    else
                    {
                        ifFalseBlock = mergeBlock;
                    }

                    SpvInstruction condition = context.Get(AggregateType.Bool, e.Block.Condition);

                    context.SelectionMerge(context.GetNextLabel(mergeBlock), SelectionControlMask.MaskNone);
                    context.BranchConditional(condition, context.GetNextLabel(ifTrueBlock), context.GetNextLabel(ifFalseBlock));
                }
                else if (e.Block.Type == AstBlockType.ElseIf)
                {
                    // nxnative (upstream NXNative 2f0210dba): an If's false edge goes to an Else only, so an ElseIf here would be unreachable; StructuredProgram keeps nested Else / If for SPIR-V
                    throw new InvalidOperationException("SPIR-V code generation expects nested Else/If blocks, not ElseIf.");
                }
                else if (e.Block.Type == AstBlockType.DoWhile)
                {
                    SpvInstruction continueTarget = context.Label();

                    loopTargets.Add(e.Block, (context.NewBlock(), continueTarget));

                    context.LoopMerge(context.GetNextLabel(mergeBlock), continueTarget, LoopControlMask.MaskNone);
                    context.Branch(context.GetFirstLabel(e.Block));
                }

                context.EnterBlock(e.Block);
            };

            visitor.BlockLeft += (sender, e) =>
            {
                if (e.Block.Parent != null)
                {
                    if (e.Block.Type == AstBlockType.DoWhile)
                    {
                        // This is a loop, we need to jump back to the loop header
                        // if the condition is true.
                        AstBlock mergeBlock = e.Block.Parent;

                        (SpvInstruction loopTarget, SpvInstruction continueTarget) = loopTargets[e.Block];

                        context.Branch(continueTarget);
                        context.AddLabel(continueTarget);

                        SpvInstruction condition = context.Get(AggregateType.Bool, e.Block.Condition);

                        context.BranchConditional(condition, loopTarget, context.GetNextLabel(mergeBlock));
                    }
                    else
                    {
                        // We only need a branch if the last instruction didn't
                        // already cause the program to exit or jump elsewhere.
                        bool lastIsCf = e.Block.Last is AstOperation lastOp &&
                            (lastOp.Inst == Instruction.Discard ||
                             lastOp.Inst == Instruction.LoopBreak ||
                             lastOp.Inst == Instruction.LoopContinue ||
                             lastOp.Inst == Instruction.Return);

                        if (!lastIsCf)
                        {
                            context.Branch(context.GetNextLabel(e.Block.Parent));
                        }
                    }

                    bool hasElse = AstHelper.Next(e.Block) is AstBlock nextBlock &&
                        nextBlock.Type == AstBlockType.Else;

                    // Re-enter the parent block.
                    if (e.Block.Parent != null && !hasElse)
                    {
                        context.EnterBlock(e.Block.Parent);
                    }
                }
            };

            foreach (IAstNode node in visitor.Visit())
            {
                if (node is AstAssignment assignment)
                {
                    AstOperand dest = (AstOperand)assignment.Destination;

                    if (dest.Type == OperandType.LocalVariable)
                    {
                        if (context.IsDeadLocal(dest))
                        {
                            if (ExprMayHaveSideEffects(assignment.Source))
                            {
                                context.Get(dest.VarType, assignment.Source);
                            }
                        }
                        else
                        {
                            SpvInstruction source = context.Get(dest.VarType, assignment.Source);
                            if (context.IsSsaLocal(dest))
                            {
                                context.SetSsaLocal(dest, source);
                            }
                            else
                            {
                                context.StoreLocal(dest, source);
                            }
                        }
                    }
                    else if (dest.Type == OperandType.Argument)
                    {
                        SpvInstruction source = context.Get(dest.VarType, assignment.Source);
                        context.Store(context.GetArgumentPointer(dest), source);
                    }
                    else
                    {
                        throw new NotImplementedException(dest.Type.ToString());
                    }
                }
                else if (node is AstOperation operation)
                {
                    Instructions.Generate(context, operation);
                }
            }
        }

        private sealed class LocalSsaInfo
        {
            public int DefCount;
            public int UseCount;
            public AstBlock DefBlock;
            public int FirstDefStmtIndex;
            public IAstNode DefSource;
            public bool PinnedDownstream;
            public bool PassedToCall;
            public bool AnyDefAfterTerminator;
            public bool SingleDefBlockOk = true;
            public bool AllUsesDominatedBySingleDefBlock = true;
            public bool AllUsesSameBlock = true;
        }

        private static bool ExprMayHaveSideEffects(IAstNode expr)
        {
            if (expr is AstOperation op)
            {
                Instruction baseInst = op.Inst & Instruction.Mask;
                switch (baseInst)
                {
                    case Instruction.Call:
                    case Instruction.Store:
                    case Instruction.ImageStore:
                    case Instruction.ImageAtomic:
                    case Instruction.AtomicAdd:
                    case Instruction.AtomicAnd:
                    case Instruction.AtomicCompareAndSwap:
                    case Instruction.AtomicMinS32:
                    case Instruction.AtomicMinU32:
                    case Instruction.AtomicMaxS32:
                    case Instruction.AtomicMaxU32:
                    case Instruction.AtomicOr:
                    case Instruction.AtomicSwap:
                    case Instruction.AtomicXor:
                    case Instruction.Barrier:
                    case Instruction.SubgroupBarrier:
                    case Instruction.GroupMemoryBarrier:
                    case Instruction.MemoryBarrier:
                    case Instruction.Discard:
                    case Instruction.Return:
                    case Instruction.LoopBreak:
                    case Instruction.LoopContinue:
                    case Instruction.EmitVertex:
                    case Instruction.EndPrimitive:
                    case Instruction.FSIBegin:
                    case Instruction.FSIEnd:
                        return true;
                }

                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ExprMayHaveSideEffects(op.GetSource(i)))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool BlockHasMemWriteOrCall(AstBlock block)
        {
            foreach (IAstNode node in block)
            {
                if (node is AstBlock child)
                {
                    if ((child.Condition != null && ExprHasMemWriteOrCall(child.Condition)) ||
                        BlockHasMemWriteOrCall(child))
                    {
                        return true;
                    }
                }
                else if (node is AstAssignment asg)
                {
                    if (ExprHasMemWriteOrCall(asg.Source))
                    {
                        return true;
                    }
                }
                else if (node is AstOperation op)
                {
                    if (ExprHasMemWriteOrCall(op))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool ExprHasMemWriteOrCall(IAstNode expr)
        {
            if (expr is AstOperation op)
            {
                Instruction baseInst = op.Inst & Instruction.Mask;
                switch (baseInst)
                {
                    case Instruction.Call:
                    case Instruction.Store:
                    case Instruction.ImageStore:
                    case Instruction.ImageAtomic:
                    case Instruction.AtomicAdd:
                    case Instruction.AtomicAnd:
                    case Instruction.AtomicCompareAndSwap:
                    case Instruction.AtomicMinS32:
                    case Instruction.AtomicMinU32:
                    case Instruction.AtomicMaxS32:
                    case Instruction.AtomicMaxU32:
                    case Instruction.AtomicOr:
                    case Instruction.AtomicSwap:
                    case Instruction.AtomicXor:
                    case Instruction.Barrier:
                    case Instruction.SubgroupBarrier:
                    case Instruction.GroupMemoryBarrier:
                    case Instruction.MemoryBarrier:
                    case Instruction.FSIBegin:
                    case Instruction.FSIEnd:
                        return true;
                }

                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ExprHasMemWriteOrCall(op.GetSource(i)))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool ExprReadsMutableMemory(IAstNode expr, bool hasMemWriteOrCall)
        {
            if (expr is AstOperation op)
            {
                Instruction baseInst = op.Inst & Instruction.Mask;
                if (baseInst == Instruction.Load)
                {
                    switch (op.StorageKind)
                    {
                        case StorageKind.LocalMemory:
                        case StorageKind.SharedMemory:
                        case StorageKind.SharedMemory8:
                        case StorageKind.SharedMemory16:
                        case StorageKind.Output:
                        case StorageKind.OutputPerPatch:
                            return true;
                        case StorageKind.StorageBuffer:
                        case StorageKind.GlobalMemory:
                        case StorageKind.GlobalMemoryS8:
                        case StorageKind.GlobalMemoryS16:
                        case StorageKind.GlobalMemoryU8:
                        case StorageKind.GlobalMemoryU16:
                        case StorageKind.GlobalMemoryVector:
                            if (hasMemWriteOrCall)
                            {
                                return true;
                            }
                            break;
                    }
                }
                else if (baseInst == Instruction.ImageLoad && hasMemWriteOrCall)
                {
                    return true;
                }

                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ExprReadsMutableMemory(op.GetSource(i), hasMemWriteOrCall))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool BlockReadsFragCoordZ(AstBlock block)
        {
            foreach (IAstNode node in block)
            {
                if (node is AstBlock child)
                {
                    if (child.Condition != null && ExprReadsFragCoordZ(child.Condition))
                    {
                        return true;
                    }

                    if (BlockReadsFragCoordZ(child))
                    {
                        return true;
                    }
                }
                else if (node is AstAssignment asg)
                {
                    if (ExprReadsFragCoordZ(asg.Source))
                    {
                        return true;
                    }
                }
                else if (node is AstOperation op)
                {
                    if (ExprReadsFragCoordZ(op))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool ExprReadsFragCoordZ(IAstNode expr)
        {
            if (expr is AstOperation op)
            {
                if ((op.Inst & Instruction.Mask) == Instruction.Load &&
                    op.StorageKind == StorageKind.Input &&
                    op.SourcesCount >= 1 &&
                    op.GetSource(0) is AstOperand varId &&
                    varId.Type == OperandType.Constant &&
                    (IoVariable)varId.Value == IoVariable.FragmentCoord)
                {
                    if (op.SourcesCount == 1)
                    {
                        return true;
                    }

                    if (op.GetSource(1) is not AstOperand comp ||
                        comp.Type != OperandType.Constant ||
                        comp.Value == 2)
                    {
                        return true;
                    }
                }

                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ExprReadsFragCoordZ(op.GetSource(i)))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool ContainsInstruction(AstBlock block, Instruction inst, bool recursive)
        {
            foreach (IAstNode node in block)
            {
                if (node is AstBlock child)
                {
                    if (recursive && ContainsInstruction(child, inst, recursive: true))
                    {
                        return true;
                    }
                }
                else if (node is AstAssignment asg)
                {
                    if (ExprContainsInstruction(asg.Source, inst))
                    {
                        return true;
                    }
                }
                else if (node is AstOperation op)
                {
                    if (ExprContainsInstruction(op, inst))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool ExprContainsInstruction(IAstNode expr, Instruction inst)
        {
            if (expr is AstOperation op)
            {
                if ((op.Inst & Instruction.Mask) == inst)
                {
                    return true;
                }

                for (int i = 0; i < op.SourcesCount; i++)
                {
                    if (ExprContainsInstruction(op.GetSource(i), inst))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool IsFp32Compare(Instruction inst)
        {
            if (!inst.HasFlag(Instruction.FP32))
            {
                return false;
            }

            return (inst & Instruction.Mask) is Instruction.CompareEqual or
                Instruction.CompareNotEqual or
                Instruction.CompareLess or
                Instruction.CompareLessOrEqual or
                Instruction.CompareGreater or
                Instruction.CompareGreaterOrEqual;
        }

        private static void FindSsaLocals(CodeGenContext context, StructuredFunction function)
        {
            if (function.Locals.Count == 0)
            {
                return;
            }

            bool isMainFragment = context.IsMainFunction && context.Definitions.Stage == ShaderStage.Fragment;
            bool fragHasZSnapCandidate = isMainFragment &&
                context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Input, IoVariable.FragmentCoord)) &&
                BlockReadsFragCoordZ(function.MainBlock) &&
                (ContainsInstruction(function.MainBlock, Instruction.TextureSample, recursive: true) ||
                 ContainsInstruction(function.MainBlock, Instruction.ImageLoad, recursive: true));
            bool fragHasDiscard = isMainFragment &&
                ContainsInstruction(function.MainBlock, Instruction.Discard, recursive: true);
            bool funcHasMemWriteOrCall = BlockHasMemWriteOrCall(function.MainBlock);

            int vertexOutputBinding = -1;
            if (context.IsMainFunction)
            {
                foreach ((int binding, BufferDefinition buf) in context.Properties.StorageBuffers)
                {
                    if (buf.Name == "vertex_output")
                    {
                        vertexOutputBinding = binding;
                        break;
                    }
                }
            }

            HashSet<AstOperand> zTainted = null;
            if (fragHasZSnapCandidate)
            {
                zTainted = new HashSet<AstOperand>();

                bool ExprTouchesZ(IAstNode expr)
                {
                    if (expr is AstOperand operand)
                    {
                        return operand.Type == OperandType.LocalVariable && zTainted.Contains(operand);
                    }

                    if (expr is AstOperation op)
                    {
                        if ((op.Inst & Instruction.Mask) == Instruction.Load &&
                            op.StorageKind == StorageKind.Input &&
                            op.SourcesCount >= 1 &&
                            op.GetSource(0) is AstOperand varId &&
                            varId.Type == OperandType.Constant &&
                            (IoVariable)varId.Value == IoVariable.FragmentCoord &&
                            (op.SourcesCount == 1 ||
                             op.GetSource(1) is not AstOperand comp ||
                             comp.Type != OperandType.Constant ||
                             comp.Value == 2))
                        {
                            return true;
                        }

                        for (int i = 0; i < op.SourcesCount; i++)
                        {
                            if (ExprTouchesZ(op.GetSource(i)))
                            {
                                return true;
                            }
                        }
                    }

                    return false;
                }

                bool PropagateZ(AstBlock blk)
                {
                    bool changed = false;
                    foreach (IAstNode n in blk)
                    {
                        if (n is AstBlock child)
                        {
                            if (PropagateZ(child))
                            {
                                changed = true;
                            }
                        }
                        else if (n is AstAssignment asg &&
                            asg.Destination is AstOperand d &&
                            d.Type == OperandType.LocalVariable &&
                            !zTainted.Contains(d) &&
                            ExprTouchesZ(asg.Source))
                        {
                            zTainted.Add(d);
                            changed = true;
                        }
                    }

                    return changed;
                }

                while (PropagateZ(function.MainBlock))
                {
                }
            }

            bool ExprUsesZTaint(IAstNode expr)
            {
                if (zTainted == null)
                {
                    return false;
                }

                if (expr is AstOperand operand)
                {
                    return operand.Type == OperandType.LocalVariable && zTainted.Contains(operand);
                }

                if (expr is AstOperation op)
                {
                    if ((op.Inst & Instruction.Mask) == Instruction.Load &&
                        op.StorageKind == StorageKind.Input &&
                        op.SourcesCount >= 1 &&
                        op.GetSource(0) is AstOperand varId &&
                        varId.Type == OperandType.Constant &&
                        (IoVariable)varId.Value == IoVariable.FragmentCoord &&
                        (op.SourcesCount == 1 ||
                         op.GetSource(1) is not AstOperand comp ||
                         comp.Type != OperandType.Constant ||
                         comp.Value == 2))
                    {
                        return true;
                    }

                    for (int i = 0; i < op.SourcesCount; i++)
                    {
                        if (ExprUsesZTaint(op.GetSource(i)))
                        {
                            return true;
                        }
                    }
                }

                return false;
            }

            Dictionary<AstOperand, LocalSsaInfo> infos = new(function.Locals.Count);
            foreach (AstOperand local in function.Locals)
            {
                infos[local] = new LocalSsaInfo
                {
                    PinnedDownstream = local.AddressTaken,
                };
            }

            void PinOperand(IAstNode node)
            {
                if (node is AstOperand op &&
                    op.Type == OperandType.LocalVariable &&
                    infos.TryGetValue(op, out LocalSsaInfo info))
                {
                    info.PinnedDownstream = true;
                }
            }

            bool IsTexOrImgResult(IAstNode node)
            {
                if (node is AstOperation op)
                {
                    Instruction b = op.Inst & Instruction.Mask;
                    return b is Instruction.TextureSample or Instruction.ImageLoad;
                }

                if (node is AstOperand operand &&
                    operand.Type == OperandType.LocalVariable &&
                    infos.TryGetValue(operand, out LocalSsaInfo info) &&
                    info.DefSource is AstOperation defOp)
                {
                    Instruction b = defOp.Inst & Instruction.Mask;
                    return b is Instruction.TextureSample or Instruction.ImageLoad;
                }

                return false;
            }

            void PinCondTree(IAstNode node, int depth)
            {
                if (depth > 4)
                {
                    return;
                }

                if (node is AstOperand op &&
                    op.Type == OperandType.LocalVariable &&
                    infos.TryGetValue(op, out LocalSsaInfo info))
                {
                    info.PinnedDownstream = true;
                    if (info.DefSource is AstOperation defOp &&
                        (defOp.Inst & Instruction.Mask) is Instruction.LogicalNot or Instruction.LogicalAnd)
                    {
                        for (int i = 0; i < defOp.SourcesCount; i++)
                        {
                            PinCondTree(defOp.GetSource(i), depth + 1);
                        }
                    }
                }
                else if (node is AstOperation astOp &&
                    (astOp.Inst & Instruction.Mask) is Instruction.LogicalNot or Instruction.LogicalAnd)
                {
                    for (int i = 0; i < astOp.SourcesCount; i++)
                    {
                        PinCondTree(astOp.GetSource(i), depth + 1);
                    }
                }
            }

            void PinTexCoordChain(IAstNode node, int depth)
            {
                if (depth > 3)
                {
                    return;
                }

                if (node is AstOperand op &&
                    op.Type == OperandType.LocalVariable &&
                    infos.TryGetValue(op, out LocalSsaInfo info))
                {
                    info.PinnedDownstream = true;
                    if (info.DefSource is AstOperation defOp &&
                        (defOp.Inst & Instruction.Mask) is Instruction.Divide or Instruction.Multiply or Instruction.FusedMultiplyAdd)
                    {
                        for (int i = 0; i < defOp.SourcesCount; i++)
                        {
                            PinTexCoordChain(defOp.GetSource(i), depth + 1);
                        }
                    }
                }
            }

            Dictionary<AstBlock, (AstBlock Parent, int StmtIndex)> parentMap = new();

            void MarkRead(AstOperand operand, AstBlock curBlock, int curStmtIndex, Dictionary<AstOperand, int> blockFirstDef, bool forcePin, bool isCallArg)
            {
                if (operand.Type != OperandType.LocalVariable || !infos.TryGetValue(operand, out LocalSsaInfo info))
                {
                    return;
                }

                info.UseCount++;

                if (isCallArg)
                {
                    info.PassedToCall = true;
                    info.PinnedDownstream = true;
                    return;
                }

                if (forcePin)
                {
                    info.AllUsesDominatedBySingleDefBlock = false;
                    info.AllUsesSameBlock = false;
                    return;
                }

                if (!blockFirstDef.TryGetValue(operand, out int sameBlockFirstDef) || sameBlockFirstDef >= curStmtIndex)
                {
                    info.AllUsesSameBlock = false;
                }

                if (info.AllUsesDominatedBySingleDefBlock)
                {
                    if (info.DefCount == 0 || !info.SingleDefBlockOk)
                    {
                        info.AllUsesDominatedBySingleDefBlock = false;
                    }
                    else
                    {
                        AstBlock b = curBlock;
                        int s = curStmtIndex;
                        while (b != null && b != info.DefBlock)
                        {
                            if (!parentMap.TryGetValue(b, out (AstBlock Parent, int StmtIndex) parentInfo))
                            {
                                b = null;
                                break;
                            }

                            b = parentInfo.Parent;
                            s = parentInfo.StmtIndex;
                        }

                        if (b != info.DefBlock || info.FirstDefStmtIndex >= s)
                        {
                            info.AllUsesDominatedBySingleDefBlock = false;
                        }
                    }
                }
            }

            void WalkExpr(IAstNode expr, AstBlock curBlock, int curStmtIndex, Dictionary<AstOperand, int> blockFirstDef, bool forcePin)
            {
                if (expr is AstOperation op)
                {
                    Instruction baseInst = op.Inst & Instruction.Mask;

                    if (baseInst == Instruction.Call)
                    {
                        for (int i = 1; i < op.SourcesCount; i++)
                        {
                            if (op.GetSource(i) is AstOperand argOp)
                            {
                                MarkRead(argOp, curBlock, curStmtIndex, blockFirstDef, forcePin: true, isCallArg: true);
                            }
                            else
                            {
                                WalkExpr(op.GetSource(i), curBlock, curStmtIndex, blockFirstDef, forcePin: true);
                            }
                        }

                        return;
                    }

                    if (isMainFragment)
                    {
                        if (baseInst == Instruction.TextureSample &&
                            op is AstTextureOperation texOp &&
                            (texOp.Type & SamplerType.Mask) == SamplerType.Texture2D &&
                            (texOp.Type & (SamplerType.Array | SamplerType.Multisample | SamplerType.Shadow)) == 0 &&
                            (texOp.Flags & (TextureFlags.Gather | TextureFlags.IntCoords | TextureFlags.Derivatives | TextureFlags.LodBias | TextureFlags.LodLevel | TextureFlags.Offset | TextureFlags.Offsets)) == 0)
                        {
                            for (int i = 0; i < op.SourcesCount; i++)
                            {
                                PinTexCoordChain(op.GetSource(i), 0);
                            }
                        }
                        else if (baseInst == Instruction.Divide)
                        {
                            if (op.SourcesCount > 1)
                            {
                                PinOperand(op.GetSource(1));
                            }
                        }
                        else if (fragHasDiscard && baseInst == Instruction.Store && op.StorageKind == StorageKind.Output)
                        {
                            if (op.SourcesCount > 0)
                            {
                                PinOperand(op.GetSource(op.SourcesCount - 1));
                            }
                        }
                        else if (fragHasZSnapCandidate && IsFp32Compare(op.Inst) && ExprUsesZTaint(op))
                        {
                            for (int i = 0; i < op.SourcesCount; i++)
                            {
                                PinOperand(op.GetSource(i));
                            }
                        }
                    }

                    for (int i = 0; i < op.SourcesCount; i++)
                    {
                        WalkExpr(op.GetSource(i), curBlock, curStmtIndex, blockFirstDef, forcePin);
                    }
                }
                else if (expr is AstOperand operand)
                {
                    MarkRead(operand, curBlock, curStmtIndex, blockFirstDef, forcePin, isCallArg: false);
                }
            }

            (bool Terminated, HashSet<AstOperand> Written) WalkBlock(AstBlock block, AstBlock parentBlock, int parentStmtIndex, bool unreachable)
            {
                if (parentBlock != null)
                {
                    parentMap[block] = (parentBlock, parentStmtIndex);
                }

                // Preserve exact temp layout inside AtomicCompareAndSwap loops for downstream float_add_msl.
                bool pinAllDefsInBlock = block.Type == AstBlockType.DoWhile &&
                    ContainsInstruction(block, Instruction.AtomicCompareAndSwap, recursive: false);

                Dictionary<AstOperand, int> blockFirstDef = new();
                HashSet<AstOperand> writtenHere = new();

                int stmtIndex = 0;
                bool seenTerminator = unreachable;
                bool prevIfTerminated = false;

                foreach (IAstNode node in block)
                {
                    if (node is AstBlock childBlock)
                    {
                        if (childBlock.Type == AstBlockType.If && childBlock.Condition != null)
                        {
                            if (fragHasDiscard)
                            {
                                PinCondTree(childBlock.Condition, 0);
                            }

                            WalkExpr(childBlock.Condition, block, stmtIndex, blockFirstDef, forcePin: seenTerminator);
                        }

                        (bool childTerminated, HashSet<AstOperand> childWritten) = WalkBlock(childBlock, block, stmtIndex, seenTerminator);

                        foreach (AstOperand cw in childWritten)
                        {
                            blockFirstDef.Remove(cw);
                            writtenHere.Add(cw);
                        }

                        if (childBlock.Type == AstBlockType.If)
                        {
                            prevIfTerminated = childTerminated;
                        }
                        else if (childBlock.Type == AstBlockType.Else)
                        {
                            if (prevIfTerminated && childTerminated)
                            {
                                seenTerminator = true;
                            }

                            prevIfTerminated = false;
                        }
                        else
                        {
                            prevIfTerminated = false;
                        }

                        if (childBlock.Type == AstBlockType.DoWhile && childBlock.Condition != null)
                        {
                            WalkExpr(childBlock.Condition, block, stmtIndex, blockFirstDef, forcePin: true);
                        }
                    }
                    else if (node is AstAssignment assignment)
                    {
                        prevIfTerminated = false;
                        WalkExpr(assignment.Source, block, stmtIndex, blockFirstDef, forcePin: seenTerminator);

                        if (assignment.Destination is AstOperand dest &&
                            dest.Type == OperandType.LocalVariable &&
                            infos.TryGetValue(dest, out LocalSsaInfo info))
                        {
                            info.DefCount++;
                            info.DefSource = assignment.Source;
                            writtenHere.Add(dest);

                            if (seenTerminator)
                            {
                                info.AnyDefAfterTerminator = true;
                                info.SingleDefBlockOk = false;
                            }
                            else if (pinAllDefsInBlock)
                            {
                                info.PinnedDownstream = true;
                                info.SingleDefBlockOk = false;
                            }
                            else
                            {
                                if (!blockFirstDef.ContainsKey(dest))
                                {
                                    blockFirstDef[dest] = stmtIndex;
                                }

                                if (info.DefCount == 1)
                                {
                                    info.DefBlock = block;
                                    info.FirstDefStmtIndex = stmtIndex;
                                }
                                else if (info.DefBlock != block)
                                {
                                    info.SingleDefBlockOk = false;
                                }
                            }

                            if (!info.PinnedDownstream && ExprReadsMutableMemory(assignment.Source, funcHasMemWriteOrCall))
                            {
                                // Keep mutable-memory loads materialized at their assignment site: spirv-cross can
                                // inline single-use OpLoad expressions from Private/Workgroup/Storage/Image memory
                                // past intervening OpFunctionCall/OpStore/barriers (e.g. GlobalMemoryVector 128-bit
                                // raw loads overwriting the shared LocalMemory return array _82[0..2]).
                                info.PinnedDownstream = true;
                            }

                            if (!info.PinnedDownstream && assignment.Source is AstOperation srcOp)
                            {
                                Instruction srcInst = srcOp.Inst & Instruction.Mask;

                                if (vertexOutputBinding >= 0 &&
                                    srcInst == Instruction.Load &&
                                    srcOp.StorageKind == StorageKind.StorageBuffer &&
                                    srcOp.SourcesCount > 0 &&
                                    srcOp.GetSource(0) is AstOperand sbIdx &&
                                    sbIdx.Type == OperandType.Constant &&
                                    sbIdx.Value == vertexOutputBinding)
                                {
                                    // Preserve vertex_output capture loads in place for downstream dmsh_geometry.lean.
                                    info.PinnedDownstream = true;
                                }
                                else if (isMainFragment)
                                {
                                    // Preserve named fragment input reads (dmsh_fetch.fold, frag_z_snap) and division results (_screen_uv_vars).
                                    if ((srcInst == Instruction.Load && srcOp.StorageKind == StorageKind.Input) ||
                                        srcInst == Instruction.Divide)
                                    {
                                        info.PinnedDownstream = true;
                                    }
                                    else if (fragHasZSnapCandidate &&
                                        (srcInst is Instruction.TextureSample or Instruction.ImageLoad ||
                                         (srcInst == Instruction.VectorExtract && srcOp.SourcesCount > 0 && IsTexOrImgResult(srcOp.GetSource(0))) ||
                                         (IsFp32Compare(srcOp.Inst) && ExprUsesZTaint(srcOp))))
                                    {
                                        info.PinnedDownstream = true;
                                    }
                                }
                            }
                        }
                    }
                    else if (node is AstOperation operation)
                    {
                        prevIfTerminated = false;
                        WalkExpr(operation, block, stmtIndex, blockFirstDef, forcePin: seenTerminator);

                        if (operation.Inst is Instruction.Discard or
                            Instruction.Return or
                            Instruction.LoopBreak or
                            Instruction.LoopContinue)
                        {
                            seenTerminator = true;
                        }
                    }
                    else
                    {
                        prevIfTerminated = false;
                    }

                    stmtIndex++;
                }

                return (seenTerminator, writtenHere);
            }

            WalkBlock(function.MainBlock, parentBlock: null, parentStmtIndex: 0, unreachable: false);

            foreach ((AstOperand local, LocalSsaInfo info) in infos)
            {
                if (info.UseCount == 0 && !local.AddressTaken && !info.PassedToCall && !info.PinnedDownstream)
                {
                    context.MarkDeadLocal(local);
                }
                else if (!info.PinnedDownstream && !local.AddressTaken && !info.PassedToCall && !info.AnyDefAfterTerminator)
                {
                    bool singleBlockSsa = info.DefCount >= 1 && info.SingleDefBlockOk && info.AllUsesDominatedBySingleDefBlock;
                    bool blockLocalSsa = info.DefCount >= 1 && info.AllUsesSameBlock;

                    if (singleBlockSsa || blockLocalSsa)
                    {
                        context.MarkSsaLocal(local);
                    }
                }
                else if (info.PinnedDownstream)
                {
                    context.MarkNoForwardLocal(local);
                }
            }
        }
    }
}

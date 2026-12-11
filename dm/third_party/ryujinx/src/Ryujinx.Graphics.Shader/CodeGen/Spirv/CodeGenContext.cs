using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using Ryujinx.Graphics.Shader.StructuredIr;
using Ryujinx.Graphics.Shader.Translation;
using Spv.Generator;
using System;
using System.Collections.Generic;
using Instruction = Spv.Generator.Instruction;

namespace Ryujinx.Graphics.Shader.CodeGen.Spirv
{
    using IrOperandType = IntermediateRepresentation.OperandType;

    partial class CodeGenContext : Module
    {
        private const uint SpirvVersionMajor = 1;
        private const uint SpirvVersionMinor = 3;
        private const uint SpirvVersionRevision = 0;
        private const uint SpirvVersionPacked = (SpirvVersionMajor << 16) | (SpirvVersionMinor << 8) | SpirvVersionRevision;

        public StructuredProgramInfo Info { get; }

        public AttributeUsage AttributeUsage { get; }
        public ShaderDefinitions Definitions { get; }
        public ShaderProperties Properties { get; }
        public HostCapabilities HostCapabilities { get; }
        public ILogger Logger { get; }
        public TargetApi TargetApi { get; }

        public Dictionary<int, Instruction> ConstantBuffers { get; } = new();
        public Dictionary<int, Instruction> StorageBuffers { get; } = new();

        public Dictionary<int, Instruction> LocalMemories { get; } = new();
        public Dictionary<int, Instruction> SharedMemories { get; } = new();

        public Dictionary<SetBindingPair, SamplerType> SamplersTypes { get; } = new();
        public Dictionary<SetBindingPair, SamplerDeclaration> Samplers { get; } = new();
        public Dictionary<SetBindingPair, ImageDeclaration> Images { get; } = new();

        public Dictionary<IoDefinition, Instruction> Inputs { get; } = new();
        public Dictionary<IoDefinition, Instruction> Outputs { get; } = new();
        public Dictionary<IoDefinition, Instruction> InputsPerPatch { get; } = new();
        public Dictionary<IoDefinition, Instruction> OutputsPerPatch { get; } = new();

        // nxnative: indexed fragment inputs with mixed per-location interpolation modes are split into
        // individually decorated Input vec4 variables and gathered into a Private array at main entry
        public Instruction[] IndexedFragmentInputs { get; set; }
        public Instruction IndexedFragmentInputArray { get; set; }
        public Instruction IndexedFragmentInputElemType { get; set; }
        public Instruction IndexedFragmentInputArrayType { get; set; }

        public StructuredFunction CurrentFunction { get; set; }
        private readonly Dictionary<AstOperand, Instruction> _locals = new();
        private readonly HashSet<AstOperand> _ssaLocals = new();
        private readonly HashSet<AstOperand> _deadLocals = new();
        private readonly HashSet<AstOperand> _noForwardLocals = new();
        private readonly Dictionary<AstOperand, Instruction> _ssaValues = new();
        private readonly Dictionary<AstOperand, Instruction> _blockLocalCache = new();
        private readonly Dictionary<(uint BaseId, AggregateType VarType, byte Count, uint I0, uint I1, uint I2), Instruction> _blockRoAccessChainCache = new();
        private readonly Dictionary<uint, (AggregateType SrcType, Instruction SrcVal)> _bitcastOrigin = new();
        private readonly Dictionary<(uint ValId, AggregateType DstType), Instruction> _blockBitcastCache = new();
        private readonly Dictionary<int, Instruction> _funcArgs = new();
        private readonly Dictionary<int, (StructuredFunction, Instruction)> _functions = new();

        private class BlockState
        {
            private int _entryCount;
            private readonly List<Instruction> _labels = [];

            public Instruction GetNextLabel(CodeGenContext context)
            {
                return GetLabel(context, _entryCount);
            }

            public Instruction GetNextLabelAutoIncrement(CodeGenContext context)
            {
                return GetLabel(context, _entryCount++);
            }

            public Instruction GetLabel(CodeGenContext context, int index)
            {
                while (index >= _labels.Count)
                {
                    _labels.Add(context.Label());
                }

                return _labels[index];
            }
        }

        private readonly Dictionary<AstBlock, BlockState> _labels = new();

        public Dictionary<AstBlock, (Instruction, Instruction)> LoopTargets { get; set; }

        public AstBlock CurrentBlock { get; private set; }

        public SpirvDelegates Delegates { get; }

        public bool IsMainFunction { get; private set; }
        public bool MayHaveReturned { get; set; }
        public bool WasNonUniformAccessDeclared { get; set; }

        public CodeGenContext(
            StructuredProgramInfo info,
            CodeGenParameters parameters,
            GeneratorPool<Instruction> instPool,
            GeneratorPool<LiteralInteger> integerPool) : base(SpirvVersionPacked, instPool, integerPool)
        {
            WasNonUniformAccessDeclared = false;

            Info = info;
            AttributeUsage = parameters.AttributeUsage;
            Definitions = parameters.Definitions;
            Properties = parameters.Properties;
            HostCapabilities = parameters.HostCapabilities;
            Logger = parameters.Logger;
            TargetApi = parameters.TargetApi;

            Delegates = new SpirvDelegates(this);
        }

        public void StartFunction(bool isMainFunction)
        {
            IsMainFunction = isMainFunction;
            MayHaveReturned = false;
            _locals.Clear();
            _ssaLocals.Clear();
            _deadLocals.Clear();
            _noForwardLocals.Clear();
            _ssaValues.Clear();
            _blockLocalCache.Clear();
            _blockRoAccessChainCache.Clear();
            _bitcastOrigin.Clear();
            _blockBitcastCache.Clear();
            _funcArgs.Clear();
        }

        public new void AddLabel(Instruction label)
        {
            _blockLocalCache.Clear();
            _blockRoAccessChainCache.Clear();
            _blockBitcastCache.Clear();
            base.AddLabel(label);
        }

        public void ClearBlockLocalCache()
        {
            _blockLocalCache.Clear();
            _blockRoAccessChainCache.Clear();
            _blockBitcastCache.Clear();
        }

        public Instruction GetOrAddRoAccessChain(
            Spv.Specification.StorageClass storageClass,
            AggregateType varType,
            Instruction baseObj,
            Instruction e0)
        {
            if (baseObj != null && e0 != null &&
                baseObj.Id != Instruction.InvalidId && e0.Id != Instruction.InvalidId)
            {
                var key = (baseObj.Id, varType, (byte)1, e0.Id, 0u, 0u);
                if (_blockRoAccessChainCache.TryGetValue(key, out Instruction cached))
                {
                    return cached;
                }

                Instruction ptr = AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0);
                if (ptr.Id != Instruction.InvalidId)
                {
                    _blockRoAccessChainCache[key] = ptr;
                }

                return ptr;
            }

            return AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0);
        }

        public Instruction GetOrAddRoAccessChain(
            Spv.Specification.StorageClass storageClass,
            AggregateType varType,
            Instruction baseObj,
            Instruction e0,
            Instruction e1)
        {
            if (baseObj != null && e0 != null && e1 != null &&
                baseObj.Id != Instruction.InvalidId && e0.Id != Instruction.InvalidId && e1.Id != Instruction.InvalidId)
            {
                var key = (baseObj.Id, varType, (byte)2, e0.Id, e1.Id, 0u);
                if (_blockRoAccessChainCache.TryGetValue(key, out Instruction cached))
                {
                    return cached;
                }

                Instruction ptr = AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0, e1);
                if (ptr.Id != Instruction.InvalidId)
                {
                    _blockRoAccessChainCache[key] = ptr;
                }

                return ptr;
            }

            return AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0, e1);
        }

        public Instruction GetOrAddRoAccessChain(
            Spv.Specification.StorageClass storageClass,
            AggregateType varType,
            Instruction baseObj,
            Instruction e0,
            Instruction e1,
            Instruction e2)
        {
            if (baseObj != null && e0 != null && e1 != null && e2 != null &&
                baseObj.Id != Instruction.InvalidId && e0.Id != Instruction.InvalidId && e1.Id != Instruction.InvalidId && e2.Id != Instruction.InvalidId)
            {
                var key = (baseObj.Id, varType, (byte)3, e0.Id, e1.Id, e2.Id);
                if (_blockRoAccessChainCache.TryGetValue(key, out Instruction cached))
                {
                    return cached;
                }

                Instruction ptr = AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0, e1, e2);
                if (ptr.Id != Instruction.InvalidId)
                {
                    _blockRoAccessChainCache[key] = ptr;
                }

                return ptr;
            }

            return AccessChain(TypePointer(storageClass, GetType(varType)), baseObj, e0, e1, e2);
        }

        public void EnterBlock(AstBlock block)
        {
            CurrentBlock = block;
            AddLabel(GetBlockStateLazy(block).GetNextLabelAutoIncrement(this));
        }

        public Instruction GetFirstLabel(AstBlock block)
        {
            return GetBlockStateLazy(block).GetLabel(this, 0);
        }

        public Instruction GetNextLabel(AstBlock block)
        {
            return GetBlockStateLazy(block).GetNextLabel(this);
        }

        private BlockState GetBlockStateLazy(AstBlock block)
        {
            if (!_labels.TryGetValue(block, out BlockState blockState))
            {
                blockState = new BlockState();

                _labels.Add(block, blockState);
            }

            return blockState;
        }

        public Instruction NewBlock()
        {
            Instruction label = Label();
            Branch(label);
            AddLabel(label);
            return label;
        }

        public Instruction[] GetMainInterface()
        {
            List<Instruction> mainInterface = [];

            foreach (Instruction input in Inputs.Values)
            {
                if (input != IndexedFragmentInputArray)
                {
                    mainInterface.Add(input);
                }
            }

            if (IndexedFragmentInputs != null)
            {
                mainInterface.AddRange(IndexedFragmentInputs);
            }

            mainInterface.AddRange(Outputs.Values);
            mainInterface.AddRange(InputsPerPatch.Values);
            mainInterface.AddRange(OutputsPerPatch.Values);

            return mainInterface.ToArray();
        }

        public void DeclareLocal(AstOperand local, Instruction spvLocal)
        {
            _locals.Add(local, spvLocal);
        }

        public void MarkSsaLocal(AstOperand local)
        {
            _ssaLocals.Add(local);
        }

        public bool IsSsaLocal(AstOperand local)
        {
            return _ssaLocals.Contains(local);
        }

        public void MarkDeadLocal(AstOperand local)
        {
            _deadLocals.Add(local);
        }

        public bool IsDeadLocal(AstOperand local)
        {
            return _deadLocals.Contains(local);
        }

        public void MarkNoForwardLocal(AstOperand local)
        {
            _noForwardLocals.Add(local);
        }

        public void SetSsaLocal(AstOperand local, Instruction value)
        {
            _ssaValues[local] = value;
        }

        public void StoreLocal(AstOperand local, Instruction value)
        {
            Store(GetLocalPointer(local), value);

            if (!local.AddressTaken && !_noForwardLocals.Contains(local))
            {
                _blockLocalCache[local] = value;
            }
        }

        public void DeclareArgument(int argIndex, Instruction spvLocal)
        {
            _funcArgs.Add(argIndex, spvLocal);
        }

        public void DeclareFunction(int funcIndex, StructuredFunction function, Instruction spvFunc)
        {
            _functions.Add(funcIndex, (function, spvFunc));
        }

        public Instruction GetFP32(IAstNode node)
        {
            return Get(AggregateType.FP32, node);
        }

        public Instruction GetFP64(IAstNode node)
        {
            return Get(AggregateType.FP64, node);
        }

        public Instruction GetS32(IAstNode node)
        {
            return Get(AggregateType.S32, node);
        }

        public Instruction GetU32(IAstNode node)
        {
            return Get(AggregateType.U32, node);
        }

        public Instruction Get(AggregateType type, IAstNode node)
        {
            if (node is AstOperation operation)
            {
                OperationResult opResult = Instructions.Generate(this, operation);
                return BitcastIfNeeded(type, opResult.Type, opResult.Value);
            }
            else if (node is AstOperand operand)
            {
                return operand.Type switch
                {
                    IrOperandType.Argument => GetArgument(type, operand),
                    IrOperandType.Constant => GetConstant(type, operand),
                    IrOperandType.LocalVariable => GetLocal(type, operand),
                    IrOperandType.Undefined => GetUndefined(type),
                    _ => throw new ArgumentException($"Invalid operand type \"{operand.Type}\"."),
                };
            }

            throw new NotImplementedException(node.GetType().Name);
        }

        public Instruction GetWithType(IAstNode node, out AggregateType type)
        {
            if (node is AstOperation operation)
            {
                OperationResult opResult = Instructions.Generate(this, operation);
                type = opResult.Type;
                return opResult.Value;
            }
            else if (node is AstOperand operand)
            {
                switch (operand.Type)
                {
                    case IrOperandType.LocalVariable:
                        type = operand.VarType;
                        return GetLocal(type, operand);
                    default:
                        throw new ArgumentException($"Invalid operand type \"{operand.Type}\".");
                }
            }

            throw new NotImplementedException(node.GetType().Name);
        }

        private Instruction GetUndefined(AggregateType type)
        {
            return type switch
            {
                AggregateType.Bool => ConstantFalse(TypeBool()),
                AggregateType.FP32 => Constant(TypeFP32(), 0f),
                AggregateType.FP64 => Constant(TypeFP64(), 0d),
                _ => Constant(GetType(type), 0),
            };
        }

        public Instruction GetConstant(AggregateType type, AstOperand operand)
        {
            return type switch
            {
                AggregateType.Bool => operand.Value != 0 ? ConstantTrue(TypeBool()) : ConstantFalse(TypeBool()),
                AggregateType.FP32 => Constant(TypeFP32(), BitConverter.Int32BitsToSingle(operand.Value)),
                AggregateType.FP64 => Constant(TypeFP64(), (double)BitConverter.Int32BitsToSingle(operand.Value)),
                AggregateType.S32 => Constant(TypeS32(), operand.Value),
                AggregateType.U32 => Constant(TypeU32(), (uint)operand.Value),
                _ => throw new ArgumentException($"Invalid type \"{type}\"."),
            };
        }

        public Instruction GetLocalPointer(AstOperand local)
        {
            return _locals[local];
        }

        public Instruction GetArgumentPointer(AstOperand funcArg)
        {
            return _funcArgs[funcArg.Value];
        }

        public Instruction GetLocal(AggregateType dstType, AstOperand local)
        {
            AggregateType srcType = local.VarType;
            if (_ssaValues.TryGetValue(local, out Instruction ssaValue))
            {
                return BitcastIfNeeded(dstType, srcType, ssaValue);
            }

            if (!local.AddressTaken && !_noForwardLocals.Contains(local) &&
                _blockLocalCache.TryGetValue(local, out Instruction cachedValue))
            {
                return BitcastIfNeeded(dstType, srcType, cachedValue);
            }

            Instruction loaded = Load(GetType(srcType), GetLocalPointer(local));
            if (!local.AddressTaken && !_noForwardLocals.Contains(local))
            {
                _blockLocalCache[local] = loaded;
            }

            return BitcastIfNeeded(dstType, srcType, loaded);
        }

        public Instruction GetArgument(AggregateType dstType, AstOperand funcArg)
        {
            AggregateType srcType = funcArg.VarType;
            return BitcastIfNeeded(dstType, srcType, Load(GetType(srcType), GetArgumentPointer(funcArg)));
        }

        public (StructuredFunction, Instruction) GetFunction(int funcIndex)
        {
            return _functions[funcIndex];
        }

        public Instruction GetType(AggregateType type, int length = 1)
        {
            if ((type & AggregateType.Array) != 0)
            {
                if (length > 0)
                {
                    return TypeArray(GetType(type & ~AggregateType.Array), Constant(TypeU32(), length));
                }
                else
                {
                    return TypeRuntimeArray(GetType(type & ~AggregateType.Array));
                }
            }
            else if ((type & AggregateType.ElementCountMask) != 0)
            {
                int vectorLength = (type & AggregateType.ElementCountMask) switch
                {
                    AggregateType.Vector2 => 2,
                    AggregateType.Vector3 => 3,
                    AggregateType.Vector4 => 4,
                    _ => 1,
                };

                return TypeVector(GetType(type & ~AggregateType.ElementCountMask), vectorLength);
            }

            return type switch
            {
                AggregateType.Void => TypeVoid(),
                AggregateType.Bool => TypeBool(),
                AggregateType.FP32 => TypeFP32(),
                AggregateType.FP64 => TypeFP64(),
                AggregateType.S32 => TypeS32(),
                AggregateType.U32 => TypeU32(),
                _ => throw new ArgumentException($"Invalid attribute type \"{type}\"."),
            };
        }

        private static bool IsScalar32(AggregateType type)
        {
            return type is AggregateType.FP32 or AggregateType.S32 or AggregateType.U32;
        }

        public Instruction BitcastIfNeeded(AggregateType dstType, AggregateType srcType, Instruction value)
        {
            if (dstType == srcType)
            {
                return value;
            }

            if (dstType == AggregateType.Bool)
            {
                return INotEqual(TypeBool(), BitcastIfNeeded(AggregateType.S32, srcType, value), Constant(TypeS32(), 0));
            }
            else if (srcType == AggregateType.Bool)
            {
                Instruction intTrue = Constant(TypeS32(), IrConsts.True);
                Instruction intFalse = Constant(TypeS32(), IrConsts.False);

                return BitcastIfNeeded(dstType, AggregateType.S32, Select(TypeS32(), value, intTrue, intFalse));
            }
            else if (IsScalar32(dstType) &&
                     IsScalar32(srcType) &&
                     value != null &&
                     value.Id != Instruction.InvalidId &&
                     value.Opcode != Spv.Specification.Op.OpLoad &&
                     value.Opcode != Spv.Specification.Op.OpSelect)
            {
                if (_bitcastOrigin.TryGetValue(value.Id, out var orig) &&
                    orig.SrcVal.Opcode != Spv.Specification.Op.OpLoad &&
                    orig.SrcVal.Opcode != Spv.Specification.Op.OpSelect)
                {
                    if (orig.SrcType == dstType)
                    {
                        return orig.SrcVal;
                    }

                    srcType = orig.SrcType;
                    value = orig.SrcVal;
                }

                if (_blockBitcastCache.TryGetValue((value.Id, dstType), out Instruction cached))
                {
                    return cached;
                }

                Instruction bc = Bitcast(GetType(dstType, 1), value);
                if (bc.Id != Instruction.InvalidId)
                {
                    _bitcastOrigin[bc.Id] = (srcType, value);
                    _blockBitcastCache[(value.Id, dstType)] = bc;
                }

                return bc;
            }
            else
            {
                return Bitcast(GetType(dstType, 1), value);
            }
        }

        public Instruction TypeS32()
        {
            return TypeInt(32, true);
        }

        public Instruction TypeU32()
        {
            return TypeInt(32, false);
        }

        public Instruction TypeFP32()
        {
            return TypeFloat(32);
        }

        public Instruction TypeFP64()
        {
            return TypeFloat(64);
        }
    }
}

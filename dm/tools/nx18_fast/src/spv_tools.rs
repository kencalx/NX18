//! Native SPIR-V binary transformations and inspection powered by `rspirv`.
//!
//! Replaces raw magic-opcode word-rewriting in Python (`_spv_single_lane`,
//! `dmsh_geometry.flatten_sets`) and provides a zero-CFG invariant-safe SPIR-V
//! dead-instruction elimination pass (`spv_dce`) usable in-process on both Mac
//! and iOS without an external C++ `spirv-opt` binary.

use anyhow::{anyhow, bail, Result};
use rspirv::binary::{parse_bytes, Assemble, Consumer, ParseAction};
use rspirv::dr::{Block, Error as LoaderError, Function, Instruction, Module, ModuleHeader, Operand};
use rspirv::grammar::reflect;
use rspirv::spirv::{BuiltIn, Decoration, Op};
use serde::Serialize;
use std::collections::{HashMap, HashSet};

const SPIRV_MAGIC: u32 = 0x0723_0203;

/// Custom SPIR-V `Consumer` extending `rspirv::dr::Loader` to accept valid SPIR-V 1.2+
/// `Op::ExecutionModeId` (opcode 331), module-scope `Op::Nop`, and module-scope
/// non-semantic `Op::ExtInst` instructions.
#[derive(Default)]
struct SpvLoader {
    module: Module,
    function: Option<Function>,
    block: Option<Block>,
}

impl SpvLoader {
    fn new() -> Self {
        Self {
            module: Module::new(),
            function: None,
            block: None,
        }
    }

    fn module(self) -> Module {
        self.module
    }
}

impl Consumer for SpvLoader {
    fn initialize(&mut self) -> ParseAction {
        ParseAction::Continue
    }

    fn finalize(&mut self) -> ParseAction {
        if self.block.is_some() {
            return ParseAction::Error(Box::new(LoaderError::UnclosedBlock));
        }
        if self.function.is_some() {
            return ParseAction::Error(Box::new(LoaderError::UnclosedFunction));
        }
        ParseAction::Continue
    }

    fn consume_header(&mut self, header: ModuleHeader) -> ParseAction {
        self.module.header = Some(header);
        ParseAction::Continue
    }

    fn consume_instruction(&mut self, inst: Instruction) -> ParseAction {
        let opcode = inst.class.opcode;
        match opcode {
            Op::Capability => self.module.capabilities.push(inst),
            Op::Extension => self.module.extensions.push(inst),
            Op::ExtInstImport => self.module.ext_inst_imports.push(inst),
            Op::MemoryModel => self.module.memory_model = Some(inst),
            Op::EntryPoint => self.module.entry_points.push(inst),
            Op::ExecutionMode | Op::ExecutionModeId => self.module.execution_modes.push(inst),
            Op::String | Op::SourceExtension | Op::Source | Op::SourceContinued => {
                self.module.debug_string_source.push(inst)
            }
            Op::Name | Op::MemberName => self.module.debug_names.push(inst),
            Op::ModuleProcessed => self.module.debug_module_processed.push(inst),
            op if reflect::is_location_debug(op) => match &mut self.block {
                Some(block) => block.instructions.push(inst),
                None => self.module.types_global_values.push(inst),
            },
            op if op.is_annotation() => self.module.annotations.push(inst),
            op if op.is_type() || op.is_constant() => self.module.types_global_values.push(inst),
            Op::Variable | Op::Undef | Op::ExtInst if self.function.is_none() => {
                self.module.types_global_values.push(inst)
            }
            Op::Nop if self.function.is_none() => {}
            Op::Function => {
                if self.function.is_some() {
                    return ParseAction::Error(Box::new(LoaderError::NestedFunction));
                }
                let mut f = Function::new();
                f.def = Some(inst);
                self.function = Some(f);
            }
            Op::FunctionEnd => {
                if self.function.is_none() {
                    return ParseAction::Error(Box::new(LoaderError::MismatchedFunctionEnd));
                }
                if self.block.is_some() {
                    return ParseAction::Error(Box::new(LoaderError::UnclosedBlock));
                }
                let mut f = self.function.take().unwrap();
                f.end = Some(inst);
                self.module.functions.push(f);
            }
            Op::FunctionParameter => {
                let Some(func) = self.function.as_mut() else {
                    return ParseAction::Error(Box::new(LoaderError::DetachedFunctionParameter));
                };
                func.parameters.push(inst);
            }
            Op::Label => {
                if self.function.is_none() {
                    return ParseAction::Error(Box::new(LoaderError::DetachedBlock));
                }
                if self.block.is_some() {
                    return ParseAction::Error(Box::new(LoaderError::NestedBlock));
                }
                let mut block = Block::new();
                block.label = Some(inst);
                self.block = Some(block);
            }
            op if reflect::is_block_terminator(op) => {
                let Some(mut block) = self.block.take() else {
                    return ParseAction::Error(Box::new(LoaderError::MismatchedTerminator));
                };
                block.instructions.push(inst);
                self.function.as_mut().unwrap().blocks.push(block);
            }
            _ => {
                let Some(block) = self.block.as_mut() else {
                    return ParseAction::Error(Box::new(LoaderError::DetachedInstruction(Some(
                        inst,
                    ))));
                };
                block.instructions.push(inst);
            }
        }
        ParseAction::Continue
    }
}

fn parse_module(spv_bytes: &[u8]) -> Result<Module> {
    if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
        bail!(
            "invalid SPIR-V binary length {} (must be >= 20 and multiple of 4)",
            spv_bytes.len()
        );
    }
    let word_at = |byte_off: usize| -> u32 {
        u32::from_le_bytes([
            spv_bytes[byte_off],
            spv_bytes[byte_off + 1],
            spv_bytes[byte_off + 2],
            spv_bytes[byte_off + 3],
        ])
    };
    let magic = word_at(0);
    if magic != SPIRV_MAGIC {
        bail!("invalid SPIR-V magic 0x{magic:08x}");
    }
    let orig_version = word_at(4);
    let orig_generator = word_at(8);
    let orig_reserved = word_at(16);

    // Pre-validate instruction word-count framing before calling rspirv::binary::parse_bytes.
    // rspirv's Decoder::string() slices using the instruction's word_count without checking
    // against the buffer length, and parse_spec_constant_op panics on context-dependent /
    // special nested opcodes (43, 50, 52, 251).
    let nwords = spv_bytes.len() / 4;
    let mut wi = 5usize;
    while wi < nwords {
        let head = word_at(wi * 4);
        let wc = (head >> 16) as usize;
        let op = head & 0xffff;
        if wc == 0 || wi + wc > nwords {
            bail!(
                "invalid SPIR-V instruction framing at word {wi} (word_count={wc}, total_words={nwords})"
            );
        }
        if op == Op::SpecConstantOp as u32 {
            if wc < 4 {
                bail!("truncated OpSpecConstantOp at word {wi}");
            }
            let nested_op = word_at((wi + 3) * 4);
            if nested_op == Op::Constant as u32
                || nested_op == Op::SpecConstant as u32
                || nested_op == Op::SpecConstantOp as u32
                || nested_op == Op::Switch as u32
            {
                bail!("invalid nested opcode {nested_op} in OpSpecConstantOp at word {wi}");
            }
        }
        wi += wc;
    }

    let mut loader = SpvLoader::new();
    parse_bytes(spv_bytes, &mut loader).map_err(|e| anyhow!("SPIR-V parse error: {e:?}"))?;
    let mut module = loader.module();
    let Some(hdr) = module.header.as_mut() else {
        bail!("parsed SPIR-V module is missing header");
    };
    hdr.version = orig_version;
    hdr.generator = orig_generator;
    hdr.reserved_word = orig_reserved;
    Ok(module)
}

fn operand_id(op: &Operand) -> Option<u32> {
    match op {
        Operand::IdRef(id) | Operand::IdScope(id) | Operand::IdMemorySemantics(id) => Some(*id),
        _ => None,
    }
}

/// Remove debug names and annotations targeting any ID in `deleted_ids`, including
/// `OpDecorateString`, `OpDecorateId` secondary operands, and `OpGroupDecorate` targets.
fn prune_metadata_for_deleted_ids(module: &mut Module, deleted_ids: &HashSet<u32>) {
    if deleted_ids.is_empty() {
        return;
    }
    module.debug_names.retain(|inst| {
        if matches!(inst.class.opcode, Op::Name | Op::MemberName) {
            if let Some(Operand::IdRef(target)) = inst.operands.first() {
                return !deleted_ids.contains(target);
            }
        }
        true
    });
    let old_anns = std::mem::take(&mut module.annotations);
    let mut kept_anns = Vec::with_capacity(old_anns.len());
    for mut inst in old_anns {
        match inst.class.opcode {
            Op::Decorate | Op::DecorateString => {
                if let Some(Operand::IdRef(target)) = inst.operands.first() {
                    if deleted_ids.contains(target) {
                        continue;
                    }
                }
            }
            Op::DecorateId | Op::MemberDecorateIdEXT => {
                if inst
                    .operands
                    .iter()
                    .any(|op| operand_id(op).is_some_and(|id| deleted_ids.contains(&id)))
                {
                    continue;
                }
            }
            Op::GroupDecorate => {
                if let Some(Operand::IdRef(group_id)) = inst.operands.first() {
                    if deleted_ids.contains(group_id) {
                        continue;
                    }
                }
                if inst.operands.len() > 1 {
                    let mut filtered = Vec::with_capacity(inst.operands.len());
                    filtered.push(inst.operands[0].clone());
                    for op in inst.operands.iter().skip(1) {
                        if let Operand::IdRef(target) = op {
                            if deleted_ids.contains(target) {
                                continue;
                            }
                        }
                        filtered.push(op.clone());
                    }
                    if filtered.len() <= 1 {
                        continue;
                    }
                    inst.operands = filtered;
                }
            }
            _ => {}
        }
        kept_anns.push(inst);
    }
    module.annotations = kept_anns;
}

fn assemble_bytes(module: &Module) -> Vec<u8> {
    let words = module.assemble();
    let mut out = Vec::with_capacity(words.len() * 4);
    for w in words {
        out.extend_from_slice(&w.to_le_bytes());
    }
    out
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum SgKind {
    True,
    Value,
    Ballot,
}

fn sg_op_kind(op: Op) -> Option<SgKind> {
    match op {
        Op::GroupNonUniformElect | Op::GroupNonUniformAllEqual => Some(SgKind::True),
        Op::GroupNonUniformAll
        | Op::GroupNonUniformAny
        | Op::GroupNonUniformBroadcast
        | Op::GroupNonUniformBroadcastFirst
        | Op::GroupNonUniformShuffle
        | Op::GroupNonUniformShuffleXor
        | Op::GroupNonUniformShuffleUp
        | Op::GroupNonUniformShuffleDown => Some(SgKind::Value),
        Op::GroupNonUniformBallot => Some(SgKind::Ballot),
        _ => None,
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum BuiltinConst {
    Zero,
    One,
    Zero4,
    One4,
}

impl BuiltinConst {
    fn is_vec4(self) -> bool {
        matches!(self, BuiltinConst::Zero4 | BuiltinConst::One4)
    }
}

fn sg_builtin_const(bi: BuiltIn) -> Option<BuiltinConst> {
    match bi {
        BuiltIn::SubgroupSize => Some(BuiltinConst::One),
        BuiltIn::SubgroupLocalInvocationId => Some(BuiltinConst::Zero),
        BuiltIn::SubgroupEqMask | BuiltIn::SubgroupGeMask | BuiltIn::SubgroupLeMask => {
            Some(BuiltinConst::One4)
        }
        BuiltIn::SubgroupGtMask | BuiltIn::SubgroupLtMask => Some(BuiltinConst::Zero4),
        _ => None,
    }
}

fn is_stripped_subgroup_capability(cap_raw: u32) -> bool {
    matches!(cap_raw, 61..=68 | 4423 | 4431)
}

fn alloc_id(bound: &mut u32) -> Result<u32> {
    let id = *bound;
    *bound = bound
        .checked_add(1)
        .ok_or_else(|| anyhow!("SPIR-V ID bound overflow"))?;
    Ok(id)
}

/// Rewrite single-lane subgroup operations and subgroup builtin loads in a vertex
/// or domain shader SPIR-V module into scalar/vector constants, stripping subgroup
/// capabilities, extensions, and builtin interface variables.
///
/// Returns `Ok(Some(bytes))` when the module was rewritten, or `Ok(None)` when no
/// subgroup ops/builtins are present or an unsupported subgroup op is encountered.
pub fn spv_single_lane(spv_bytes: &[u8]) -> Result<Option<Vec<u8>>> {
    let mut module = parse_module(spv_bytes)?;

    let mut bvar: HashMap<u32, BuiltinConst> = HashMap::new();
    for ann in &module.annotations {
        if ann.class.opcode == Op::Decorate && ann.operands.len() >= 3 {
            if let (
                Operand::IdRef(var_id),
                Operand::Decoration(Decoration::BuiltIn),
                Operand::BuiltIn(bi),
            ) = (&ann.operands[0], &ann.operands[1], &ann.operands[2])
            {
                if let Some(bc) = sg_builtin_const(*bi) {
                    bvar.insert(*var_id, bc);
                }
            }
        }
    }

    let mut has_sg_op = false;
    for func in &module.functions {
        for block in &func.blocks {
            for inst in &block.instructions {
                let raw_op = inst.class.opcode as u32;
                if sg_op_kind(inst.class.opcode).is_some() {
                    has_sg_op = true;
                } else if (340..=366).contains(&raw_op)
                    || matches!(raw_op, 4421..=4422 | 4428..=4432)
                {
                    // Other subgroup operations (bit counts, arithmetic, quad, KHR ballot/vote/rotate): unsupported.
                    return Ok(None);
                }
            }
        }
    }

    if (!has_sg_op && bvar.is_empty()) || module.functions.is_empty() {
        return Ok(None);
    }

    // Track single-index access chains into vec4 subgroup mask builtins.
    let mut bptr: HashMap<u32, (BuiltinConst, u32)> = HashMap::new();
    for func in &module.functions {
        for block in &func.blocks {
            for inst in &block.instructions {
                if matches!(
                    inst.class.opcode,
                    Op::AccessChain | Op::InBoundsAccessChain
                ) {
                    if let Some(Operand::IdRef(base)) = inst.operands.first() {
                        if let Some(&bc) = bvar.get(base) {
                            if inst.operands.len() != 2 || !bc.is_vec4() {
                                return Ok(None);
                            }
                            let Some(res_id) = inst.result_id else {
                                return Ok(None);
                            };
                            let Operand::IdRef(idx_id) = inst.operands[1] else {
                                return Ok(None);
                            };
                            bptr.insert(res_id, (bc, idx_id));
                        }
                    }
                }
            }
        }
    }

    // Reject nested access chains through bptr.
    for func in &module.functions {
        for block in &func.blocks {
            for inst in &block.instructions {
                if matches!(
                    inst.class.opcode,
                    Op::AccessChain | Op::InBoundsAccessChain
                ) {
                    if let Some(Operand::IdRef(base)) = inst.operands.first() {
                        if bptr.contains_key(base) {
                            return Ok(None);
                        }
                    }
                }
            }
        }
    }

    // Find existing uint, bool, and uvec4 types.
    let mut uint_ty: Option<u32> = None;
    let mut bool_ty: Option<u32> = None;
    for inst in &module.types_global_values {
        if uint_ty.is_none()
            && inst.class.opcode == Op::TypeInt
            && inst.operands.len() == 2
            && inst.operands[0] == Operand::LiteralBit32(32)
            && inst.operands[1] == Operand::LiteralBit32(0)
        {
            uint_ty = inst.result_id;
        }
        if bool_ty.is_none() && inst.class.opcode == Op::TypeBool {
            bool_ty = inst.result_id;
        }
    }
    let mut uvec4_ty: Option<u32> = None;
    if let Some(u_id) = uint_ty {
        for inst in &module.types_global_values {
            if inst.class.opcode == Op::TypeVector
                && inst.operands.len() == 2
                && inst.operands[0] == Operand::IdRef(u_id)
                && inst.operands[1] == Operand::LiteralBit32(4)
            {
                uvec4_ty = inst.result_id;
                break;
            }
        }
    }

    let max_existing_id = module
        .all_inst_iter()
        .filter_map(|inst| inst.result_id)
        .max()
        .unwrap_or(0);
    let mut bound = module
        .header
        .as_ref()
        .ok_or_else(|| anyhow!("missing SPIR-V header"))?
        .bound;
    if bound == 0 || bound <= max_existing_id {
        bail!(
            "invalid SPIR-V ID bound {bound} (must be > 0 and > max existing ID {max_existing_id})"
        );
    }
    let mut added_globals: Vec<Instruction> = Vec::with_capacity(8);

    let uint_id = match uint_ty {
        Some(id) => id,
        None => {
            let id = alloc_id(&mut bound)?;
            added_globals.push(Instruction::new(
                Op::TypeInt,
                None,
                Some(id),
                vec![Operand::LiteralBit32(32), Operand::LiteralBit32(0)],
            ));
            id
        }
    };
    let bool_id = match bool_ty {
        Some(id) => id,
        None => {
            let id = alloc_id(&mut bound)?;
            added_globals.push(Instruction::new(Op::TypeBool, None, Some(id), vec![]));
            id
        }
    };
    let uvec4_id = match uvec4_ty {
        Some(id) => id,
        None => {
            let id = alloc_id(&mut bound)?;
            added_globals.push(Instruction::new(
                Op::TypeVector,
                None,
                Some(id),
                vec![Operand::IdRef(uint_id), Operand::LiteralBit32(4)],
            ));
            id
        }
    };

    let c_zero = alloc_id(&mut bound)?;
    let c_one = alloc_id(&mut bound)?;
    let c_zero4 = alloc_id(&mut bound)?;
    let c_one4 = alloc_id(&mut bound)?;
    let c_true = alloc_id(&mut bound)?;

    added_globals.push(Instruction::new(
        Op::Constant,
        Some(uint_id),
        Some(c_zero),
        vec![Operand::LiteralBit32(0)],
    ));
    added_globals.push(Instruction::new(
        Op::Constant,
        Some(uint_id),
        Some(c_one),
        vec![Operand::LiteralBit32(1)],
    ));
    added_globals.push(Instruction::new(
        Op::ConstantComposite,
        Some(uvec4_id),
        Some(c_zero4),
        vec![
            Operand::IdRef(c_zero),
            Operand::IdRef(c_zero),
            Operand::IdRef(c_zero),
            Operand::IdRef(c_zero),
        ],
    ));
    added_globals.push(Instruction::new(
        Op::ConstantComposite,
        Some(uvec4_id),
        Some(c_one4),
        vec![
            Operand::IdRef(c_one),
            Operand::IdRef(c_zero),
            Operand::IdRef(c_zero),
            Operand::IdRef(c_zero),
        ],
    ));
    added_globals.push(Instruction::new(
        Op::ConstantTrue,
        Some(bool_id),
        Some(c_true),
        vec![],
    ));

    let const_for = |bc: BuiltinConst| -> u32 {
        match bc {
            BuiltinConst::Zero => c_zero,
            BuiltinConst::One => c_one,
            BuiltinConst::Zero4 => c_zero4,
            BuiltinConst::One4 => c_one4,
        }
    };

    // Strip subgroup capabilities and extensions.
    module.capabilities.retain(|inst| {
        if inst.class.opcode == Op::Capability {
            if let Some(Operand::Capability(cap)) = inst.operands.first() {
                return !is_stripped_subgroup_capability(*cap as u32);
            }
        }
        true
    });
    module.extensions.retain(|inst| {
        if inst.class.opcode == Op::Extension {
            if let Some(Operand::LiteralString(ext)) = inst.operands.first() {
                return !(ext.contains("ballot") || ext.contains("subgroup"));
            }
        }
        true
    });

    // Strip decorations, debug names, entry-point interface IDs, and global variables for deleted
    // subgroup builtin (`bvar`) and access-chain (`bptr`) IDs.
    let mut deleted_ids: HashSet<u32> = bvar.keys().copied().collect();
    deleted_ids.extend(bptr.keys().copied());
    prune_metadata_for_deleted_ids(&mut module, &deleted_ids);
    for ep in &mut module.entry_points {
        if ep.class.opcode == Op::EntryPoint && ep.operands.len() > 3 {
            let mut kept = ep.operands[..3].to_vec();
            for op in ep.operands.iter().skip(3) {
                if let Operand::IdRef(id) = op {
                    if bvar.contains_key(id) {
                        continue;
                    }
                }
                kept.push(op.clone());
            }
            ep.operands = kept;
        }
    }
    module.types_global_values.retain(|inst| {
        !(inst.class.opcode == Op::Variable
            && inst.result_id.is_some_and(|id| bvar.contains_key(&id)))
    });
    module.types_global_values.extend(added_globals);

    // Rewrite function instructions.
    for func in &mut module.functions {
        for block in &mut func.blocks {
            let old = std::mem::take(&mut block.instructions);
            let mut new_ins = Vec::with_capacity(old.len());
            for inst in old {
                if inst.class.opcode == Op::Variable
                    && inst.result_id.is_some_and(|id| bvar.contains_key(&id))
                {
                    continue;
                }
                if matches!(
                    inst.class.opcode,
                    Op::AccessChain | Op::InBoundsAccessChain
                ) && inst.result_id.is_some_and(|id| bptr.contains_key(&id))
                {
                    continue;
                }
                if inst.class.opcode == Op::Load {
                    if let Some(Operand::IdRef(ptr)) = inst.operands.first() {
                        if let Some(&bc) = bvar.get(ptr) {
                            new_ins.push(Instruction::new(
                                Op::CopyObject,
                                inst.result_type,
                                inst.result_id,
                                vec![Operand::IdRef(const_for(bc))],
                            ));
                            continue;
                        }
                        if let Some(&(bc, index_id)) = bptr.get(ptr) {
                            new_ins.push(Instruction::new(
                                Op::VectorExtractDynamic,
                                inst.result_type,
                                inst.result_id,
                                vec![Operand::IdRef(const_for(bc)), Operand::IdRef(index_id)],
                            ));
                            continue;
                        }
                    }
                }
                if let Some(kind) = sg_op_kind(inst.class.opcode) {
                    match kind {
                        SgKind::Ballot => {
                            let pred = inst
                                .operands
                                .get(1)
                                .cloned()
                                .ok_or_else(|| anyhow!("GroupNonUniformBallot missing predicate"))?;
                            new_ins.push(Instruction::new(
                                Op::Select,
                                inst.result_type,
                                inst.result_id,
                                vec![pred, Operand::IdRef(c_one4), Operand::IdRef(c_zero4)],
                            ));
                        }
                        SgKind::True => {
                            new_ins.push(Instruction::new(
                                Op::CopyObject,
                                inst.result_type,
                                inst.result_id,
                                vec![Operand::IdRef(c_true)],
                            ));
                        }
                        SgKind::Value => {
                            let val = inst
                                .operands
                                .get(1)
                                .cloned()
                                .ok_or_else(|| anyhow!("subgroup op missing value/predicate operand"))?;
                            new_ins.push(Instruction::new(
                                Op::CopyObject,
                                inst.result_type,
                                inst.result_id,
                                vec![val],
                            ));
                        }
                    }
                    continue;
                }
                new_ins.push(inst);
            }
            block.instructions = new_ins;
        }
    }

    if let Some(hdr) = module.header.as_mut() {
        hdr.bound = bound;
    }

    Ok(Some(assemble_bytes(&module)))
}

/// Flatten geometry auxiliary descriptor sets 1 and 2 into set 0 with binding offsets
/// +10000 and +11000 respectively (exact match for `dmsh_geometry.flatten_sets`).
pub fn spv_flatten_sets(spv_bytes: &[u8]) -> Result<Vec<u8>> {
    let mut module = parse_module(spv_bytes)?;

    let mut set_entries: HashMap<u32, (u32, Vec<usize>)> = HashMap::new();
    let mut set_order: Vec<u32> = Vec::new();
    let mut bind_entries: HashMap<u32, Vec<usize>> = HashMap::new();
    let mut bind_order: Vec<u32> = Vec::new();

    for (idx, ann) in module.annotations.iter().enumerate() {
        if ann.class.opcode != Op::Decorate || ann.operands.len() != 3 {
            continue;
        }
        let Operand::IdRef(target) = ann.operands[0] else {
            continue;
        };
        match (&ann.operands[1], &ann.operands[2]) {
            (Operand::Decoration(Decoration::DescriptorSet), Operand::LiteralBit32(set_val)) => {
                set_entries
                    .entry(target)
                    .and_modify(|(last_set, idxs)| {
                        *last_set = *set_val;
                        idxs.push(idx);
                    })
                    .or_insert_with(|| {
                        set_order.push(target);
                        (*set_val, vec![idx])
                    });
            }
            (Operand::Decoration(Decoration::Binding), Operand::LiteralBit32(_)) => {
                bind_entries
                    .entry(target)
                    .and_modify(|idxs| idxs.push(idx))
                    .or_insert_with(|| {
                        bind_order.push(target);
                        vec![idx]
                    });
            }
            _ => {}
        }
    }

    for ident in set_order {
        let (set_val, set_idxs) = &set_entries[&ident];
        if *set_val == 0 {
            for &set_ann_idx in set_idxs {
                module.annotations[set_ann_idx].operands[2] = Operand::LiteralBit32(0);
            }
            continue;
        }
        let offset = match *set_val {
            1 => 10_000u32,
            2 => 11_000u32,
            _ => bail!("unknown geometry auxiliary descriptor set"),
        };
        let Some(bind_idxs) = bind_entries.get(&ident) else {
            bail!("unknown geometry auxiliary descriptor set");
        };
        for &bind_ann_idx in bind_idxs {
            if let Operand::LiteralBit32(ref mut bind_val) =
                module.annotations[bind_ann_idx].operands[2]
            {
                *bind_val = bind_val
                    .checked_add(offset)
                    .ok_or_else(|| anyhow!("descriptor binding offset overflow"))?;
            }
        }
        for &set_ann_idx in set_idxs {
            module.annotations[set_ann_idx].operands[2] = Operand::LiteralBit32(0);
        }
    }

    // Reject post-flatten set-0 binding collisions across distinct variable IDs.
    let mut seen_bindings: HashMap<u32, u32> = HashMap::new();
    for ident in bind_order {
        if let Some(&last_bind_idx) = bind_entries[&ident].last() {
            if let Operand::LiteralBit32(bind_val) = module.annotations[last_bind_idx].operands[2] {
                if let Some(prev_id) = seen_bindings.insert(bind_val, ident) {
                    bail!(
                        "descriptor binding collision in set 0 at binding {bind_val} between IDs %{prev_id} and %{ident}"
                    );
                }
            }
        }
    }

    Ok(assemble_bytes(&module))
}

fn is_pure_glsl450_op(op_num: u32) -> bool {
    // Exclude Modf (35), Frexp (51) which write through a pointer operand, and InterpolateAt* (76..=78).
    matches!(op_num, 1..=34 | 36..=50 | 52..=75 | 79..=81)
}

fn is_pure_ssa_inst(inst: &Instruction, glsl450_imports: &HashSet<u32>) -> bool {
    match inst.class.opcode {
        Op::Undef
        | Op::CopyObject
        | Op::AccessChain
        | Op::InBoundsAccessChain
        | Op::VectorExtractDynamic
        | Op::VectorInsertDynamic
        | Op::VectorShuffle
        | Op::CompositeConstruct
        | Op::CompositeExtract
        | Op::CompositeInsert
        | Op::Transpose
        | Op::ConvertFToU
        | Op::ConvertFToS
        | Op::ConvertSToF
        | Op::ConvertUToF
        | Op::UConvert
        | Op::SConvert
        | Op::FConvert
        | Op::QuantizeToF16
        | Op::Bitcast
        | Op::SNegate
        | Op::FNegate
        | Op::IAdd
        | Op::FAdd
        | Op::ISub
        | Op::FSub
        | Op::IMul
        | Op::FMul
        | Op::UDiv
        | Op::SDiv
        | Op::FDiv
        | Op::UMod
        | Op::SRem
        | Op::SMod
        | Op::FRem
        | Op::FMod
        | Op::VectorTimesScalar
        | Op::MatrixTimesScalar
        | Op::VectorTimesMatrix
        | Op::MatrixTimesVector
        | Op::MatrixTimesMatrix
        | Op::OuterProduct
        | Op::Dot
        | Op::IAddCarry
        | Op::ISubBorrow
        | Op::UMulExtended
        | Op::SMulExtended
        | Op::Any
        | Op::All
        | Op::IsNan
        | Op::IsInf
        | Op::IsFinite
        | Op::IsNormal
        | Op::SignBitSet
        | Op::LessOrGreater
        | Op::Ordered
        | Op::Unordered
        | Op::LogicalEqual
        | Op::LogicalNotEqual
        | Op::LogicalOr
        | Op::LogicalAnd
        | Op::LogicalNot
        | Op::Select
        | Op::IEqual
        | Op::INotEqual
        | Op::UGreaterThan
        | Op::SGreaterThan
        | Op::UGreaterThanEqual
        | Op::SGreaterThanEqual
        | Op::ULessThan
        | Op::SLessThan
        | Op::ULessThanEqual
        | Op::SLessThanEqual
        | Op::FOrdEqual
        | Op::FUnordEqual
        | Op::FOrdNotEqual
        | Op::FUnordNotEqual
        | Op::FOrdLessThan
        | Op::FUnordLessThan
        | Op::FOrdGreaterThan
        | Op::FUnordGreaterThan
        | Op::FOrdLessThanEqual
        | Op::FUnordLessThanEqual
        | Op::FOrdGreaterThanEqual
        | Op::FUnordGreaterThanEqual
        | Op::ShiftRightLogical
        | Op::ShiftRightArithmetic
        | Op::ShiftLeftLogical
        | Op::BitwiseOr
        | Op::BitwiseXor
        | Op::BitwiseAnd
        | Op::Not
        | Op::BitFieldInsert
        | Op::BitFieldSExtract
        | Op::BitFieldUExtract
        | Op::BitReverse
        | Op::BitCount
        | Op::DPdx
        | Op::DPdy
        | Op::Fwidth
        | Op::DPdxFine
        | Op::DPdyFine
        | Op::FwidthFine
        | Op::DPdxCoarse
        | Op::DPdyCoarse
        | Op::FwidthCoarse => true,
        Op::ExtInst => {
            if let (Some(Operand::IdRef(set_id)), Some(Operand::LiteralExtInstInteger(op_num))) =
                (inst.operands.first(), inst.operands.get(1))
            {
                glsl450_imports.contains(set_id) && is_pure_glsl450_op(*op_num)
            } else {
                false
            }
        }
        _ => false,
    }
}

fn count_inst_id_refs(inst: &Instruction, uses: &mut HashMap<u32, usize>) {
    for op in &inst.operands {
        if let Some(id) = operand_id(op) {
            *uses.entry(id).or_insert(0) += 1;
        }
    }
}

fn dec_inst_id_refs(inst: &Instruction, uses: &mut HashMap<u32, usize>) {
    for op in &inst.operands {
        if let Some(id) = operand_id(op) {
            if let Some(cnt) = uses.get_mut(&id) {
                *cnt = cnt.saturating_sub(1);
            }
        }
    }
}

/// Zero-CFG invariant-safe dead-instruction elimination pass.
///
/// Iteratively removes unreferenced pure SSA computations inside function blocks
/// without altering control flow, `NoContraction`, barriers, stores, atomics,
/// loads, or calls, then prunes orphaned debug names and decorations targeting
/// deleted SSA IDs.
pub fn spv_dce(spv_bytes: &[u8]) -> Result<Vec<u8>> {
    let mut module = parse_module(spv_bytes)?;

    let mut glsl450_imports: HashSet<u32> = HashSet::new();
    for imp in &module.ext_inst_imports {
        if imp.class.opcode == Op::ExtInstImport {
            if let (Some(id), Some(Operand::LiteralString(name))) =
                (imp.result_id, imp.operands.first())
            {
                if name == "GLSL.std.450" {
                    glsl450_imports.insert(id);
                }
            }
        }
    }

    let mut uses: HashMap<u32, usize> = HashMap::new();
    for inst in &module.entry_points {
        count_inst_id_refs(inst, &mut uses);
    }
    for inst in &module.execution_modes {
        count_inst_id_refs(inst, &mut uses);
    }
    for inst in &module.types_global_values {
        count_inst_id_refs(inst, &mut uses);
    }
    for func in &module.functions {
        if let Some(ref def) = func.def {
            count_inst_id_refs(def, &mut uses);
        }
        for p in &func.parameters {
            count_inst_id_refs(p, &mut uses);
        }
        for block in &func.blocks {
            if let Some(ref lbl) = block.label {
                count_inst_id_refs(lbl, &mut uses);
            }
            for inst in &block.instructions {
                count_inst_id_refs(inst, &mut uses);
            }
        }
    }

    let mut deleted_ids: HashSet<u32> = HashSet::new();
    loop {
        let mut removed_any = false;
        for func in &mut module.functions {
            for block in func.blocks.iter_mut().rev() {
                let len = block.instructions.len();
                let mut keep = vec![true; len];
                let mut block_removed = false;
                for idx in (0..len).rev() {
                    let inst = &block.instructions[idx];
                    if let Some(res_id) = inst.result_id {
                        if uses.get(&res_id).copied().unwrap_or(0) == 0
                            && is_pure_ssa_inst(inst, &glsl450_imports)
                        {
                            keep[idx] = false;
                            block_removed = true;
                            removed_any = true;
                            deleted_ids.insert(res_id);
                            dec_inst_id_refs(inst, &mut uses);
                        }
                    }
                }
                if block_removed {
                    let mut idx = 0usize;
                    block.instructions.retain(|_| {
                        let k = keep[idx];
                        idx += 1;
                        k
                    });
                }
            }
        }
        if !removed_any {
            break;
        }
    }

    prune_metadata_for_deleted_ids(&mut module, &deleted_ids);

    Ok(assemble_bytes(&module))
}

#[derive(Serialize)]
struct SpvEntryPointSummary {
    name: String,
    execution_model: String,
}

#[derive(Serialize)]
struct SpvBindingSummary {
    id: u32,
    set: u32,
    binding: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<String>,
}

#[derive(Serialize)]
struct SpvInspectSummary {
    version: String,
    generator: u32,
    bound: u32,
    capabilities: Vec<String>,
    extensions: Vec<String>,
    entry_points: Vec<SpvEntryPointSummary>,
    function_count: usize,
    instruction_count: usize,
    bindings: Vec<SpvBindingSummary>,
}

/// Inspect a SPIR-V binary and return a pretty-printed JSON summary.
pub fn spv_inspect_json(spv_bytes: &[u8]) -> Result<Vec<u8>> {
    let module = parse_module(spv_bytes)?;
    let hdr = module
        .header
        .as_ref()
        .ok_or_else(|| anyhow!("missing SPIR-V header"))?;
    let (maj, min) = hdr.version();

    let capabilities: Vec<String> = module
        .capabilities
        .iter()
        .filter_map(|inst| match inst.operands.first() {
            Some(Operand::Capability(c)) => Some(format!("{c:?}")),
            _ => None,
        })
        .collect();

    let extensions: Vec<String> = module
        .extensions
        .iter()
        .filter_map(|inst| match inst.operands.first() {
            Some(Operand::LiteralString(s)) => Some(s.clone()),
            _ => None,
        })
        .collect();

    let entry_points: Vec<SpvEntryPointSummary> = module
        .entry_points
        .iter()
        .filter_map(|inst| {
            if inst.class.opcode == Op::EntryPoint && inst.operands.len() >= 3 {
                let model = match &inst.operands[0] {
                    Operand::ExecutionModel(m) => format!("{m:?}"),
                    _ => return None,
                };
                let name = match &inst.operands[2] {
                    Operand::LiteralString(s) => s.clone(),
                    _ => return None,
                };
                Some(SpvEntryPointSummary {
                    name,
                    execution_model: model,
                })
            } else {
                None
            }
        })
        .collect();

    let mut names: HashMap<u32, String> = HashMap::new();
    for inst in &module.debug_names {
        if inst.class.opcode == Op::Name && inst.operands.len() >= 2 {
            if let (Operand::IdRef(id), Operand::LiteralString(nm)) =
                (&inst.operands[0], &inst.operands[1])
            {
                names.insert(*id, nm.clone());
            }
        }
    }

    let mut sets: HashMap<u32, u32> = HashMap::new();
    let mut binds: HashMap<u32, u32> = HashMap::new();
    for ann in &module.annotations {
        if ann.class.opcode == Op::Decorate && ann.operands.len() == 3 {
            if let Operand::IdRef(id) = ann.operands[0] {
                match (&ann.operands[1], &ann.operands[2]) {
                    (Operand::Decoration(Decoration::DescriptorSet), Operand::LiteralBit32(s)) => {
                        sets.insert(id, *s);
                    }
                    (Operand::Decoration(Decoration::Binding), Operand::LiteralBit32(b)) => {
                        binds.insert(id, *b);
                    }
                    _ => {}
                }
            }
        }
    }

    let mut bindings: Vec<SpvBindingSummary> = binds
        .iter()
        .map(|(&id, &binding)| SpvBindingSummary {
            id,
            set: sets.get(&id).copied().unwrap_or(0),
            binding,
            name: names.get(&id).cloned(),
        })
        .collect();
    bindings.sort_by_key(|b| (b.set, b.binding, b.id));

    let instruction_count: usize = module
        .functions
        .iter()
        .flat_map(|f| f.blocks.iter())
        .map(|b| b.instructions.len())
        .sum();

    let summary = SpvInspectSummary {
        version: format!("{maj}.{min}"),
        generator: hdr.generator,
        bound: hdr.bound,
        capabilities,
        extensions,
        entry_points,
        function_count: module.functions.len(),
        instruction_count,
        bindings,
    };

    Ok(serde_json::to_vec_pretty(&summary)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rspirv::dr::Builder;
    use rspirv::spirv::{
        AddressingModel, Capability, ExecutionModel, FunctionControl, MemoryModel, StorageClass,
    };

    fn words_to_bytes(words: &[u32]) -> Vec<u8> {
        let mut out = Vec::with_capacity(words.len() * 4);
        for &w in words {
            out.extend_from_slice(&w.to_le_bytes());
        }
        out
    }

    fn build_subgroup_vs(with_unsupported_add: bool, omit_uvec4: bool) -> Vec<u8> {
        let mut b = Builder::new();
        b.capability(Capability::Shader);
        b.capability(Capability::GroupNonUniform);
        b.capability(Capability::GroupNonUniformVote);
        b.capability(Capability::GroupNonUniformBallot);
        b.capability(Capability::GroupNonUniformShuffle);
        b.extension("SPV_KHR_shader_ballot");
        b.memory_model(AddressingModel::Logical, MemoryModel::GLSL450);

        let void = b.type_void();
        let fn_ty = b.type_function(void, vec![]);
        let uint = b.type_int(32, 0);
        let bool_ty = b.type_bool();
        let uvec4 = if omit_uvec4 {
            None
        } else {
            Some(b.type_vector(uint, 4))
        };
        let ptr_in_uint = b.type_pointer(None, StorageClass::Input, uint);
        let sg_id_var = b.variable(ptr_in_uint, None, StorageClass::Input, None);
        b.decorate(
            sg_id_var,
            Decoration::BuiltIn,
            vec![Operand::BuiltIn(BuiltIn::SubgroupLocalInvocationId)],
        );
        b.name(sg_id_var, "gl_SubgroupInvocationID");

        let mut interface = vec![sg_id_var];
        let eq_mask_var = if let Some(uv4) = uvec4 {
            let ptr_in_uv4 = b.type_pointer(None, StorageClass::Input, uv4);
            let v = b.variable(ptr_in_uv4, None, StorageClass::Input, None);
            b.decorate(
                v,
                Decoration::BuiltIn,
                vec![Operand::BuiltIn(BuiltIn::SubgroupEqMask)],
            );
            interface.push(v);
            Some(v)
        } else {
            None
        };

        let c_scope = b.constant_bit32(uint, 3); // Subgroup scope
        let c_zero = b.constant_bit32(uint, 0);
        let c_true = b.constant_true(bool_ty);

        let main_fn = b
            .begin_function(void, None, FunctionControl::NONE, fn_ty)
            .unwrap();
        b.begin_block(None).unwrap();
        let lane = b.load(uint, None, sg_id_var, None, vec![]).unwrap();
        let elect = b.group_non_uniform_elect(bool_ty, None, c_scope).unwrap();
        let any_p = b
            .group_non_uniform_any(bool_ty, None, c_scope, elect)
            .unwrap();
        let shuf = b
            .group_non_uniform_shuffle(uint, None, c_scope, lane, c_zero)
            .unwrap();
        if let (Some(uv4), Some(mask_v)) = (uvec4, eq_mask_var) {
            let _bal = b
                .group_non_uniform_ballot(uv4, None, c_scope, any_p)
                .unwrap();
            let elem_ptr = b
                .in_bounds_access_chain(ptr_in_uint, None, mask_v, vec![c_zero])
                .unwrap();
            let _m0 = b.load(uint, None, elem_ptr, None, vec![]).unwrap();
        }
        if with_unsupported_add {
            let _sum = b
                .group_non_uniform_i_add(
                    uint,
                    None,
                    c_scope,
                    rspirv::spirv::GroupOperation::Reduce,
                    shuf,
                    None,
                )
                .unwrap();
        }
        let _keep = b.select(uint, None, c_true, shuf, lane).unwrap();
        b.ret().unwrap();
        b.end_function().unwrap();

        b.entry_point(ExecutionModel::Vertex, main_fn, "main", interface);
        words_to_bytes(&b.module().assemble())
    }

    #[test]
    fn single_lane_rewrites_builtins_access_chain_and_ops() {
        let spv = build_subgroup_vs(false, false);
        let rewritten = spv_single_lane(&spv)
            .expect("rewrite ok")
            .expect("module should be rewritten");
        let m = parse_module(&rewritten).expect("reassembled SPIR-V must parse");

        // Subgroup capabilities and ballot extension removed.
        assert!(!m.capabilities.iter().any(|c| matches!(
            c.operands.first(),
            Some(Operand::Capability(cap)) if is_stripped_subgroup_capability(*cap as u32)
        )));
        assert!(m.extensions.is_empty());

        // EntryPoint interface stripped of subgroup builtins.
        assert_eq!(m.entry_points[0].operands.len(), 3);

        // No subgroup ops remain; VectorExtractDynamic and Select emitted.
        let ops: Vec<Op> = m.functions[0].blocks[0]
            .instructions
            .iter()
            .map(|i| i.class.opcode)
            .collect();
        assert!(!ops.iter().any(|o| sg_op_kind(*o).is_some()));
        assert!(ops.contains(&Op::Select));
        assert!(ops.contains(&Op::VectorExtractDynamic));
        assert!(ops.contains(&Op::CopyObject));
    }

    #[test]
    fn single_lane_synthesizes_missing_uvec4_type() {
        let spv = build_subgroup_vs(false, true);
        let rewritten = spv_single_lane(&spv)
            .expect("rewrite ok")
            .expect("module should be rewritten");
        let m = parse_module(&rewritten).expect("valid SPIR-V");
        assert!(m
            .types_global_values
            .iter()
            .any(|i| i.class.opcode == Op::TypeVector));
    }

    #[test]
    fn single_lane_rejects_unsupported_subgroup_arith() {
        let spv = build_subgroup_vs(true, false);
        assert!(spv_single_lane(&spv).expect("no error").is_none());
    }

    #[test]
    fn flatten_sets_remaps_aux_sets_and_rejects_unknown_set() {
        let mut b = Builder::new();
        b.capability(Capability::Shader);
        b.memory_model(AddressingModel::Logical, MemoryModel::GLSL450);
        let void = b.type_void();
        let fn_ty = b.type_function(void, vec![]);
        let u32_ty = b.type_int(32, 0);
        let st_ty = b.type_struct(vec![u32_ty]);
        let ptr_ssbo = b.type_pointer(None, StorageClass::StorageBuffer, st_ty);

        let v0 = b.variable(ptr_ssbo, None, StorageClass::StorageBuffer, None);
        b.decorate(v0, Decoration::DescriptorSet, vec![Operand::LiteralBit32(0)]);
        b.decorate(v0, Decoration::Binding, vec![Operand::LiteralBit32(2)]);

        let v1 = b.variable(ptr_ssbo, None, StorageClass::StorageBuffer, None);
        b.decorate(v1, Decoration::DescriptorSet, vec![Operand::LiteralBit32(1)]);
        b.decorate(v1, Decoration::Binding, vec![Operand::LiteralBit32(3)]);

        let v2 = b.variable(ptr_ssbo, None, StorageClass::StorageBuffer, None);
        b.decorate(v2, Decoration::DescriptorSet, vec![Operand::LiteralBit32(2)]);
        b.decorate(v2, Decoration::Binding, vec![Operand::LiteralBit32(4)]);

        let f = b
            .begin_function(void, None, FunctionControl::NONE, fn_ty)
            .unwrap();
        b.begin_block(None).unwrap();
        b.ret().unwrap();
        b.end_function().unwrap();
        b.entry_point(ExecutionModel::GLCompute, f, "main", vec![]);

        let spv = words_to_bytes(&b.module().assemble());
        let flat = spv_flatten_sets(&spv).expect("flatten ok");
        let inspect: serde_json::Value =
            serde_json::from_slice(&spv_inspect_json(&flat).unwrap()).unwrap();
        let bindings = inspect["bindings"].as_array().unwrap();
        assert_eq!(bindings.len(), 3);
        assert_eq!(bindings[0]["set"], 0);
        assert_eq!(bindings[0]["binding"], 2);
        assert_eq!(bindings[1]["set"], 0);
        assert_eq!(bindings[1]["binding"], 10003);
        assert_eq!(bindings[2]["set"], 0);
        assert_eq!(bindings[2]["binding"], 11004);

        // Set 3 must error.
        let mut b2 = Builder::new();
        b2.capability(Capability::Shader);
        b2.memory_model(AddressingModel::Logical, MemoryModel::GLSL450);
        let u32_t2 = b2.type_int(32, 0);
        let st_t2 = b2.type_struct(vec![u32_t2]);
        let p2 = b2.type_pointer(None, StorageClass::StorageBuffer, st_t2);
        let bad = b2.variable(p2, None, StorageClass::StorageBuffer, None);
        b2.decorate(bad, Decoration::DescriptorSet, vec![Operand::LiteralBit32(3)]);
        b2.decorate(bad, Decoration::Binding, vec![Operand::LiteralBit32(0)]);
        let bad_spv = words_to_bytes(&b2.module().assemble());
        assert!(spv_flatten_sets(&bad_spv).is_err());
    }

    #[test]
    fn dce_removes_dead_ssa_chains_and_preserves_stores() {
        let mut b = Builder::new();
        b.capability(Capability::Shader);
        b.memory_model(AddressingModel::Logical, MemoryModel::GLSL450);
        let void = b.type_void();
        let fn_ty = b.type_function(void, vec![]);
        let u32_ty = b.type_int(32, 0);
        let ptr_priv = b.type_pointer(None, StorageClass::Private, u32_ty);
        let out_var = b.variable(ptr_priv, None, StorageClass::Private, None);
        let c1 = b.constant_bit32(u32_ty, 1);
        let c2 = b.constant_bit32(u32_ty, 2);

        let f = b
            .begin_function(void, None, FunctionControl::NONE, fn_ty)
            .unwrap();
        b.begin_block(None).unwrap();
        // Dead multi-hop chain with debug name and decoration.
        let d1 = b.i_add(u32_ty, None, c1, c2).unwrap();
        b.name(d1, "dead_sum");
        b.decorate(d1, Decoration::NoContraction, vec![]);
        let d2 = b.i_mul(u32_ty, None, d1, c2).unwrap();
        let _d3 = b.copy_object(u32_ty, None, d2).unwrap();
        // Live chain feeding OpStore.
        let live = b.i_add(u32_ty, None, c1, c1).unwrap();
        b.store(out_var, live, None, vec![]).unwrap();
        b.ret().unwrap();
        b.end_function().unwrap();
        b.entry_point(ExecutionModel::GLCompute, f, "main", vec![]);

        let spv = words_to_bytes(&b.module().assemble());
        let opt = spv_dce(&spv).expect("dce ok");
        let m = parse_module(&opt).expect("valid SPIR-V");
        let ops: Vec<Op> = m.functions[0].blocks[0]
            .instructions
            .iter()
            .map(|i| i.class.opcode)
            .collect();
        assert_eq!(ops, vec![Op::IAdd, Op::Store, Op::Return]);
        assert!(m.debug_names.is_empty());
        assert!(m.annotations.is_empty());
    }

    fn inst_words(op: u32, args: &[u32]) -> Vec<u32> {
        let mut out = Vec::with_capacity(args.len() + 1);
        out.push((((args.len() + 1) as u32) << 16) | (op & 0xffff));
        out.extend_from_slice(args);
        out
    }

    fn str_words(s: &str) -> Vec<u32> {
        let mut bytes = s.as_bytes().to_vec();
        bytes.push(0);
        while bytes.len() % 4 != 0 {
            bytes.push(0);
        }
        bytes
            .chunks_exact(4)
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect()
    }

    #[test]
    fn parse_module_rejects_truncated_string_and_bad_spec_constant_op_without_panic() {
        // Truncated OpExtension (opcode 10) claiming word_count = 100 in a 24-byte buffer.
        // Previously panicked inside rspirv::binary::Decoder::string().
        let trunc_ext = words_to_bytes(&[
            SPIRV_MAGIC,
            0x0001_0300,
            0,
            10,
            0,
            (100u32 << 16) | (Op::Extension as u32),
        ]);
        assert!(spv_inspect_json(&trunc_ext).is_err());
        assert!(spv_single_lane(&trunc_ext).is_err());
        assert!(spv_flatten_sets(&trunc_ext).is_err());
        assert!(spv_dce(&trunc_ext).is_err());

        // Zero word-count instruction must return Err.
        let zero_wc = words_to_bytes(&[SPIRV_MAGIC, 0x0001_0000, 0, 10, 0, 0x0000_0011]);
        assert!(spv_inspect_json(&zero_wc).is_err());

        // Malformed OpSpecConstantOp targeting OpConstant (43) or OpSwitch (251) must return Err.
        for bad_nested in [
            Op::Constant as u32,
            Op::SpecConstant as u32,
            Op::SpecConstantOp as u32,
            Op::Switch as u32,
        ] {
            let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0, 10, 0];
            w.extend(inst_words(Op::SpecConstantOp as u32, &[1, 2, bad_nested, 0]));
            let bytes = words_to_bytes(&w);
            assert!(
                spv_inspect_json(&bytes).is_err(),
                "nested opcode {bad_nested} should error cleanly"
            );
        }
    }

    #[test]
    fn parse_module_supports_execution_mode_id_and_preserves_header_words() {
        let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0x0008_000b, 12, 0x0000_0042];
        w.extend(inst_words(Op::Capability as u32, &[1])); // Shader
        w.extend(inst_words(Op::MemoryModel as u32, &[0, 1])); // Logical GLSL450
        let mut ep_args = vec![5, 5]; // GLCompute, %5
        ep_args.extend(str_words("main"));
        w.extend(inst_words(Op::EntryPoint as u32, &ep_args));
        w.extend(inst_words(Op::ExecutionModeId as u32, &[5, 38, 8, 8, 8])); // LocalSizeId
        w.extend(inst_words(Op::Nop as u32, &[]));
        w.extend(inst_words(Op::TypeVoid as u32, &[1]));
        w.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        w.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        w.extend(inst_words(Op::Constant as u32, &[3, 8, 1]));
        w.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        w.extend(inst_words(Op::Label as u32, &[6]));
        w.extend(inst_words(Op::Return as u32, &[]));
        w.extend(inst_words(Op::FunctionEnd as u32, &[]));

        let spv = words_to_bytes(&w);
        let inspect: serde_json::Value =
            serde_json::from_slice(&spv_inspect_json(&spv).expect("inspect ok")).unwrap();
        assert_eq!(inspect["version"], "1.3");
        assert_eq!(inspect["generator"], 0x0008_000b);

        let dce_out = spv_dce(&spv).expect("dce ok");
        let out_hdr: Vec<u32> = dce_out[..20]
            .chunks_exact(4)
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        assert_eq!(out_hdr[0], SPIRV_MAGIC);
        assert_eq!(out_hdr[1], 0x0001_0300);
        assert_eq!(out_hdr[2], 0x0008_000b);
        assert_eq!(out_hdr[3], 12);
        assert_eq!(out_hdr[4], 0x0000_0042);

        let parsed = parse_module(&dce_out).expect("reassembled valid");
        assert_eq!(parsed.execution_modes.len(), 1);
        assert_eq!(parsed.execution_modes[0].class.opcode, Op::ExecutionModeId);
    }

    #[test]
    fn dce_preserves_id_scope_and_id_memory_semantics_producers() {
        let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0, 15, 0];
        w.extend(inst_words(Op::Capability as u32, &[1]));
        w.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        let mut ep_args = vec![5, 5];
        ep_args.extend(str_words("main"));
        w.extend(inst_words(Op::EntryPoint as u32, &ep_args));
        w.extend(inst_words(Op::TypeVoid as u32, &[1]));
        w.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        w.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        w.extend(inst_words(Op::Constant as u32, &[3, 7, 3])); // Subgroup scope
        w.extend(inst_words(Op::Constant as u32, &[3, 9, 0])); // None semantics
        w.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        w.extend(inst_words(Op::Label as u32, &[6]));
        w.extend(inst_words(Op::CopyObject as u32, &[3, 8, 7])); // live IdScope producer
        w.extend(inst_words(Op::CopyObject as u32, &[3, 10, 9])); // live IdMemorySemantics producer
        w.extend(inst_words(Op::CopyObject as u32, &[3, 11, 7])); // genuinely dead
        w.extend(inst_words(Op::MemoryBarrier as u32, &[8, 10]));
        w.extend(inst_words(Op::Return as u32, &[]));
        w.extend(inst_words(Op::FunctionEnd as u32, &[]));

        let spv = words_to_bytes(&w);
        let opt = spv_dce(&spv).expect("dce ok");
        let m = parse_module(&opt).expect("valid SPIR-V");
        let res_ids: Vec<Option<u32>> = m.functions[0].blocks[0]
            .instructions
            .iter()
            .map(|i| i.result_id)
            .collect();
        assert!(res_ids.contains(&Some(8)), "IdScope producer %8 must survive");
        assert!(
            res_ids.contains(&Some(10)),
            "IdMemorySemantics producer %10 must survive"
        );
        assert!(
            !res_ids.contains(&Some(11)),
            "dead CopyObject %11 must be removed"
        );
    }

    #[test]
    fn dce_prunes_group_decorate_and_decorate_id_secondary_operands() {
        let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0, 35, 0];
        w.extend(inst_words(Op::Capability as u32, &[1]));
        w.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        let mut ep_args = vec![5, 5];
        ep_args.extend(str_words("main"));
        w.extend(inst_words(Op::EntryPoint as u32, &ep_args));
        // %30 = OpDecorationGroup; %31 = OpDecorationGroup (only dead target)
        w.extend(inst_words(Op::Decorate as u32, &[30, 19])); // NoContraction
        w.extend(inst_words(Op::DecorationGroup as u32, &[30]));
        w.extend(inst_words(Op::Decorate as u32, &[31, 19]));
        w.extend(inst_words(Op::DecorationGroup as u32, &[31]));
        w.extend(inst_words(Op::GroupDecorate as u32, &[30, 20, 22]));
        w.extend(inst_words(Op::GroupDecorate as u32, &[31, 20]));
        // OpDecorateId referencing dead %20 as secondary operand (AlignmentId = 46)
        w.extend(inst_words(
            Op::DecorateId as u32,
            &[12, Decoration::AlignmentId as u32, 20],
        ));
        w.extend(inst_words(Op::TypeVoid as u32, &[1]));
        w.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        w.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        w.extend(inst_words(Op::TypePointer as u32, &[4, 6, 3])); // Private
        w.extend(inst_words(Op::Variable as u32, &[4, 12, 6]));
        w.extend(inst_words(Op::Constant as u32, &[3, 7, 1]));
        w.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        w.extend(inst_words(Op::Label as u32, &[6]));
        w.extend(inst_words(Op::IAdd as u32, &[3, 20, 7, 7])); // dead
        w.extend(inst_words(Op::IAdd as u32, &[3, 22, 7, 7])); // live
        w.extend(inst_words(Op::Store as u32, &[12, 22]));
        w.extend(inst_words(Op::Return as u32, &[]));
        w.extend(inst_words(Op::FunctionEnd as u32, &[]));

        let spv = words_to_bytes(&w);
        let opt = spv_dce(&spv).expect("dce ok");
        let m = parse_module(&opt).expect("valid SPIR-V");

        let gd: Vec<&Instruction> = m
            .annotations
            .iter()
            .filter(|a| a.class.opcode == Op::GroupDecorate)
            .collect();
        assert_eq!(gd.len(), 1, "empty GroupDecorate for %31 should be dropped");
        assert_eq!(gd[0].operands, vec![Operand::IdRef(30), Operand::IdRef(22)]);
        assert!(
            !m.annotations
                .iter()
                .any(|a| a.class.opcode == Op::DecorateId),
            "DecorateId referencing dead %20 as secondary operand should be dropped"
        );
    }

    #[test]
    fn single_lane_prunes_bptr_group_decorate_decorate_string_and_checks_khr_and_bound() {
        // 1. Prunes OpName/OpDecorate/OpDecorateString/OpGroupDecorate on both bvar and bptr.
        let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0, 35, 0];
        w.extend(inst_words(Op::Capability as u32, &[1]));
        w.extend(inst_words(Op::Capability as u32, &[64])); // GroupNonUniformBallot
        w.extend(inst_words(
            Op::Extension as u32,
            &str_words("SPV_GOOGLE_hlsl_functionality1"),
        ));
        w.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        let mut ep_args = vec![0, 5]; // Vertex, %5
        ep_args.extend(str_words("main"));
        ep_args.push(8);
        w.extend(inst_words(Op::EntryPoint as u32, &ep_args));
        let mut name_bptr = vec![15];
        name_bptr.extend(str_words("mask_ptr"));
        w.extend(inst_words(Op::Name as u32, &name_bptr));
        w.extend(inst_words(Op::Decorate as u32, &[8, 11, 4416])); // BuiltIn SubgroupEqMask
        let mut dec_str = vec![8, 5635]; // UserSemantic
        dec_str.extend(str_words("SG_MASK"));
        w.extend(inst_words(Op::DecorateString as u32, &dec_str));
        w.extend(inst_words(Op::Decorate as u32, &[28, 19]));
        w.extend(inst_words(Op::DecorationGroup as u32, &[28]));
        w.extend(inst_words(Op::GroupDecorate as u32, &[28, 8, 15, 16]));
        w.extend(inst_words(Op::TypeVoid as u32, &[1]));
        w.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        w.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        w.extend(inst_words(Op::TypeVector as u32, &[4, 3, 4]));
        w.extend(inst_words(Op::TypePointer as u32, &[6, 1, 4])); // Input uvec4*
        w.extend(inst_words(Op::TypePointer as u32, &[7, 1, 3])); // Input uint*
        w.extend(inst_words(Op::Variable as u32, &[6, 8, 1]));
        w.extend(inst_words(Op::Constant as u32, &[3, 9, 0]));
        w.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        w.extend(inst_words(Op::Label as u32, &[10]));
        w.extend(inst_words(Op::InBoundsAccessChain as u32, &[7, 15, 8, 9]));
        w.extend(inst_words(Op::Load as u32, &[3, 16, 15]));
        w.extend(inst_words(Op::Return as u32, &[]));
        w.extend(inst_words(Op::FunctionEnd as u32, &[]));

        let rewritten = spv_single_lane(&words_to_bytes(&w))
            .expect("rewrite ok")
            .expect("should rewrite");
        let m = parse_module(&rewritten).expect("valid SPIR-V");
        assert!(m.debug_names.is_empty(), "bptr OpName %15 must be removed");
        assert!(
            !m.annotations
                .iter()
                .any(|a| a.class.opcode == Op::DecorateString),
            "bvar OpDecorateString must be removed"
        );
        let gd: Vec<&Instruction> = m
            .annotations
            .iter()
            .filter(|a| a.class.opcode == Op::GroupDecorate)
            .collect();
        assert_eq!(gd.len(), 1);
        assert_eq!(gd[0].operands, vec![Operand::IdRef(28), Operand::IdRef(16)]);

        // 2. Rejects malformed bound <= max_existing_id.
        let mut bad_bound = w.clone();
        bad_bound[3] = 10; // max ID in module is 28
        assert!(spv_single_lane(&words_to_bytes(&bad_bound)).is_err());

        // 3. Bails (Ok(None)) on KHR subgroup ops (SubgroupBallotKHR = 4421).
        let mut khr = vec![SPIRV_MAGIC, 0x0001_0300, 0, 20, 0];
        khr.extend(inst_words(Op::Capability as u32, &[1]));
        khr.extend(inst_words(Op::Capability as u32, &[4423])); // SubgroupBallotKHR
        khr.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        let mut ep2 = vec![0, 5];
        ep2.extend(str_words("main"));
        ep2.push(8);
        khr.extend(inst_words(Op::EntryPoint as u32, &ep2));
        khr.extend(inst_words(Op::Decorate as u32, &[8, 11, 41])); // SubgroupLocalInvocationId
        khr.extend(inst_words(Op::TypeVoid as u32, &[1]));
        khr.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        khr.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        khr.extend(inst_words(Op::TypeBool as u32, &[4]));
        khr.extend(inst_words(Op::TypeVector as u32, &[11, 3, 4]));
        khr.extend(inst_words(Op::TypePointer as u32, &[6, 1, 3]));
        khr.extend(inst_words(Op::Variable as u32, &[6, 8, 1]));
        khr.extend(inst_words(Op::ConstantTrue as u32, &[4, 9]));
        khr.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        khr.extend(inst_words(Op::Label as u32, &[10]));
        khr.extend(inst_words(Op::SubgroupBallotKHR as u32, &[11, 12, 9]));
        khr.extend(inst_words(Op::Return as u32, &[]));
        khr.extend(inst_words(Op::FunctionEnd as u32, &[]));
        assert!(spv_single_lane(&words_to_bytes(&khr)).expect("no error").is_none());
    }

    #[test]
    fn flatten_sets_deduplicates_descriptor_set_and_rejects_binding_collisions() {
        // 1. Duplicate DescriptorSet 1 on same ID (%8, Binding 2) -> both become 0, binding becomes 10002 once.
        let mut w = vec![SPIRV_MAGIC, 0x0001_0300, 0, 16, 0];
        w.extend(inst_words(Op::Capability as u32, &[1]));
        w.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        let mut ep = vec![5, 5];
        ep.extend(str_words("main"));
        w.extend(inst_words(Op::EntryPoint as u32, &ep));
        w.extend(inst_words(Op::Decorate as u32, &[8, 34, 1]));
        w.extend(inst_words(Op::Decorate as u32, &[8, 34, 1]));
        w.extend(inst_words(Op::Decorate as u32, &[8, 33, 2]));
        w.extend(inst_words(Op::TypeVoid as u32, &[1]));
        w.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        w.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        w.extend(inst_words(Op::TypeStruct as u32, &[4, 3]));
        w.extend(inst_words(Op::TypePointer as u32, &[6, 12, 4]));
        w.extend(inst_words(Op::Variable as u32, &[6, 8, 12]));
        w.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        w.extend(inst_words(Op::Label as u32, &[7]));
        w.extend(inst_words(Op::Return as u32, &[]));
        w.extend(inst_words(Op::FunctionEnd as u32, &[]));

        let flat = spv_flatten_sets(&words_to_bytes(&w)).expect("flatten ok");
        let parsed = parse_module(&flat).expect("valid SPIR-V");
        let ds_vals: Vec<u32> = parsed
            .annotations
            .iter()
            .filter_map(|a| match (a.operands.get(1), a.operands.get(2)) {
                (
                    Some(Operand::Decoration(Decoration::DescriptorSet)),
                    Some(Operand::LiteralBit32(v)),
                ) => Some(*v),
                _ => None,
            })
            .collect();
        assert_eq!(ds_vals, vec![0, 0]);
        let inspect: serde_json::Value =
            serde_json::from_slice(&spv_inspect_json(&flat).unwrap()).unwrap();
        assert_eq!(inspect["bindings"][0]["set"], 0);
        assert_eq!(inspect["bindings"][0]["binding"], 10002);

        // 2. Post-flatten collision: set 0 binding 10003 vs set 1 binding 3 -> Err.
        let mut c1 = vec![SPIRV_MAGIC, 0x0001_0300, 0, 16, 0];
        c1.extend(inst_words(Op::Capability as u32, &[1]));
        c1.extend(inst_words(Op::MemoryModel as u32, &[0, 1]));
        c1.extend(inst_words(Op::EntryPoint as u32, &ep));
        c1.extend(inst_words(Op::Decorate as u32, &[8, 34, 0]));
        c1.extend(inst_words(Op::Decorate as u32, &[8, 33, 10003]));
        c1.extend(inst_words(Op::Decorate as u32, &[9, 34, 1]));
        c1.extend(inst_words(Op::Decorate as u32, &[9, 33, 3]));
        c1.extend(inst_words(Op::TypeVoid as u32, &[1]));
        c1.extend(inst_words(Op::TypeFunction as u32, &[2, 1]));
        c1.extend(inst_words(Op::TypeInt as u32, &[3, 32, 0]));
        c1.extend(inst_words(Op::TypeStruct as u32, &[4, 3]));
        c1.extend(inst_words(Op::TypePointer as u32, &[6, 12, 4]));
        c1.extend(inst_words(Op::Variable as u32, &[6, 8, 12]));
        c1.extend(inst_words(Op::Variable as u32, &[6, 9, 12]));
        c1.extend(inst_words(Op::Function as u32, &[1, 5, 0, 2]));
        c1.extend(inst_words(Op::Label as u32, &[7]));
        c1.extend(inst_words(Op::Return as u32, &[]));
        c1.extend(inst_words(Op::FunctionEnd as u32, &[]));
        assert!(spv_flatten_sets(&words_to_bytes(&c1)).is_err());

        // 3. Post-flatten collision: set 1 binding 1000 (11000) vs set 2 binding 0 (11000) -> Err.
        let mut c2 = c1.clone();
        // Replace %8 set 0/10003 with set 1/1000 and %9 set 1/3 with set 2/0.
        let mut i = 5;
        while i < c2.len() {
            let wc = (c2[i] >> 16) as usize;
            let op = c2[i] & 0xffff;
            if op == Op::Decorate as u32 && wc == 4 {
                if c2[i + 1] == 8 && c2[i + 2] == 34 {
                    c2[i + 3] = 1;
                } else if c2[i + 1] == 8 && c2[i + 2] == 33 {
                    c2[i + 3] = 1000;
                } else if c2[i + 1] == 9 && c2[i + 2] == 34 {
                    c2[i + 3] = 2;
                } else if c2[i + 1] == 9 && c2[i + 2] == 33 {
                    c2[i + 3] = 0;
                }
            }
            i += wc;
        }
        assert!(spv_flatten_sets(&words_to_bytes(&c2)).is_err());
    }
}

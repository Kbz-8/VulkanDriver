//! Owned, backend-independent shader bytecode lowered from common IR.
//! The source IR may be destroyed after compilation. Executors borrow the program.

const std = @import("std");
const shader_ir = @import("shader_ir");
const bc = @import("bytecode.zig");
const RegisterAllocator = @import("RegisterAllocator.zig");

const ir = shader_ir.ir;
const ids = ir.id;
const inst_ir = ir.instruction;
const module_ir = ir.module;

pub const CompileError = error{
    InvalidConstant,
    InvalidControlFlow,
    InvalidInterface,
    InvalidOperation,
    InvalidValue,
    TooManyInstructions,
    TooManyRegisters,
    TooMuchWorkgroupMemory,
    UnsupportedOperation,
    UnsupportedType,
};

pub const InterfaceWord = struct {
    location: u32,
    component: u8,
};

pub const InterfaceBinding = struct {
    direction: module_ir.InterfaceDirection,
    semantic: module_ir.InterfaceSemantic,
    span: bc.Span,
    words: []const InterfaceWord = &.{},

    pub fn validLocation(self: InterfaceBinding) bool {
        const shader_types = @import("../../shader_types.zig");
        const location = switch (self.semantic) {
            .location => |location| location,
            else => return false,
        };
        if (location.index != 0 or self.words.len != self.span.components or self.words.len == 0)
            return false;
        if (self.span.kind == .mixed and location.interpolation != .flat)
            return false;
        for (self.words) |word| {
            if (word.location >= shader_types.max_output_locations or word.component >= 4)
                return false;
        }
        return true;
    }
};

pub const ResourceBinding = struct {
    kind: ir.types.ResourceKind,
    set: u32,
    binding: u32,
    array_element: u32,
};

pub const WorkgroupBinding = struct {
    byte_offset: u32,
    byte_size: u32,
};

pub const RegisterInit = struct {
    register: bc.Register,
    value: bc.Slot,
};

pub const ImageDimension = ir.types.ImageDimension;

pub const ImageSamplerPair = struct {
    image: ids.ResourceId,
    sampler: ids.ResourceId,
    dimension: ImageDimension,
    arrayed: bool,
    destination_kind: bc.ValueKind,
    bias: bc.Register = .invalid_register,
    grad_x: bc.Register = .invalid_register,
    grad_y: bc.Register = .invalid_register,
    offset: bc.Register = .invalid_register,
    dref: bc.Register = .invalid_register,
};

pub const ImageAccess = struct {
    resource: ids.ResourceId,
    dimension: ImageDimension,
    arrayed: bool,
    offset: bc.Register = .invalid_register,
    sample: bc.Register = .invalid_register,
};

pub const DescriptorCandidate = struct {
    array_element: u32,
    resource: ids.ResourceId,
};

pub const DescriptorArray = struct {
    candidates: []const DescriptorCandidate,
};

const Self = @This();

arena: std.heap.ArenaAllocator,
stage: module_ir.Stage,
execution_modes: module_ir.ExecutionModes = .{},
uses_atomics: bool,
uses_control_barriers: bool,
uses_derivatives: bool = false,
workgroup_memory_size: usize,
entry_pc: u32,
register_count: usize,
scratch_count: usize,
array_lengths: []const bc.ArrayLength,
descriptor_arrays: []const DescriptorArray,
image_sampler_pairs: []const ImageSamplerPair,
image_accesses: []const ImageAccess = &.{},
code: []const bc.Instruction,
/// Sorted instruction indices, one per lowered block. Synthetic programs may omit these.
block_starts: []const u32 = &.{},
edges: []const bc.Edge,
copies: []const bc.Copy,
branches: []const bc.Branch,
initializers: []const RegisterInit,
interfaces: []const ?InterfaceBinding,
resources: []const ?ResourceBinding,
workgroup_variables: []const ?WorkgroupBinding,

pub fn compile(backing_allocator: std.mem.Allocator, module: *const module_ir.Module) !Self {
    if (!module.properties.valid_cfg or !module.properties.valid_ssa)
        try ir.validator.validate(module);

    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();

    var scratch = std.heap.ArenaAllocator.init(backing_allocator);
    defer scratch.deinit();
    var lowerer = try Lowerer.init(arena.allocator(), scratch.allocator(), module);
    try lowerer.lower();
    const edges = try lowerer.resolveEdges();

    return .{
        .arena = arena,
        .stage = module.stage,
        .execution_modes = module.execution_modes,
        .uses_atomics = module.properties.uses_atomics,
        .uses_control_barriers = module.properties.uses_control_barriers,
        .workgroup_memory_size = lowerer.workgroup_memory_size,
        .entry_pc = lowerer.entry_pc,
        .register_count = lowerer.register_count,
        .scratch_count = lowerer.scratch_count,
        .array_lengths = lowerer.array_lengths.items,
        .descriptor_arrays = lowerer.descriptor_arrays.items,
        .image_sampler_pairs = lowerer.image_sampler_pairs.items,
        .image_accesses = lowerer.image_accesses.items,
        .uses_derivatives = blk: {
            for (lowerer.code.items) |instruction| {
                if (instruction.opcode.isDerivative() or (module.stage == .fragment and instruction.opcode.usesImplicitDerivatives()))
                    break :blk true;
            }
            break :blk false;
        },
        .code = lowerer.code.items,
        .block_starts = lowerer.block_starts,
        .edges = edges,
        .copies = lowerer.copies.items,
        .branches = lowerer.branches.items,
        .initializers = lowerer.initializers.items,
        .interfaces = lowerer.interfaces,
        .resources = lowerer.resources,
        .workgroup_variables = lowerer.workgroup_variables,
    };
}

pub fn deinit(self: *Self) void {
    self.arena.deinit();
    self.* = undefined;
}

pub const ResolvedEdge = struct {
    target_pc: u32,
    copies: []const bc.Copy,
};

/// Resolve an edge index from `jump_edge` or a `Branch` and check its table ranges.
pub fn resolveEdge(self: *const Self, index: u32) ?ResolvedEdge {
    if (index >= self.edges.len) return null;
    const edge = self.edges[index];
    const end = std.math.add(usize, edge.first_copy, edge.copy_count) catch return null;
    if (edge.target_pc >= self.code.len or end > self.copies.len) return null;
    return .{ .target_pc = edge.target_pc, .copies = self.copies[edge.first_copy..end] };
}

pub fn interfaceBinding(self: *const Self, variable: ids.InterfaceVariableId) ?InterfaceBinding {
    if (variable.index() >= self.interfaces.len)
        return null;
    return self.interfaces[variable.index()];
}

pub fn resourceBinding(self: *const Self, resource: ids.ResourceId) ?ResourceBinding {
    if (resource.index() >= self.resources.len)
        return null;

    return self.resources[resource.index()];
}

pub fn workgroupBinding(self: *const Self, variable: ids.WorkgroupVariableId) ?WorkgroupBinding {
    if (variable.index() >= self.workgroup_variables.len)
        return null;

    return self.workgroup_variables[variable.index()];
}

/// Whether the Soft stage dispatchers can supply and consume this interface.
pub fn hasCompatibleInterface(self: *const Self) bool {
    const stage = self.stage;
    var has_position = false;
    for (self.interfaces) |optional_binding| {
        const binding = optional_binding orelse continue;
        if (binding.span.kind == .mixed and binding.semantic != .location)
            return false;
        switch (binding.semantic) {
            .location => {
                if (stage == .compute or !binding.validLocation())
                    return false;
            },
            .builtin => |builtin| switch (stage) {
                .vertex => switch (builtin) {
                    .vertex_index, .instance_index => if (binding.direction != .input or binding.span.components != 1 or
                        (binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer)) return false,
                    .position => {
                        if (binding.direction != .output or binding.span.kind != .floating or binding.span.components != 4)
                            return false;
                        has_position = true;
                    },
                    .point_size => if (binding.direction != .output or binding.span.kind != .floating or binding.span.components != 1)
                        return false,
                    else => return false,
                },
                .compute => switch (builtin) {
                    .device_index => return true,
                    .global_invocation_id,
                    .local_invocation_id,
                    .workgroup_id,
                    .num_workgroups,
                    .workgroup_size,
                    => if (binding.direction != .input or binding.span.kind != .unsigned_integer or binding.span.components != 3)
                        return false,
                    .local_invocation_index => if (binding.direction != .input or binding.span.kind != .unsigned_integer or binding.span.components != 1)
                        return false,
                    else => return false,
                },
                .fragment => switch (builtin) {
                    .frag_coord => if (binding.direction != .input or binding.span.kind != .floating or binding.span.components != 4)
                        return false,
                    .front_facing => if (binding.direction != .input or binding.span.kind != .boolean or binding.span.components != 1)
                        return false,
                    .point_coord => if (binding.direction != .input or binding.span.kind != .floating or binding.span.components != 2)
                        return false,
                    .sample_id => if (binding.direction != .input or binding.span.components != 1 or
                        (binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer)) return false,
                    .frag_depth => if (binding.direction != .output or binding.span.kind != .floating or binding.span.components != 1)
                        return false,
                    .sample_mask => if (binding.span.components != 1 or (binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer))
                        return false,
                    else => return false,
                },
            },
        }
    }
    return stage != .vertex or has_position;
}

const Lowerer = struct {
    const PendingEdge = struct {
        target: ids.BlockId,
        first_copy: u32,
        copy_count: u16,
    };

    allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    module: *const module_ir.Module,
    function: *const module_ir.Function,
    entry_block: ids.BlockId,
    values: []?bc.Span,
    interfaces: []?InterfaceBinding,
    resources: []?ResourceBinding,
    workgroup_variables: []?WorkgroupBinding,
    block_pcs: []?u32,
    block_starts: []u32,
    register_count: usize = 0,
    scratch_count: usize = 0,
    entry_pc: u32 = 0,
    workgroup_memory_size: usize = 0,
    array_lengths: std.ArrayList(bc.ArrayLength) = .empty,
    descriptor_arrays: std.ArrayList(DescriptorArray) = .empty,
    image_sampler_pairs: std.ArrayList(ImageSamplerPair) = .empty,
    image_accesses: std.ArrayList(ImageAccess) = .empty,
    code: std.ArrayList(bc.Instruction) = .empty,
    edges: std.ArrayList(PendingEdge) = .empty,
    copies: std.ArrayList(bc.Copy) = .empty,
    branches: std.ArrayList(bc.Branch) = .empty,
    initializers: std.ArrayList(RegisterInit) = .empty,

    fn init(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, module: *const module_ir.Module) !Lowerer {
        const entry_id = module.entry_point orelse return CompileError.InvalidControlFlow;
        const function = module.functions.get(entry_id) orelse return CompileError.InvalidControlFlow;
        const entry_block = function.entry_block orelse return CompileError.InvalidControlFlow;

        if (function.parameters.items.len != 0)
            return CompileError.UnsupportedOperation;

        const values = try scratch_allocator.alloc(?bc.Span, module.values.entries.items.len);
        @memset(values, null);

        const interfaces = try allocator.alloc(?InterfaceBinding, module.interface_variables.entries.items.len);
        @memset(interfaces, null);

        const resources = try allocator.alloc(?ResourceBinding, module.resources.entries.items.len);
        for (module.resources.entries.items, resources) |entry, *binding| {
            binding.* = if (entry) |resource| .{
                .kind = resource.kind,
                .set = resource.set,
                .binding = resource.binding,
                .array_element = resource.array_element,
            } else null;
        }

        const workgroup_variables = try allocator.alloc(?WorkgroupBinding, module.workgroup_variables.entries.items.len);
        @memset(workgroup_variables, null);

        var workgroup_memory_size: usize = 0;
        for (module.workgroup_variables.entries.items, workgroup_variables) |entry, *binding| {
            const variable = entry orelse continue;
            const byte_size = try typeByteSize(module, variable.type);

            if (workgroup_memory_size > std.math.maxInt(u32) or byte_size > std.math.maxInt(u32))
                return CompileError.TooMuchWorkgroupMemory;

            binding.* = .{ .byte_offset = @intCast(workgroup_memory_size), .byte_size = @intCast(byte_size) };
            workgroup_memory_size = std.math.add(usize, workgroup_memory_size, byte_size) catch return CompileError.TooMuchWorkgroupMemory;
        }

        const block_pcs = try scratch_allocator.alloc(?u32, module.blocks.entries.items.len);
        @memset(block_pcs, null);

        return .{
            .allocator = allocator,
            .scratch_allocator = scratch_allocator,
            .module = module,
            .function = function,
            .entry_block = entry_block,
            .values = values,
            .interfaces = interfaces,
            .resources = resources,
            .workgroup_variables = workgroup_variables,
            .workgroup_memory_size = workgroup_memory_size,
            .block_pcs = block_pcs,
            .block_starts = try allocator.alloc(u32, function.blocks.items.len),
        };
    }

    fn lower(self: *Lowerer) !void {
        const live = try ValueLiveness.compute(self.scratch_allocator, self.module, self.function);
        for (self.module.values.entries.items, 0..) |entry, index| {
            const value = entry orelse continue;
            if (!live[index]) continue;
            self.values[index] = switch (value.definition) {
                .constant, .undef => try self.allocate(value.type),
                .instruction, .block_parameter => try self.shape(value.type),
                .function_parameter => return CompileError.UnsupportedOperation,
            };
        }
        for (self.module.interface_variables.entries.items, 0..) |entry, index| {
            const variable = entry orelse continue;
            self.interfaces[index] = .{
                .direction = variable.direction,
                .semantic = variable.semantic,
                .span = try self.allocate(variable.type),
                .words = switch (variable.semantic) {
                    .location => |location| try self.interfaceWords(variable.type, location.location, location.component),
                    .builtin => &.{},
                },
            };
        }
        self.register_count = try RegisterAllocator.run(self.scratch_allocator, self.module, self.function, self.values, self.register_count);
        try self.initializeConstants();

        for (self.function.blocks.items, self.block_starts) |block_id, *start| {
            const block = self.module.blocks.get(block_id) orelse return CompileError.InvalidControlFlow;
            start.* = try u32Index(self.code.items.len);
            self.block_pcs[block_id.index()] = start.*;
            for (block.instructions.items) |instruction_id| {
                const instruction = self.module.instructions.get(instruction_id) orelse return CompileError.InvalidOperation;
                if (!instruction.operation.hasSideEffects()) {
                    const result = instruction.result orelse continue;
                    if (!live[result.index()]) continue;
                }
                try self.lowerInstruction(instruction);
            }
            try self.lowerTerminator(block.terminator orelse return CompileError.InvalidControlFlow);
        }

        self.entry_pc = self.block_pcs[self.entry_block.index()] orelse return CompileError.InvalidControlFlow;
    }

    fn resolveEdges(self: *const Lowerer) ![]const bc.Edge {
        const edges = try self.allocator.alloc(bc.Edge, self.edges.items.len);
        for (self.edges.items, edges) |pending, *edge| {
            edge.* = .{
                .target_pc = self.block_pcs[pending.target.index()] orelse return CompileError.InvalidControlFlow,
                .first_copy = pending.first_copy,
                .copy_count = pending.copy_count,
            };
        }
        return edges;
    }

    fn interfaceWords(self: *Lowerer, type_id: ids.TypeId, location: u32, component: u8) ![]const InterfaceWord {
        var words: std.ArrayList(InterfaceWord) = .empty;
        _ = try self.appendInterfaceWords(type_id, location, component, &words);
        return words.items;
    }

    fn appendInterfaceWords(self: *Lowerer, type_id: ids.TypeId, location: u32, component: u8, words: *std.ArrayList(InterfaceWord)) (CompileError || std.mem.Allocator.Error)!u32 {
        const ty = self.module.types.get(type_id) orelse return CompileError.UnsupportedType;
        var next = location;
        switch (ty.*) {
            .array => |array| {
                for (0..array.length) |_| next = try self.appendInterfaceWords(array.element_type, next, component, words);
            },
            .matrix => |matrix| {
                for (0..matrix.column_count) |_| next = try self.appendInterfaceWords(matrix.element_type, next, component, words);
            },
            .structure => |structure| {
                for (structure.members) |member| next = try self.appendInterfaceWords(member, next, component, words);
            },
            .boolean, .integer, .floating, .vector => {
                const shape_info = try self.shape(type_id);
                if (component >= 4 or @as(u16, component) + shape_info.components > 4)
                    return CompileError.InvalidInterface;
                for (0..shape_info.components) |word| try words.append(self.allocator, .{
                    .location = location,
                    .component = @intCast(@as(usize, component) + word),
                });
                next = std.math.add(u32, location, 1) catch return CompileError.InvalidInterface;
            },
            else => return CompileError.UnsupportedType,
        }
        return next;
    }

    fn shape(self: *Lowerer, type_id: ids.TypeId) CompileError!bc.Span {
        const ty = self.module.types.get(type_id) orelse return CompileError.UnsupportedType;
        var components: u8 = 1;
        const kind: bc.ValueKind = switch (ty.*) {
            .boolean => .boolean,
            .integer => |integer| if (integer.bits > 0 and integer.bits <= @bitSizeOf(bc.Slot))
                if (integer.signedness == .signed) .signed_integer else .unsigned_integer
            else
                return CompileError.UnsupportedType,

            .floating => |floating| if (floating.bits == 16 or floating.bits == 32 or floating.bits == 64)
                .floating
            else
                return CompileError.UnsupportedType,

            .vector => |vector| blk: {
                const element = self.module.types.get(vector.element_type) orelse return CompileError.UnsupportedType;
                components = vector.length;
                break :blk switch (element.*) {
                    .boolean => .boolean,
                    .integer => |integer| if (integer.bits > 0 and integer.bits <= @bitSizeOf(bc.Slot))
                        if (integer.signedness == .signed) .signed_integer else .unsigned_integer
                    else
                        return CompileError.UnsupportedType,
                    .floating => |floating| if (floating.bits == 16 or floating.bits == 32 or floating.bits == 64) .floating else return CompileError.UnsupportedType,
                    else => return CompileError.UnsupportedType,
                };
            },
            .matrix => |matrix| blk: {
                const column = try self.shape(matrix.element_type);
                components = std.math.mul(u8, column.components, matrix.column_count) catch return CompileError.UnsupportedType;
                break :blk column.kind;
            },
            .array => |array| blk: {
                const element = try self.shape(array.element_type);
                components = if (element.components == 0) 0 else std.math.mul(u8, element.components, std.math.cast(u8, array.length) orelse return CompileError.UnsupportedType) catch return CompileError.UnsupportedType;
                break :blk element.kind;
            },
            .structure => |structure| blk: {
                components = 0;
                var aggregate_kind: bc.ValueKind = .mixed;
                for (structure.members) |member_type| {
                    const member = try self.shape(member_type);
                    if (member.components == 0) continue;
                    if (components == 0)
                        aggregate_kind = member.kind
                    else if (member.kind != aggregate_kind)
                        aggregate_kind = .mixed;
                    components = std.math.add(u8, components, member.components) catch return CompileError.UnsupportedType;
                }
                break :blk aggregate_kind;
            },
            else => return CompileError.UnsupportedType,
        };
        return .{ .base = .invalid_register, .components = components, .kind = kind };
    }

    fn allocate(self: *Lowerer, type_id: ids.TypeId) !bc.Span {
        const layout = try self.shape(type_id);
        if (layout.components == 0) return layout;
        const components = layout.components;
        const kind = layout.kind;
        const end = std.math.add(usize, self.register_count, components) catch return CompileError.TooManyRegisters;

        if (end > @backingInt(bc.Register.invalid_register))
            return CompileError.TooManyRegisters;

        const allocated: bc.Span = .{ .base = @fromBackingInt(@intCast(self.register_count)), .components = components, .kind = kind };
        self.register_count = end;
        return allocated;
    }

    fn initializeConstants(self: *Lowerer) !void {
        for (self.module.values.entries.items, self.values) |entry, destination| {
            const value = entry orelse continue;
            const span_value = destination orelse continue;
            if (value.definition == .constant)
                try self.initializeConstant(span_value, value.definition.constant);
        }
    }

    fn initializeConstant(self: *Lowerer, destination: bc.Span, constant_id: ids.ConstantId) !void {
        const constant = self.module.constants.get(constant_id) orelse return CompileError.InvalidConstant;
        if (destination.components == 0) return;
        switch (constant.value) {
            .boolean => |value| {
                if (destination.components != 1 or destination.kind != .boolean)
                    return CompileError.InvalidConstant;

                try self.initializers.append(self.allocator, .{ .register = destination.base, .value = @intFromBool(value) });
            },
            .integer_bits, .float_bits => |value| {
                if (destination.components != 1)
                    return CompileError.InvalidConstant;

                try self.initializers.append(self.allocator, .{ .register = destination.base, .value = value });
            },
            .null, .undef => for (0..destination.components) |component|
                try self.initializers.append(self.allocator, .{ .register = try offset(destination.base, component), .value = 0 }),
            .composite => |elements| {
                var component: usize = 0;
                for (elements) |element| {
                    const child = self.module.constants.get(element) orelse return CompileError.InvalidConstant;
                    var layout = try self.shape(child.type);
                    if (layout.components == 0) continue;
                    if ((destination.kind != .mixed and layout.kind != destination.kind) or component + layout.components > destination.components)
                        return CompileError.InvalidConstant;
                    layout.base = try offset(destination.base, component);
                    try self.initializeConstant(layout, element);
                    component += layout.components;
                }
                if (component != destination.components) return CompileError.InvalidConstant;
            },
        }
    }

    fn lowerInstruction(self: *Lowerer, instruction: *const inst_ir.Instruction) !void {
        self.lowerInstructionInner(instruction) catch |err| {
            if (instruction.source) |source|
                source.reportError("software lowering", err);
            return err;
        };
    }

    fn lowerInstructionInner(self: *Lowerer, instruction: *const inst_ir.Instruction) !void {
        const result = if (instruction.result) |id| try self.span(id) else null;
        if (result) |dst| {
            if (dst.components == 0) return;
        }
        switch (instruction.operation) {
            .unary => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const src = try self.span(op.operand);
                const bits = try self.valueScalarBits(op.operand);

                if (op.opcode == .is_inf or op.opcode == .is_nan) {
                    if (dst.kind != .boolean or src.kind != .floating or dst.components != src.components)
                        return CompileError.InvalidOperation;

                    try self.emitTyped(if (op.opcode == .is_inf) .is_inf else .is_nan, dst.components, dst.base, src.base, .invalid_register, .invalid_register, 0, bits);
                    return;
                }

                if (op.opcode == .bit_count or op.opcode == .bit_reverse) {
                    if (!isIntegerKind(dst.kind) or !isIntegerKind(src.kind) or dst.components != src.components or try self.valueScalarBits(instruction.result.?) != bits)
                        return CompileError.InvalidOperation;
                    try self.emitTyped(if (op.opcode == .bit_count) .bit_count else .bit_reverse, dst.components, dst.base, src.base, .invalid_register, .invalid_register, 0, bits);
                    return;
                }

                if (op.opcode == .find_lsb or op.opcode == .find_s_msb or op.opcode == .find_u_msb) {
                    if (!isIntegerKind(dst.kind) or !isIntegerKind(src.kind) or dst.components != src.components or
                        try self.valueScalarBits(instruction.result.?) != 32)
                        return CompileError.InvalidOperation;

                    const source_bits = try self.valueScalarBits(op.operand);

                    if (source_bits != 8 and source_bits != 16 and source_bits != 32 and source_bits != 64)
                        return CompileError.InvalidOperation;

                    const opcode: bc.Opcode = switch (op.opcode) {
                        .find_lsb => .find_lsb,
                        .find_s_msb => .find_s_msb,
                        .find_u_msb => .find_u_msb,
                        else => unreachable,
                    };

                    try self.emitTyped(opcode, dst.components, dst.base, src.base, .invalid_register, .invalid_register, 0, source_bits);
                    return;
                }

                const opcode: bc.Opcode = switch (op.opcode) {
                    .acos => if (dst.kind == .floating) .acos else return CompileError.InvalidOperation,
                    .acosh => if (dst.kind == .floating) .acosh else return CompileError.InvalidOperation,
                    .asin => if (dst.kind == .floating) .asin else return CompileError.InvalidOperation,
                    .asinh => if (dst.kind == .floating) .asinh else return CompileError.InvalidOperation,
                    .atan => if (dst.kind == .floating) .atan else return CompileError.InvalidOperation,
                    .atanh => if (dst.kind == .floating) .atanh else return CompileError.InvalidOperation,
                    .bit_count => if (isIntegerKind(dst.kind)) .bit_count else return CompileError.InvalidOperation,
                    .bit_reverse => if (isIntegerKind(dst.kind)) .bit_reverse else return CompileError.InvalidOperation,
                    .bitwise_not => if (dst.kind == .signed_integer or dst.kind == .unsigned_integer) .bitwise_not else return CompileError.InvalidOperation,
                    .ceil => if (dst.kind == .floating) .ceil else return CompileError.InvalidOperation,
                    .cos => if (dst.kind == .floating) .cos else return CompileError.InvalidOperation,
                    .cosh => if (dst.kind == .floating) .cosh else return CompileError.InvalidOperation,
                    .d_pdx => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdx else return CompileError.InvalidOperation,
                    .d_pdx_coarse => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdx_coarse else return CompileError.InvalidOperation,
                    .d_pdx_fine => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdx_fine else return CompileError.InvalidOperation,
                    .d_pdy => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdy else return CompileError.InvalidOperation,
                    .d_pdy_coarse => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdy_coarse else return CompileError.InvalidOperation,
                    .d_pdy_fine => if (dst.kind == .floating and self.module.stage == .fragment) .d_pdy_fine else return CompileError.InvalidOperation,
                    .exp => if (dst.kind == .floating) .exp else return CompileError.InvalidOperation,
                    .exp2 => if (dst.kind == .floating) .exp2 else return CompileError.InvalidOperation,
                    .float_absolute => if (dst.kind == .floating) .float_absolute else return CompileError.InvalidOperation,

                    .floor => if (dst.kind == .floating) .floor else return CompileError.InvalidOperation,
                    .fwidth => if (dst.kind == .floating and self.module.stage == .fragment) .fwidth else return CompileError.InvalidOperation,
                    .fwidth_coarse => if (dst.kind == .floating and self.module.stage == .fragment) .fwidth_coarse else return CompileError.InvalidOperation,
                    .fwidth_fine => if (dst.kind == .floating and self.module.stage == .fragment) .fwidth_fine else return CompileError.InvalidOperation,
                    .integer_absolute => if (isIntegerKind(dst.kind)) .integer_absolute else return CompileError.InvalidOperation,

                    .inverse_sqrt => if (dst.kind == .floating) .inverse_sqrt else return CompileError.InvalidOperation,
                    .log => if (dst.kind == .floating) .log else return CompileError.InvalidOperation,
                    .log2 => if (dst.kind == .floating) .log2 else return CompileError.InvalidOperation,
                    .logical_not => if (dst.kind == .boolean) .logical_not else return CompileError.InvalidOperation,
                    .negate => switch (dst.kind) {
                        .signed_integer, .unsigned_integer => .negate_i32,
                        .floating => .negate_f32,
                        else => return CompileError.InvalidOperation,
                    },

                    .round => if (dst.kind == .floating) .round else return CompileError.InvalidOperation,
                    .sin => if (dst.kind == .floating) .sin else return CompileError.InvalidOperation,
                    .sinh => if (dst.kind == .floating) .sinh else return CompileError.InvalidOperation,
                    .sqrt => if (dst.kind == .floating) .sqrt else return CompileError.InvalidOperation,
                    .tan => if (dst.kind == .floating) .tan else return CompileError.InvalidOperation,
                    .tanh => if (dst.kind == .floating) .tanh else return CompileError.InvalidOperation,
                    .trunc => if (dst.kind == .floating) .trunc else return CompileError.InvalidOperation,
                    else => return CompileError.UnsupportedOperation,
                };
                if (!dst.sameShape(src))
                    return CompileError.InvalidOperation;
                try self.emitTyped(opcode, dst.components, dst.base, src.base, .invalid_register, .invalid_register, 0, bits);
            },
            .binary => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const lhs = try self.span(op.lhs);
                const rhs = try self.span(op.rhs);
                if (op.opcode == .vector_extract_dynamic) {
                    if (dst.components != 1 or dst.kind != lhs.kind or !isScalarInteger(rhs))
                        return CompileError.InvalidOperation;
                    try self.emit(.vector_extract_dynamic, lhs.components, dst.base, lhs.base, rhs.base, .invalid_register, 0);
                    return;
                }
                const opcode = try binaryOpcode(op.opcode, dst.kind);
                const bits = try self.valueScalarBits(op.lhs);

                if (op.opcode == .dot) {
                    if (dst.kind != .floating or dst.components != 1 or lhs.kind != .floating or
                        lhs.components < 2 or !lhs.sameShape(rhs))
                        return CompileError.InvalidOperation;
                    try self.emitTyped(opcode, lhs.components, dst.base, lhs.base, rhs.base, .invalid_register, 0, bits);
                    return;
                }

                if (isExtendedBinaryOpcode(op.opcode)) {
                    const result_components = std.math.mul(u8, lhs.components, 2) catch return CompileError.InvalidOperation;
                    if (!lhs.sameShape(rhs) or lhs.kind != dst.kind or dst.components != result_components)
                        return CompileError.InvalidOperation;
                    try self.emitTyped(opcode, lhs.components, dst.base, lhs.base, rhs.base, .invalid_register, 0, bits);
                    return;
                }

                switch (op.opcode) {
                    .ldexp => {
                        if (!dst.sameShape(lhs) or !isIntegerKind(rhs.kind) or dst.components != rhs.components)
                            return CompileError.InvalidOperation;
                        const exponent_bits = try self.valueScalarBits(op.rhs);
                        try self.emitTyped(opcode, dst.components, dst.base, lhs.base, rhs.base, .invalid_register, exponent_bits, bits);
                    },
                    .shift_left,
                    .logical_shift_right,
                    .arithmetic_shift_right,
                    => {
                        if (!dst.sameShape(lhs) or !isIntegerKind(rhs.kind) or dst.components != rhs.components)
                            return CompileError.InvalidOperation;
                        try self.emitTyped(opcode, dst.components, dst.base, lhs.base, rhs.base, .invalid_register, 0, bits);
                    },
                    else => {
                        if (!dst.sameShape(lhs) or !dst.sameShape(rhs))
                            return CompileError.InvalidOperation;
                        try self.emitTyped(opcode, dst.components, dst.base, lhs.base, rhs.base, .invalid_register, 0, bits);
                    },
                }
            },
            .ternary => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const first = try self.span(op.first);
                const second = try self.span(op.second);
                const third = try self.span(op.third);

                if (!dst.sameShape(first) or !dst.sameShape(second) or !dst.sameShape(third))
                    return CompileError.InvalidOperation;

                const opcode = try ternaryOpcode(op.opcode, dst.kind);
                const bits = try self.valueScalarBits(op.first);
                try self.emitTyped(opcode, dst.components, dst.base, first.base, second.base, third.base, 0, bits);
            },
            .compare => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const lhs = try self.span(op.lhs);
                const rhs = try self.span(op.rhs);

                const bits = try self.valueScalarBits(op.lhs);
                const same_integer_shape = isIntegerKind(lhs.kind) and isIntegerKind(rhs.kind) and lhs.components == rhs.components and bits == try self.valueScalarBits(op.rhs);

                if (dst.kind != .boolean or dst.components != lhs.components or (!lhs.sameShape(rhs) and !same_integer_shape))
                    return CompileError.InvalidOperation;

                try self.emitTyped(try compareOpcode(op.opcode, lhs.kind), dst.components, dst.base, lhs.base, rhs.base, .invalid_register, 0, bits);
            },
            .select => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const condition = try self.span(op.condition);
                const yes = try self.span(op.true_value);
                const no = try self.span(op.false_value);

                if (condition.kind != .boolean or
                    (condition.components != 1 and condition.components != dst.components) or
                    !dst.sameShape(yes) or !dst.sameShape(no))
                    return CompileError.InvalidOperation;

                const component_wise_condition = condition.components != 1;
                try self.emit(.select, dst.components, dst.base, condition.base, yes.base, no.base, @intFromBool(component_wise_condition));
            },
            .bitcast => |id| {
                const dst = result orelse return CompileError.InvalidOperation;
                const src = try self.span(id);

                if (dst.components != src.components)
                    return CompileError.UnsupportedOperation;

                try self.emitCopy(dst, src);
            },
            .convert => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const src = try self.span(op.operand);
                if (dst.components != src.components)
                    return CompileError.InvalidOperation;

                const opcode: bc.Opcode = switch (op.opcode) {
                    .float_to_signed => if (dst.kind == .signed_integer and src.kind == .floating) .float_to_signed else return CompileError.InvalidOperation,
                    .float_to_unsigned => if (dst.kind == .unsigned_integer and src.kind == .floating) .float_to_unsigned else return CompileError.InvalidOperation,
                    .signed_to_float => if (dst.kind == .floating and isIntegerKind(src.kind)) .signed_to_float else return CompileError.InvalidOperation,
                    .unsigned_to_float => if (dst.kind == .floating and isIntegerKind(src.kind)) .unsigned_to_float else return CompileError.InvalidOperation,
                    .signed_convert => if (isIntegerKind(dst.kind) and isIntegerKind(src.kind)) .signed_convert else return CompileError.InvalidOperation,
                    .unsigned_convert => if (isIntegerKind(dst.kind) and isIntegerKind(src.kind)) .unsigned_convert else return CompileError.InvalidOperation,
                    .float_convert => if (dst.kind == .floating and src.kind == .floating) .float_convert else return CompileError.InvalidOperation,
                };
                const src_bits = try self.valueScalarBits(op.operand);
                const dst_bits = try self.valueScalarBits(instruction.result.?);
                if (op.opcode == .signed_convert or op.opcode == .unsigned_convert or op.opcode == .float_convert) {
                    try self.emitTyped(opcode, dst.components, dst.base, src.base, .invalid_register, .invalid_register, src_bits, dst_bits);
                    return;
                }
                const float_bits = if (src.kind == .floating) src_bits else dst_bits;
                const integer_bits = if (src.kind == .floating) dst_bits else src_bits;
                try self.emitTyped(opcode, dst.components, dst.base, src.base, .invalid_register, .invalid_register, integer_bits, float_bits);
            },
            .composite_construct => |op| {
                const dst = result orelse return CompileError.InvalidOperation;

                var component: usize = 0;
                for (op.elements) |id| {
                    const src = try self.span(id);
                    if (src.components == 0) continue;
                    if ((dst.kind != .mixed and src.kind != dst.kind) or component + src.components > dst.components)
                        return CompileError.InvalidOperation;
                    try self.emit(.copy, src.components, try offset(dst.base, component), src.base, .invalid_register, .invalid_register, 0);
                    component += src.components;
                }
                if (component != dst.components) return CompileError.InvalidOperation;
            },
            .composite_extract => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const src = try self.span(op.composite);

                var type_id = self.module.typeOf(op.composite) orelse return CompileError.InvalidValue;
                var component: usize = 0;
                for (op.indices) |index| {
                    const ty = self.module.types.get(type_id) orelse return CompileError.UnsupportedType;
                    switch (ty.*) {
                        .vector => |vector| {
                            if (index >= vector.length) return CompileError.InvalidOperation;
                            const layout = try self.shape(vector.element_type);
                            component += @as(usize, index) * layout.components;
                            type_id = vector.element_type;
                        },
                        .matrix => |matrix| {
                            if (index >= matrix.column_count) return CompileError.InvalidOperation;
                            const layout = try self.shape(matrix.element_type);
                            component += @as(usize, index) * layout.components;
                            type_id = matrix.element_type;
                        },
                        .array => |array| {
                            if (index >= array.length) return CompileError.InvalidOperation;
                            const layout = try self.shape(array.element_type);
                            component += @as(usize, index) * layout.components;
                            type_id = array.element_type;
                        },
                        .structure => |structure| {
                            if (index >= structure.members.len) return CompileError.InvalidOperation;
                            for (structure.members[0..index]) |member_type|
                                component += (try self.shape(member_type)).components;
                            type_id = structure.members[index];
                        },
                        else => return CompileError.UnsupportedType,
                    }
                }
                const layout = try self.shape(type_id);
                if (!dst.sameShape(layout) or component + dst.components > src.components)
                    return CompileError.InvalidOperation;
                try self.emit(.copy, dst.components, dst.base, try offset(src.base, component), .invalid_register, .invalid_register, 0);
            },
            .load_interface => |op| {
                if (op.element_index != null)
                    return CompileError.UnsupportedOperation;

                const dst = result orelse return CompileError.InvalidOperation;
                const binding = self.interfaceFor(op.variable) orelse return CompileError.InvalidInterface;

                if (binding.direction != .input or !dst.sameShape(binding.span))
                    return CompileError.InvalidInterface;

                try self.emitCopy(dst, binding.span);
            },
            .store_interface => |op| {
                if (op.element_index != null)
                    return CompileError.UnsupportedOperation;

                const binding = self.interfaceFor(op.variable) orelse return CompileError.InvalidInterface;
                const src = try self.span(op.value);

                if (binding.direction != .output or !binding.span.sameShape(src))
                    return CompileError.InvalidInterface;

                try self.emitCopy(binding.span, src);
            },
            .load_buffer => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                const descriptor_index, const resource = try self.bufferAccess(op.resource, op.descriptor_index, false);
                const bits = try scalarBits(self.module, self.module.typeOf(instruction.result.?) orelse return CompileError.InvalidValue);
                try self.emitTyped(.load_buffer, dst.components, dst.base, byte_offset, descriptor_index, .invalid_register, resource, bits);
            },
            .load_push_constant => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                const bits = try scalarBits(self.module, self.module.typeOf(instruction.result.?) orelse return CompileError.InvalidValue);
                try self.emitTyped(.load_push_constant, dst.components, dst.base, byte_offset, .invalid_register, .invalid_register, 0, bits);
            },
            .store_buffer => |op| {
                if (result != null)
                    return CompileError.InvalidOperation;

                const src = try self.span(op.value);
                if (src.components == 0) return;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                const descriptor_index, const resource = try self.bufferAccess(op.resource, op.descriptor_index, true);
                const bits = try scalarBits(self.module, self.module.typeOf(op.value) orelse return CompileError.InvalidValue);
                try self.emitTyped(.store_buffer, src.components, src.base, byte_offset, descriptor_index, .invalid_register, resource, bits);
            },
            .load_workgroup => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                _ = try self.workgroupVariable(op.variable);
                const bits = try self.valueScalarBits(instruction.result.?);
                try self.emitTyped(.load_workgroup, dst.components, dst.base, byte_offset, .invalid_register, .invalid_register, @backingInt(op.variable), bits);
            },
            .store_workgroup => |op| {
                if (result != null)
                    return CompileError.InvalidOperation;

                const src = try self.span(op.value);
                if (src.components == 0) return;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                _ = try self.workgroupVariable(op.variable);
                const bits = try self.valueScalarBits(op.value);
                try self.emitTyped(.store_workgroup, src.components, src.base, byte_offset, .invalid_register, .invalid_register, @backingInt(op.variable), bits);
            },
            .image_read => |op| try self.lowerImageRead(result orelse return CompileError.InvalidOperation, op.resource, op.coordinate, null, null, op.sample, op.dimension, op.arrayed, false),
            .image_query_lod => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const coordinate = try self.span(op.coordinate);
                if (self.module.stage != .fragment or op.dimension == .buffer or
                    (op.arrayed and op.dimension == .three_d) or dst.kind != .floating or dst.components != 2 or
                    coordinate.kind != .floating or coordinate.components != spatialImageComponents(op.dimension) or
                    try scalarBits(self.module, self.module.typeOf(instruction.result.?).?) != 32 or
                    try scalarBits(self.module, self.module.typeOf(op.coordinate).?) != 32)
                    return CompileError.InvalidOperation;

                _ = try self.sampledImage(op.image);
                _ = try self.sampler(op.sampler);

                const pair = try u32Index(self.image_sampler_pairs.items.len);

                try self.image_sampler_pairs.append(self.allocator, .{
                    .image = op.image,
                    .sampler = op.sampler,
                    .dimension = op.dimension,
                    .arrayed = op.arrayed,
                    .destination_kind = dst.kind,
                });

                try self.emit(.image_query_lod, 2, dst.base, coordinate.base, .invalid_register, .invalid_register, pair);
            },
            .image_query_levels => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                if (!isScalarInteger(dst) or try scalarBits(self.module, self.module.typeOf(instruction.result.?).?) != 32)
                    return CompileError.InvalidOperation;

                _ = try self.sampledImage(op.resource);
                try self.emit(.image_query_levels, 1, dst.base, .invalid_register, .invalid_register, .invalid_register, @backingInt(op.resource));
            },
            .image_query_samples => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                if (!isScalarInteger(dst) or try scalarBits(self.module, self.module.typeOf(instruction.result.?).?) != 32)
                    return CompileError.InvalidOperation;

                _ = try self.sampledImage(op.resource);
                try self.emit(.image_query_samples, 1, dst.base, .invalid_register, .invalid_register, .invalid_register, @backingInt(op.resource));
            },
            .image_size_query_lod => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const lod = try self.span(op.lod);

                const components: u8 = (switch (op.dimension) {
                    .one_d => @as(u8, 1),
                    .two_d, .cube => @as(u8, 2),
                    .three_d => @as(u8, 3),
                    .buffer => return CompileError.InvalidOperation,
                }) + @intFromBool(op.arrayed);

                if ((op.arrayed and op.dimension == .three_d) or !isIntegerKind(dst.kind) or
                    dst.components != components or !isScalarInteger(lod))
                    return CompileError.InvalidOperation;

                if (try scalarBits(self.module, self.module.typeOf(instruction.result.?).?) != 32 or
                    try scalarBits(self.module, self.module.typeOf(op.lod).?) != 32)
                    return CompileError.InvalidOperation;

                if (op.resource.index() >= self.resources.len)
                    return CompileError.InvalidOperation;

                const resource = self.resources[op.resource.index()] orelse return CompileError.InvalidOperation;
                if (resource.kind != .sampled_image and resource.kind != .storage_image)
                    return CompileError.InvalidOperation;

                const access = try u32Index(self.image_accesses.items.len);

                try self.image_accesses.append(self.allocator, .{
                    .resource = op.resource,
                    .dimension = op.dimension,
                    .arrayed = op.arrayed,
                });

                try self.emit(.image_size_query_lod, components, dst.base, lod.base, .invalid_register, .invalid_register, access);
            },
            .image_fetch => |op| try self.lowerImageRead(
                result orelse return CompileError.InvalidOperation,
                op.resource,
                op.coordinate,
                op.lod,
                op.offset,
                null,
                op.dimension,
                op.arrayed,
                true,
            ),
            .image_gather => |op| {
                try self.lowerImageGather(
                    result orelse return CompileError.InvalidOperation,
                    op.image,
                    op.sampler,
                    op.coordinate,
                    op.component,
                    op.dimension,
                    op.arrayed,
                );
            },
            .image_sample_explicit_lod => |op| {
                try self.lowerImageSample(
                    result orelse return CompileError.InvalidOperation,
                    op.image,
                    op.sampler,
                    op.coordinate,
                    op.lod,
                    op.dimension,
                    op.arrayed,
                    .image_sample_explicit_lod,
                    .{ .grad_x = op.grad_x, .grad_y = op.grad_y, .offset = op.offset, .dref = op.dref },
                );
            },
            .image_sample_implicit_lod => |op| {
                try self.lowerImageSample(
                    result orelse return CompileError.InvalidOperation,
                    op.image,
                    op.sampler,
                    op.coordinate,
                    null,
                    op.dimension,
                    op.arrayed,
                    .image_sample_implicit_lod,
                    .{ .bias = op.bias, .offset = op.offset, .dref = op.dref },
                );
            },
            .image_write => |op| {
                if (result != null)
                    return CompileError.InvalidOperation;

                const coordinate = try self.span(op.coordinate);
                const value = try self.span(op.value);
                const access = try self.imageAccess(op.resource, coordinate, op.dimension, op.arrayed, false);
                if ((value.kind != .floating and !isIntegerKind(value.kind)) or value.components != 4)
                    return CompileError.InvalidOperation;

                try self.emit(if (value.kind == .floating) .image_write_float else .image_write, 4, value.base, coordinate.base, .invalid_register, .invalid_register, access);
            },
            .control_barrier => {
                if (result != null)
                    return CompileError.InvalidOperation;
                try self.emit(.control_barrier, 1, .invalid_register, .invalid_register, .invalid_register, .invalid_register, 0);
            },
            .call => return CompileError.UnsupportedOperation,
            .array_length => |op| {
                const dst = result orelse return CompileError.InvalidOperation;
                const byte_offset = try self.bufferOffset(op.byte_offset);
                _ = try self.bufferResource(op.resource, true);
                if (op.descriptor_index != null)
                    return CompileError.UnsupportedOperation;

                if (dst.components != 1 or dst.kind != .unsigned_integer)
                    return CompileError.InvalidOperation;

                const metadata_index = try u32Index(self.array_lengths.items.len);
                try self.array_lengths.append(self.allocator, .{
                    .resource = @backingInt(op.resource),
                    .stride = op.stride,
                });

                try self.emit(.array_length, 1, dst.base, byte_offset, .invalid_register, .invalid_register, metadata_index);
            },
        }
    }

    fn lowerImageRead(
        self: *Lowerer,
        dst: bc.Span,
        resource: ids.ResourceId,
        coordinate_id: ids.ValueId,
        lod_id: ?ids.ValueId,
        offset_id: ?ids.ValueId,
        sample_id: ?ids.ValueId,
        dimension: ImageDimension,
        arrayed: bool,
        fetch: bool,
    ) !void {
        if ((dst.kind != .floating and !isIntegerKind(dst.kind)) or dst.components != 4)
            return CompileError.InvalidOperation;

        const coordinate = try self.span(coordinate_id);
        const access = try self.imageAccess(resource, coordinate, dimension, arrayed, fetch);
        if (offset_id != null and (!fetch or dimension == .buffer or dimension == .cube))
            return CompileError.InvalidOperation;

        self.image_accesses.items[access].offset = try self.imageOperandRegister(offset_id, spatialImageComponents(dimension), false);
        if (sample_id) |id| {
            if (fetch or dimension != .two_d or try scalarBits(self.module, self.module.typeOf(id).?) != 32)
                return CompileError.InvalidOperation;
            self.image_accesses.items[access].sample = try self.imageOperandRegister(id, 1, false);
        }

        if ((fetch and dimension != .buffer) != (lod_id != null))
            return CompileError.InvalidOperation;

        const lod = if (lod_id) |id| blk: {
            const lod_span = try self.span(id);
            if (!isScalarInteger(lod_span))
                return CompileError.InvalidOperation;
            break :blk lod_span.base;
        } else bc.Register.invalid_register;

        const opcode: bc.Opcode = if (fetch)
            (if (dst.kind == .floating) .image_fetch_float else .image_fetch)
        else
            (if (dst.kind == .floating) .image_read_float else .image_read);

        try self.emit(opcode, 4, dst.base, coordinate.base, lod, .invalid_register, access);
    }

    fn lowerImageGather(
        self: *Lowerer,
        dst: bc.Span,
        image: ids.ResourceId,
        sampler_id: ids.ResourceId,
        coordinate_id: ids.ValueId,
        component_id: ids.ValueId,
        dimension: ImageDimension,
        arrayed: bool,
    ) !void {
        if (dimension != .two_d or arrayed)
            return CompileError.UnsupportedOperation;

        const coordinate = try self.span(coordinate_id);
        const component = try self.span(component_id);
        _ = try self.sampledImage(image);
        _ = try self.sampler(sampler_id);

        if ((dst.kind != .floating and dst.kind != .signed_integer and dst.kind != .unsigned_integer) or
            dst.components != 4 or coordinate.kind != .floating or coordinate.components != 2 or
            (component.kind != .signed_integer and component.kind != .unsigned_integer) or component.components != 1)
            return CompileError.InvalidOperation;

        const pair_index = try u32Index(self.image_sampler_pairs.items.len);
        try self.image_sampler_pairs.append(self.allocator, .{
            .image = image,
            .sampler = sampler_id,
            .dimension = dimension,
            .arrayed = arrayed,
            .destination_kind = dst.kind,
        });
        try self.emit(.image_gather, 4, dst.base, coordinate.base, component.base, .invalid_register, pair_index);
    }

    const SampleOperands = struct {
        bias: ?ids.ValueId = null,
        grad_x: ?ids.ValueId = null,
        grad_y: ?ids.ValueId = null,
        offset: ?ids.ValueId = null,
        dref: ?ids.ValueId = null,
    };

    fn imageOperandRegister(self: *Lowerer, value: ?ids.ValueId, components: u16, floating: bool) !bc.Register {
        const id = value orelse return .invalid_register;
        const operand = try self.span(id);

        if (operand.components != components or (if (floating) operand.kind != .floating else !isIntegerKind(operand.kind)))
            return CompileError.InvalidOperation;

        return operand.base;
    }

    fn lowerImageSample(
        self: *Lowerer,
        dst: bc.Span,
        image: ids.ResourceId,
        sampler_id: ids.ResourceId,
        coordinate_id: ids.ValueId,
        lod_id: ?ids.ValueId,
        dimension: ImageDimension,
        arrayed: bool,
        opcode: bc.Opcode,
        operands: SampleOperands,
    ) !void {
        if (dimension == .buffer or (dimension == .cube and arrayed))
            return CompileError.UnsupportedOperation;

        const coordinate = try self.span(coordinate_id);
        _ = try self.sampledImage(image);
        _ = try self.sampler(sampler_id);

        if ((dst.kind != .floating and dst.kind != .signed_integer and dst.kind != .unsigned_integer) or
            dst.components != (if (operands.dref != null) @as(u16, 1) else 4) or coordinate.kind != .floating or
            coordinate.components != imageCoordinateComponents(dimension, arrayed) or
            (operands.dref != null and dst.kind != .floating))
            return CompileError.InvalidOperation;

        const lod = if (lod_id) |id| try self.span(id) else null;
        if (lod) |lod_span| {
            if (lod_span.kind != .floating or lod_span.components != 1)
                return CompileError.InvalidOperation;
        }

        const explicit = opcode == .image_sample_explicit_lod;
        if ((operands.grad_x != null) != (operands.grad_y != null) or
            (explicit and ((lod_id != null) == (operands.grad_x != null))) or
            (explicit and operands.bias != null) or
            (!explicit and (lod_id != null or operands.grad_x != null)))
            return CompileError.InvalidOperation;

        if (dimension == .cube and operands.offset != null)
            return CompileError.InvalidOperation;

        const spatial = spatialImageComponents(dimension);
        const pair: ImageSamplerPair = .{
            .image = image,
            .sampler = sampler_id,
            .dimension = dimension,
            .arrayed = arrayed,
            .destination_kind = dst.kind,
            .bias = try self.imageOperandRegister(operands.bias, 1, true),
            .grad_x = try self.imageOperandRegister(operands.grad_x, spatial, true),
            .grad_y = try self.imageOperandRegister(operands.grad_y, spatial, true),
            .offset = try self.imageOperandRegister(operands.offset, spatial, false),
            .dref = try self.imageOperandRegister(operands.dref, 1, true),
        };

        const pair_index = try u32Index(self.image_sampler_pairs.items.len);
        try self.image_sampler_pairs.append(self.allocator, pair);
        try self.emit(opcode, dst.components, dst.base, coordinate.base, if (lod) |lod_span| lod_span.base else .invalid_register, .invalid_register, pair_index);
    }

    fn bufferOffset(self: *const Lowerer, id: ids.ValueId) !bc.Register {
        const byte_offset = try self.span(id);
        if (byte_offset.components != 1 or byte_offset.kind != .unsigned_integer)
            return CompileError.InvalidOperation;
        return byte_offset.base;
    }

    fn workgroupVariable(self: *const Lowerer, id: ids.WorkgroupVariableId) !WorkgroupBinding {
        if (id.index() >= self.workgroup_variables.len)
            return CompileError.InvalidOperation;
        return self.workgroup_variables[id.index()] orelse CompileError.InvalidOperation;
    }

    fn bufferResource(self: *const Lowerer, id: ids.ResourceId, writable: bool) !ResourceBinding {
        if (id.index() >= self.resources.len)
            return CompileError.InvalidOperation;

        const resource = self.resources[id.index()] orelse return CompileError.InvalidOperation;
        if (resource.kind != .storage_buffer and (writable or resource.kind != .uniform_buffer))
            return CompileError.InvalidOperation;

        return resource;
    }

    fn bufferAccess(self: *Lowerer, resource_id: ids.ResourceId, optional_descriptor_index: ?ids.ValueId, writable: bool) !struct { bc.Register, u32 } {
        const resource = try self.bufferResource(resource_id, writable);
        if (optional_descriptor_index) |descriptor_index_id| {
            const descriptor_index = try self.span(descriptor_index_id);
            if (descriptor_index.components != 1 or descriptor_index.kind != .unsigned_integer)
                return CompileError.InvalidOperation;

            return .{ descriptor_index.base, try self.addDescriptorArray(resource) };
        }

        return .{ .invalid_register, @backingInt(resource_id) };
    }

    fn addDescriptorArray(self: *Lowerer, base: ResourceBinding) !u32 {
        var candidate_count: usize = 0;
        for (self.resources) |optional_candidate| {
            const candidate = optional_candidate orelse continue;
            if (sameDescriptorArray(base, candidate))
                candidate_count += 1;
        }

        const candidates = try self.allocator.alloc(DescriptorCandidate, candidate_count);
        var next: usize = 0;
        for (self.resources, 0..) |optional_candidate, resource_index| {
            const candidate = optional_candidate orelse continue;
            if (!sameDescriptorArray(base, candidate))
                continue;

            candidates[next] = .{
                .array_element = candidate.array_element,
                .resource = ids.ResourceId.fromIndex(resource_index),
            };
            next += 1;
        }

        std.mem.sort(DescriptorCandidate, candidates, {}, descriptorCandidateLessThan);
        if (candidates.len > 1) {
            for (candidates[1..], candidates[0 .. candidates.len - 1]) |candidate, previous| {
                if (candidate.array_element == previous.array_element)
                    return CompileError.InvalidOperation;
            }
        }

        const metadata_index = try u32Index(self.descriptor_arrays.items.len);
        try self.descriptor_arrays.append(self.allocator, .{ .candidates = candidates });
        return metadata_index;
    }

    fn imageAccess(self: *Lowerer, id: ids.ResourceId, coordinate: bc.Span, dimension: ImageDimension, arrayed: bool, fetch: bool) !u32 {
        if (id.index() >= self.resources.len)
            return CompileError.InvalidOperation;
        const resource = self.resources[id.index()] orelse return CompileError.InvalidOperation;
        const expected: ir.types.ResourceKind = if (dimension == .buffer)
            (if (fetch) .uniform_texel_buffer else .storage_texel_buffer)
        else
            (if (fetch) .sampled_image else .storage_image);

        if (resource.kind != expected or (arrayed and (dimension == .three_d or dimension == .buffer)) or (fetch and dimension == .cube))
            return CompileError.InvalidOperation;

        const components = if (dimension == .cube) 3 else imageCoordinateComponents(dimension, arrayed);
        if (!isIntegerKind(coordinate.kind) or coordinate.components != components)
            return CompileError.InvalidOperation;

        const index = try u32Index(self.image_accesses.items.len);
        try self.image_accesses.append(self.allocator, .{ .resource = id, .dimension = dimension, .arrayed = arrayed });
        return index;
    }

    fn sampledImage(self: *const Lowerer, id: ids.ResourceId) !ResourceBinding {
        if (id.index() >= self.resources.len)
            return CompileError.InvalidOperation;

        const resource = self.resources[id.index()] orelse return CompileError.InvalidOperation;
        if (resource.kind != .sampled_image)
            return CompileError.InvalidOperation;

        return resource;
    }

    fn sampler(self: *const Lowerer, id: ids.ResourceId) !ResourceBinding {
        if (id.index() >= self.resources.len)
            return CompileError.InvalidOperation;

        const resource = self.resources[id.index()] orelse return CompileError.InvalidOperation;
        if (resource.kind != .sampler)
            return CompileError.InvalidOperation;

        return resource;
    }

    fn lowerTerminator(self: *Lowerer, terminator: module_ir.Terminator) !void {
        switch (terminator) {
            .branch => |edge| try self.emit(.jump_edge, 1, .invalid_register, .invalid_register, .invalid_register, .invalid_register, try self.addEdge(edge)),
            .conditional_branch => |branch| {
                const condition = try self.span(branch.condition);

                if (condition.kind != .boolean or condition.components != 1)
                    return CompileError.InvalidControlFlow;

                const index = try u32Index(self.branches.items.len);
                try self.branches.append(self.allocator, .{
                    .true_edge = try self.addEdge(branch.true_edge),
                    .false_edge = try self.addEdge(branch.false_edge),
                });

                try self.emit(.branch, 1, condition.base, .invalid_register, .invalid_register, .invalid_register, index);
            },
            .return_void => try self.emit(.return_void, 1, .invalid_register, .invalid_register, .invalid_register, .invalid_register, 0),
            .return_value => return CompileError.UnsupportedOperation,
            .discard => try self.emit(.discard, 1, .invalid_register, .invalid_register, .invalid_register, .invalid_register, 0),
            .@"unreachable" => try self.emit(.@"unreachable", 1, .invalid_register, .invalid_register, .invalid_register, .invalid_register, 0),
        }
    }

    fn addEdge(self: *Lowerer, edge: module_ir.Edge) !u32 {
        const target = self.module.blocks.get(edge.target) orelse return CompileError.InvalidControlFlow;

        if (target.parameters.items.len != edge.arguments.len)
            return CompileError.InvalidControlFlow;

        const first = try u32Index(self.copies.items.len);
        var scratch: usize = 0;
        for (edge.arguments, target.parameters.items) |source_id, destination_id| {
            if (self.values[destination_id.index()] == null) continue;
            const source = try self.span(source_id);
            const destination = try self.span(destination_id);

            if (!source.sameShape(destination))
                return CompileError.InvalidControlFlow;

            if (source.components == 0 or source.base == destination.base)
                continue;

            try self.copies.append(self.allocator, .{
                .destination = destination.base,
                .source = source.base,
                .components = source.components,
                .scratch_base = @fromBackingInt(@intCast(scratch)),
            });
            scratch += source.components;
        }

        if (scratch > @backingInt(bc.Register.invalid_register))
            return CompileError.TooManyRegisters;

        self.scratch_count = @max(self.scratch_count, scratch);
        const copy_count = self.copies.items.len - first;

        if (copy_count > std.math.maxInt(u16))
            return CompileError.TooManyInstructions;

        const index = try u32Index(self.edges.items.len);
        try self.edges.append(self.scratch_allocator, .{
            .target = edge.target,
            .first_copy = first,
            .copy_count = @intCast(copy_count),
        });
        return index;
    }

    fn emitCopy(self: *Lowerer, dst: bc.Span, src: bc.Span) !void {
        if (dst.components != src.components)
            return CompileError.InvalidOperation;
        try self.emit(.copy, dst.components, dst.base, src.base, .invalid_register, .invalid_register, 0);
    }

    fn emit(self: *Lowerer, opcode: bc.Opcode, components: u16, a: bc.Register, b: bc.Register, c: bc.Register, d: bc.Register, immediate: u32) !void {
        try self.emitTyped(opcode, components, a, b, c, d, immediate, 32);
    }

    fn emitTyped(self: *Lowerer, opcode: bc.Opcode, components: u16, a: bc.Register, b: bc.Register, c: bc.Register, d: bc.Register, immediate: u32, scalar_bits: u8) !void {
        if (opcode == .copy and components == 0) return;
        if (self.code.items.len >= std.math.maxInt(u32))
            return CompileError.TooManyInstructions;
        try self.code.append(self.allocator, .{ .opcode = opcode, .components = std.math.cast(u8, components) orelse return CompileError.UnsupportedType, .scalar_bits = scalar_bits, .a = a, .b = b, .c = c, .d = d, .immediate = immediate });
    }

    fn valueScalarBits(self: *const Lowerer, id: ids.ValueId) CompileError!u8 {
        return scalarBits(self.module, self.module.typeOf(id) orelse return CompileError.InvalidValue);
    }

    fn span(self: *const Lowerer, id: ids.ValueId) !bc.Span {
        if (id.index() >= self.values.len)
            return CompileError.InvalidValue;
        return self.values[id.index()] orelse CompileError.InvalidValue;
    }

    fn interfaceFor(self: *const Lowerer, id: ids.InterfaceVariableId) ?InterfaceBinding {
        if (id.index() >= self.interfaces.len)
            return null;
        return self.interfaces[id.index()];
    }
};

const ValueLiveness = struct {
    live: []bool,
    queue: []ids.ValueId,
    queue_len: usize = 0,
    invalid_value: bool = false,

    fn mark(self: *ValueLiveness, value: ids.ValueId) void {
        if (value.index() >= self.live.len) {
            self.invalid_value = true;
            return;
        }
        if (self.live[value.index()]) return;
        self.live[value.index()] = true;
        self.queue[self.queue_len] = value;
        self.queue_len += 1;
    }

    fn compute(allocator: std.mem.Allocator, module: *const module_ir.Module, function: *const module_ir.Function) ![]const bool {
        var self: ValueLiveness = .{
            .live = try allocator.alloc(bool, module.values.entries.items.len),
            .queue = try allocator.alloc(ids.ValueId, module.values.entries.items.len),
        };
        @memset(self.live, false);
        const incoming = try allocator.alloc(std.ArrayList(module_ir.Edge), module.blocks.entries.items.len);
        for (incoming) |*edges| edges.* = .empty;

        for (function.blocks.items) |block_id| {
            const block = module.blocks.get(block_id) orelse return CompileError.InvalidControlFlow;
            for (block.instructions.items) |instruction_id| {
                const instruction = module.instructions.get(instruction_id) orelse return CompileError.InvalidOperation;
                if (instruction.operation.hasSideEffects()) {
                    instruction.operation.visitValueUses(&self, mark);
                    if (instruction.result) |result| self.mark(result);
                }
            }
            switch (block.terminator orelse return CompileError.InvalidControlFlow) {
                .branch => |edge| try addIncoming(allocator, module, incoming, edge),
                .conditional_branch => |branch| {
                    self.mark(branch.condition);
                    try addIncoming(allocator, module, incoming, branch.true_edge);
                    try addIncoming(allocator, module, incoming, branch.false_edge);
                },
                .return_value => |value| self.mark(value),
                .return_void, .discard, .@"unreachable" => {},
            }
        }

        var cursor: usize = 0;
        while (cursor < self.queue_len) : (cursor += 1) {
            const value = module.values.get(self.queue[cursor]) orelse return CompileError.InvalidValue;
            switch (value.definition) {
                .instruction => |instruction_id| {
                    const instruction = module.instructions.get(instruction_id) orelse return CompileError.InvalidOperation;
                    instruction.operation.visitValueUses(&self, mark);
                },
                .block_parameter => |parameter| {
                    if (parameter.block.index() >= incoming.len) return CompileError.InvalidControlFlow;
                    for (incoming[parameter.block.index()].items) |edge| {
                        if (parameter.index >= edge.arguments.len) return CompileError.InvalidControlFlow;
                        self.mark(edge.arguments[parameter.index]);
                    }
                },
                .constant, .function_parameter, .undef => {},
            }
        }
        if (self.invalid_value) return CompileError.InvalidValue;
        return self.live;
    }

    fn addIncoming(allocator: std.mem.Allocator, module: *const module_ir.Module, incoming: []std.ArrayList(module_ir.Edge), edge: module_ir.Edge) !void {
        const target = module.blocks.get(edge.target) orelse return CompileError.InvalidControlFlow;
        if (target.parameters.items.len != edge.arguments.len) return CompileError.InvalidControlFlow;
        try incoming[edge.target.index()].append(allocator, edge);
    }
};

pub fn spatialImageComponents(dimension: ImageDimension) u16 {
    return switch (dimension) {
        .one_d, .buffer => 1,
        .two_d => 2,
        .three_d, .cube => 3,
    };
}

pub fn imageCoordinateComponents(dimension: ImageDimension, arrayed: bool) u16 {
    const dimension_components: u8 = switch (dimension) {
        .one_d, .buffer => 1,
        .two_d => 2,
        .three_d, .cube => 3,
    };
    return dimension_components + @intFromBool(arrayed);
}

fn sameDescriptorArray(a: ResourceBinding, b: ResourceBinding) bool {
    return a.kind == b.kind and a.set == b.set and a.binding == b.binding;
}

fn descriptorCandidateLessThan(_: void, a: DescriptorCandidate, b: DescriptorCandidate) bool {
    return a.array_element < b.array_element;
}

fn scalarBits(module: *const module_ir.Module, type_id: ids.TypeId) CompileError!u8 {
    const ty = module.types.get(type_id) orelse return CompileError.UnsupportedType;
    const bits: u16 = switch (ty.*) {
        .boolean => 32,
        .integer => |integer| integer.bits,
        .floating => |floating| floating.bits,
        .vector => |vector| return scalarBits(module, vector.element_type),
        .matrix => |matrix| return scalarBits(module, matrix.element_type),
        .array => |array| return scalarBits(module, array.element_type),
        .structure => |structure| blk: {
            if (structure.members.len == 0)
                return CompileError.UnsupportedType;

            const first = try scalarBits(module, structure.members[0]);
            for (structure.members[1..]) |member| {
                if (try scalarBits(module, member) != first)
                    return CompileError.UnsupportedType;
            }

            break :blk first;
        },
        else => return CompileError.UnsupportedType,
    };

    return switch (bits) {
        8, 16, 32, 64 => @intCast(bits),
        else => CompileError.UnsupportedType,
    };
}

fn typeByteSize(module: *const module_ir.Module, type_id: ids.TypeId) !usize {
    const ty = module.types.get(type_id) orelse return CompileError.UnsupportedType;
    return switch (ty.*) {
        .boolean => 4,
        .integer => |integer| switch (integer.bits) {
            8, 16, 32, 64 => integer.bits / 8,
            else => CompileError.UnsupportedType,
        },
        .floating => |floating| switch (floating.bits) {
            16, 32, 64 => floating.bits / 8,
            else => CompileError.UnsupportedType,
        },
        .vector => |vector| std.math.mul(usize, try typeByteSize(module, vector.element_type), vector.length) catch return CompileError.TooMuchWorkgroupMemory,
        .matrix => |matrix| std.math.mul(usize, try typeByteSize(module, matrix.element_type), matrix.column_count) catch return CompileError.TooMuchWorkgroupMemory,
        .array => |array| std.math.mul(usize, try typeByteSize(module, array.element_type), array.length) catch return CompileError.TooMuchWorkgroupMemory,
        .structure => |structure| blk: {
            var size: usize = 0;
            for (structure.members) |member|
                size = std.math.add(usize, size, try typeByteSize(module, member)) catch return CompileError.TooMuchWorkgroupMemory;
            break :blk size;
        },
        else => CompileError.UnsupportedType,
    };
}

fn binaryOpcode(op: inst_ir.BinaryOpcode, kind: bc.ValueKind) !bc.Opcode {
    return switch (op) {
        .arithmetic_shift_right => if (isIntegerKind(kind)) .arithmetic_shift_right else CompileError.InvalidOperation,
        .atan2 => if (kind == .floating) .atan2 else CompileError.InvalidOperation,
        .bitwise_and => if (kind == .signed_integer or kind == .unsigned_integer) .bitwise_and else CompileError.InvalidOperation,
        .bitwise_or => if (kind == .signed_integer or kind == .unsigned_integer) .bitwise_or else CompileError.InvalidOperation,
        .bitwise_xor => if (kind == .signed_integer or kind == .unsigned_integer) .bitwise_xor else CompileError.InvalidOperation,
        .dot => if (kind == .floating) .dot else CompileError.InvalidOperation,
        .float_add => if (kind == .floating) .float_add else CompileError.InvalidOperation,
        .float_divide => if (kind == .floating) .float_divide else CompileError.InvalidOperation,
        .float_max => if (kind == .floating) .float_max else CompileError.InvalidOperation,
        .float_min => if (kind == .floating) .float_min else CompileError.InvalidOperation,
        .float_modulo => if (kind == .floating) .float_modulo else CompileError.InvalidOperation,
        .float_multiply => if (kind == .floating) .float_multiply else CompileError.InvalidOperation,
        .float_remainder => if (kind == .floating) .float_remainder else CompileError.InvalidOperation,
        .float_subtract => if (kind == .floating) .float_subtract else CompileError.InvalidOperation,
        .integer_add => if (kind == .signed_integer or kind == .unsigned_integer) .integer_add else CompileError.InvalidOperation,
        .integer_multiply => if (kind == .signed_integer or kind == .unsigned_integer) .integer_multiply else CompileError.InvalidOperation,
        .integer_subtract => if (kind == .signed_integer or kind == .unsigned_integer) .integer_subtract else CompileError.InvalidOperation,
        .ldexp => if (kind == .floating) .ldexp else CompileError.InvalidOperation,
        .logical_and => if (kind == .boolean) .logical_and else CompileError.InvalidOperation,
        .logical_or => if (kind == .boolean) .logical_or else CompileError.InvalidOperation,
        .logical_shift_right => if (kind == .signed_integer or kind == .unsigned_integer) .logical_shift_right else CompileError.InvalidOperation,
        .pow => if (kind == .floating) .pow else CompileError.InvalidOperation,
        .shift_left => if (kind == .signed_integer or kind == .unsigned_integer) .shift_left else CompileError.InvalidOperation,
        .signed_divide => if (isIntegerKind(kind)) .signed_divide else CompileError.InvalidOperation,
        .signed_max => .signed_max,
        .signed_min => .signed_min,
        .signed_modulo => if (isIntegerKind(kind)) .signed_modulo else CompileError.InvalidOperation,
        .signed_remainder => if (isIntegerKind(kind)) .signed_remainder else CompileError.InvalidOperation,
        .signed_multiply_extended => if (isIntegerKind(kind)) .signed_multiply_extended else CompileError.InvalidOperation,
        .unsigned_divide => if (isIntegerKind(kind)) .unsigned_divide else CompileError.InvalidOperation,
        .unsigned_max => .unsigned_max,
        .unsigned_min => .unsigned_min,
        .unsigned_modulo => if (isIntegerKind(kind)) .unsigned_modulo else CompileError.InvalidOperation,
        .unsigned_multiply_extended => if (isIntegerKind(kind)) .unsigned_multiply_extended else CompileError.InvalidOperation,
        .vector_extract_dynamic => .vector_extract_dynamic,
    };
}

fn ternaryOpcode(op: inst_ir.TernaryOpcode, kind: bc.ValueKind) !bc.Opcode {
    return switch (op) {
        .float_mul_add => if (kind == .floating) .float_mul_add else CompileError.InvalidOperation,
    };
}

fn isExtendedBinaryOpcode(op: inst_ir.BinaryOpcode) bool {
    return switch (op) {
        .signed_multiply_extended,
        .unsigned_multiply_extended,
        => true,
        else => false,
    };
}

fn isIntegerKind(kind: bc.ValueKind) bool {
    return kind == .signed_integer or kind == .unsigned_integer;
}

fn isScalarInteger(span_value: bc.Span) bool {
    return span_value.components == 1 and isIntegerKind(span_value.kind);
}

fn compareOpcode(op: inst_ir.CompareOpcode, kind: bc.ValueKind) !bc.Opcode {
    return switch (op) {
        .equal => if (kind == .signed_integer or kind == .unsigned_integer or kind == .boolean) .compare_equal else CompileError.InvalidOperation,
        .not_equal => if (kind == .signed_integer or kind == .unsigned_integer or kind == .boolean) .compare_not_equal else CompileError.InvalidOperation,
        .unsigned_less => if (isIntegerKind(kind)) .compare_unsigned_less else CompileError.InvalidOperation,
        .signed_less => if (isIntegerKind(kind)) .compare_signed_less else CompileError.InvalidOperation,
        .ordered_float_equal => if (kind == .floating) .compare_ordered_float_equal else CompileError.InvalidOperation,
        .unordered_float_equal => if (kind == .floating) .compare_unordered_float_equal else CompileError.InvalidOperation,
        .ordered_float_not_equal => if (kind == .floating) .compare_ordered_float_not_equal else CompileError.InvalidOperation,
        .unordered_float_not_equal => if (kind == .floating) .compare_unordered_float_not_equal else CompileError.InvalidOperation,
        .ordered_float_less => if (kind == .floating) .compare_ordered_float_less else CompileError.InvalidOperation,
        .ordered_float_less_equal => if (kind == .floating) .compare_ordered_float_less_equal else CompileError.InvalidOperation,
        .unordered_float_less => if (kind == .floating) .compare_unordered_float_less else CompileError.InvalidOperation,
    };
}

fn offset(base: bc.Register, component: usize) !bc.Register {
    const value = @as(usize, @backingInt(base)) + component;
    if (value >= @backingInt(bc.Register.invalid_register))
        return CompileError.TooManyRegisters;
    return @fromBackingInt(@intCast(value));
}

fn u32Index(value: usize) !u32 {
    if (value > std.math.maxInt(u32))
        return CompileError.TooManyInstructions;
    return @intCast(value);
}

test "[interpreter] lowering preserves floating scalar widths" {
    for ([_]u8{ 16, 32, 64 }) |bits| {
        var module = module_ir.Module.init(std.testing.allocator, .fragment);
        defer module.deinit();
        var builder = ir.Builder.init(&module);
        const void_type = try builder.internType(.void);
        const float_type = try builder.internType(.{ .floating = .{ .bits = bits } });
        const vector_type = try builder.internType(.{ .vector = .{ .element_type = float_type, .length = 2 } });
        const matrix_type = try builder.internType(.{ .matrix = .{ .element_type = vector_type, .column_count = 2 } });
        const bool_type = try builder.internType(.boolean);
        const bool_vector_type = try builder.internType(.{ .vector = .{ .element_type = bool_type, .length = 2 } });
        const scalar = try builder.internConstant(float_type, .undef);
        const matrix = try builder.internConstant(matrix_type, .undef);
        const function = try builder.addFunction(void_type, "main");
        builder.setEntryPoint(function);
        const block = try builder.addBlock(function, "entry");
        const vector = (try builder.appendInstruction(block, vector_type, .{ .composite_extract = .{ .composite = matrix, .indices = &.{0} } }, null)).?;
        const squared_length = (try builder.appendInstruction(block, float_type, .{ .binary = .{ .opcode = .dot, .lhs = vector, .rhs = vector } }, null)).?;
        const inverse_length = (try builder.appendInstruction(block, float_type, .{ .unary = .{ .opcode = .inverse_sqrt, .operand = squared_length } }, null)).?;
        const inverse_vector = (try builder.appendInstruction(block, vector_type, .{ .composite_construct = .{ .elements = &.{ inverse_length, inverse_length } } }, null)).?;
        const scalar_vector = (try builder.appendInstruction(block, vector_type, .{ .composite_construct = .{ .elements = &.{ scalar, scalar } } }, null)).?;
        const lower_bounded = (try builder.appendInstruction(block, vector_type, .{ .binary = .{ .opcode = .float_max, .lhs = vector, .rhs = vector } }, null)).?;
        const prefix = [_]struct { opcode: bc.Opcode, components: u8 }{
            .{ .opcode = .dot, .components = 2 },
            .{ .opcode = .inverse_sqrt, .components = 1 },
            .{ .opcode = .float_max, .components = 2 },
        };
        const cases = [_]struct { type: ids.TypeId, operation: inst_ir.Operation, opcode: bc.Opcode, components: u8 }{
            .{ .type = float_type, .operation = .{ .unary = .{ .opcode = .float_absolute, .operand = scalar } }, .opcode = .float_absolute, .components = 1 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .float_absolute, .operand = vector } }, .opcode = .float_absolute, .components = 2 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .negate, .operand = vector } }, .opcode = .negate_f32, .components = 2 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .inverse_sqrt, .operand = vector } }, .opcode = .inverse_sqrt, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_multiply, .lhs = vector, .rhs = inverse_vector } }, .opcode = .float_multiply, .components = 2 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .d_pdx, .operand = vector } }, .opcode = .d_pdx, .components = 2 },
            .{ .type = float_type, .operation = .{ .unary = .{ .opcode = .d_pdx_coarse, .operand = scalar } }, .opcode = .d_pdx_coarse, .components = 1 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .d_pdx_coarse, .operand = vector } }, .opcode = .d_pdx_coarse, .components = 2 },
            .{ .type = float_type, .operation = .{ .unary = .{ .opcode = .fwidth_coarse, .operand = scalar } }, .opcode = .fwidth_coarse, .components = 1 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .fwidth_coarse, .operand = vector } }, .opcode = .fwidth_coarse, .components = 2 },
            .{ .type = float_type, .operation = .{ .unary = .{ .opcode = .fwidth_fine, .operand = scalar } }, .opcode = .fwidth_fine, .components = 1 },
            .{ .type = vector_type, .operation = .{ .unary = .{ .opcode = .fwidth_fine, .operand = vector } }, .opcode = .fwidth_fine, .components = 2 },
            .{ .type = float_type, .operation = .{ .unary = .{ .opcode = .sqrt, .operand = squared_length } }, .opcode = .sqrt, .components = 1 },
            .{ .type = bool_vector_type, .operation = .{ .unary = .{ .opcode = .is_inf, .operand = vector } }, .opcode = .is_inf, .components = 2 },
            .{ .type = bool_vector_type, .operation = .{ .unary = .{ .opcode = .is_nan, .operand = vector } }, .opcode = .is_nan, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_add, .lhs = vector, .rhs = vector } }, .opcode = .float_add, .components = 2 },
            .{ .type = float_type, .operation = .{ .binary = .{ .opcode = .dot, .lhs = vector, .rhs = vector } }, .opcode = .dot, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_multiply, .lhs = vector, .rhs = vector } }, .opcode = .float_multiply, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_subtract, .lhs = vector, .rhs = vector } }, .opcode = .float_subtract, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_divide, .lhs = vector, .rhs = vector } }, .opcode = .float_divide, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_multiply, .lhs = vector, .rhs = scalar_vector } }, .opcode = .float_multiply, .components = 2 },
            .{ .type = vector_type, .operation = .{ .ternary = .{ .opcode = .float_mul_add, .first = vector, .second = vector, .third = vector } }, .opcode = .float_mul_add, .components = 2 },
            .{ .type = vector_type, .operation = .{ .binary = .{ .opcode = .float_min, .lhs = lower_bounded, .rhs = vector } }, .opcode = .float_min, .components = 2 },
            .{ .type = bool_vector_type, .operation = .{ .compare = .{ .opcode = .ordered_float_less, .lhs = vector, .rhs = vector } }, .opcode = .compare_ordered_float_less, .components = 2 },
            .{ .type = bool_type, .operation = .{ .compare = .{ .opcode = .unordered_float_equal, .lhs = scalar, .rhs = scalar } }, .opcode = .compare_unordered_float_equal, .components = 1 },
        };
        for (cases, 0..) |case, index| {
            const value = (try builder.appendInstruction(block, case.type, case.operation, null)).?;
            const output = try builder.addInterfaceVariable(case.type, .output, .{ .location = .{ .location = @intCast(index * 2) } }, null);
            _ = try builder.appendInstruction(block, null, .{ .store_interface = .{ .variable = output, .value = value } }, null);
        }
        const reconstructed = (try builder.appendInstruction(block, matrix_type, .{ .composite_construct = .{ .elements = &.{ vector, vector } } }, null)).?;
        const matrix_output = try builder.addInterfaceVariable(matrix_type, .output, .{ .location = .{ .location = @intCast(cases.len * 2) } }, null);
        _ = try builder.appendInstruction(block, null, .{ .store_interface = .{ .variable = matrix_output, .value = reconstructed } }, null);
        try builder.setTerminator(block, .return_void);
        var program = try compile(std.testing.allocator, &module);
        defer program.deinit();
        var index: usize = 0;
        for (program.code) |instruction| {
            if (instruction.opcode == .copy or instruction.opcode == .return_void) continue;
            try std.testing.expect(index < prefix.len + cases.len);
            const opcode = if (index < prefix.len) prefix[index].opcode else cases[index - prefix.len].opcode;
            const components = if (index < prefix.len) prefix[index].components else cases[index - prefix.len].components;
            try std.testing.expectEqual(opcode, instruction.opcode);
            try std.testing.expectEqual(components, instruction.components);
            try std.testing.expectEqual(bits, instruction.scalar_bits);
            try std.testing.expectEqual(@as(u32, 0), instruction.immediate);
            index += 1;
        }
        try std.testing.expectEqual(prefix.len + cases.len, index);
        const matrix_store = program.code[program.code.len - 2];
        try std.testing.expectEqual(bc.Opcode.copy, matrix_store.opcode);
        try std.testing.expectEqual(@as(u8, 4), matrix_store.components);
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(bc.Instruction));
    }
}

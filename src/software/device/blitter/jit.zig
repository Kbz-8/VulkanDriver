const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");
const jet = @import("../../jet/jet.zig");
const compressed = @import("../compressed.zig");
const RoutineCache = @import("../routine_cache.zig").RoutineCache;
const blitter = @import("blitter.zig");

const F32x4 = @Vector(4, f32);
const U32x4 = @Vector(4, u32);
const I32x4 = @Vector(4, i32);

pub const Cache = RoutineCache(blitter.State, KernelFn, 1024);

const GenerateError = error{Unsupported};

const lin_to_srgb_shift: u5 = 15;
const lin_to_srgb_cutoff: f32 = 0.0031308;
const lin_to_srgb_min_bits: u32 = @as(u32, @bitCast(lin_to_srgb_cutoff)) >> lin_to_srgb_shift;
const lin_to_srgb_max_bits: u32 = @as(u32, @bitCast(@as(f32, 1.0))) >> lin_to_srgb_shift;
const lin_to_srgb_len: usize = @intCast(lin_to_srgb_max_bits - lin_to_srgb_min_bits + 1);

const srgb8_to_linear_lut: [256]u32 = blk: {
    @setEvalBranchQuota(20000);
    var lut: [256]u32 = undefined;
    for (0..256) |i| {
        const v: f32 = @as(f32, @floatFromInt(i)) / 255.0;
        const lin: f32 = if (v > 0.04045)
            std.math.pow(f32, (v + 0.055) / 1.055, 2.4)
        else
            v / 12.92;
        lut[i] = @bitCast(lin);
    }
    break :blk lut;
};

const srgb_curve_lut: [1025]f32 = blk: {
    @setEvalBranchQuota(200_000);
    var lut: [1025]f32 = undefined;
    for (0..1025) |i| {
        const v: f32 = @as(f32, @floatFromInt(i)) / 1024.0;
        lut[i] = if (v > 0.04045)
            std.math.pow(f32, (v + 0.055) / 1.055, 2.4)
        else
            v / 12.92;
    }
    break :blk lut;
};

const linear_to_srgb_lut: [lin_to_srgb_len]u32 = blk: {
    @setEvalBranchQuota(500_000);
    var lut: [lin_to_srgb_len]u32 = undefined;
    for (0..lin_to_srgb_len) |i| {
        const bucket: u32 = lin_to_srgb_min_bits + @as(u32, @intCast(i));
        const val: f32 = if (i + 1 == lin_to_srgb_len)
            1.0
        else
            @bitCast((bucket << lin_to_srgb_shift) + (@as(u32, 1) << (lin_to_srgb_shift - 1)));
        const clamped = @min(@max(val, 0.0), 1.0);
        const srgb: f32 = if (clamped <= lin_to_srgb_cutoff)
            12.92 * clamped
        else
            @min(1.055 * std.math.pow(f32, clamped, 1.0 / 2.4) - 0.055, 1.0);
        lut[i] = @bitCast(srgb);
    }
    break :blk lut;
};

const ufloat11_lut: [2048]u32 = blk: {
    @setEvalBranchQuota(40000);
    var lut: [2048]u32 = undefined;
    for (0..2048) |i| {
        const value: u32 = @intCast(i);
        const mantissa = value & 0x3F;
        const exponent = (value >> 6) & 0x1F;
        const f: f32 = if (exponent == 0)
            if (mantissa == 0)
                0.0
            else
                @as(f32, @floatFromInt(mantissa)) * @as(f32, @bitCast(@as(u32, (127 - 14 - 6) << 23)))
        else if (exponent == 31)
            if (mantissa == 0)
                std.math.inf(f32)
            else
                std.math.nan(f32)
        else
            @bitCast(((exponent + (127 - 15)) << 23) | (mantissa << 17));
        lut[i] = @bitCast(f);
    }
    break :blk lut;
};

pub const BlitParams = extern struct {
    src_ptr: [*]const u8,
    dst_ptr: [*]u8,
    clear_texel: [16]u8,
    scratch_color: [4]f32 = @splat(0.0),

    src_slice_pitch_bytes: u64,
    src_row_pitch_bytes: u64,
    dst_slice_pitch_bytes: u64,
    dst_row_pitch_bytes: u64,

    pos_x: f32,
    pos_y: f32,
    pos_z: f32,
    dim_x: f32,
    dim_y: f32,
    dim_z: f32,

    dst_x0: i32,
    dst_y0: i32,
    dst_z0: i32,
    dst_x1: i32,
    dst_y1: i32,
    dst_z1: i32,

    width_ratio: f32,
    height_ratio: f32,
    depth_ratio: f32,
};

pub const KernelFn = fn (*BlitParams) callconv(.c) void;

pub fn tryBlit(
    cache: *Cache,
    io: std.Io,
    state: blitter.State,
    data: blitter.BlitData,
    clear_texel: [16]u8,
) bool {
    if (data.dst_offset_0.x < 0 or data.dst_offset_0.y < 0 or data.dst_offset_0.z < 0)
        return false;

    if (data.dst_offset_1.x <= data.dst_offset_0.x or
        data.dst_offset_1.y <= data.dst_offset_0.y or
        data.dst_offset_1.z <= data.dst_offset_0.z)
        return true;

    if (state.dst_samples == 0 or state.src_samples == 0)
        return false;

    const dst_texel_size = base.format.texelSize(state.dst_format);
    if (dst_texel_size == 0)
        return false;

    if (!validateDstBounds(data, state.dst_samples, dst_texel_size))
        return false;

    if (!state.clear) {
        const src_texel_size = base.format.texelSize(state.src_format);
        if (src_texel_size == 0)
            return false;

        if (!validateSrcBounds(state, data, src_texel_size))
            return false;
    }

    const handle = cache.getOrCompile(io, state, compile) orelse return false;
    defer handle.release(io);

    var filled_clear = clear_texel;
    if (state.clear and canSplatClear(dst_texel_size)) {
        for (dst_texel_size..16) |idx| {
            filled_clear[idx] = filled_clear[idx - dst_texel_size];
        }
    }

    var params: BlitParams = .{
        .src_ptr = data.src_map.ptr,
        .dst_ptr = data.dst_map.ptr,
        .clear_texel = filled_clear,
        .src_slice_pitch_bytes = @intCast(data.src_slice_pitch_bytes),
        .src_row_pitch_bytes = @intCast(data.src_row_pitch_bytes),
        .dst_slice_pitch_bytes = @intCast(data.dst_slice_pitch_bytes),
        .dst_row_pitch_bytes = @intCast(data.dst_row_pitch_bytes),
        .pos_x = data.pos[0],
        .pos_y = data.pos[1],
        .pos_z = data.pos[2],
        .dim_x = data.dim[0],
        .dim_y = data.dim[1],
        .dim_z = data.dim[2],
        .dst_x0 = data.dst_offset_0.x,
        .dst_y0 = data.dst_offset_0.y,
        .dst_z0 = data.dst_offset_0.z,
        .dst_x1 = data.dst_offset_1.x,
        .dst_y1 = data.dst_offset_1.y,
        .dst_z1 = data.dst_offset_1.z,
        .width_ratio = data.width_ratio,
        .height_ratio = data.height_ratio,
        .depth_ratio = data.depth_ratio,
    };

    handle.func()(&params);
    return true;
}

fn canSplatClear(texel_size: usize) bool {
    return texel_size == 1 or texel_size == 2 or texel_size == 4 or texel_size == 8 or texel_size == 16;
}

fn compile(state: blitter.State, runtime: *jet.Runtime) ?*const KernelFn {
    var f = jet.Function(KernelFn).init(.{}) catch return null;
    defer f.deinit();

    generate(&f, state) catch return null;
    f.ret({});

    return f.compile(runtime) catch |err| {
        std.log.scoped(.SoftwareBlitter).err("JIT blit compile failed: {s}", .{@errorName(err)});
        return null;
    };
}

const RawTexel = struct {
    chunk_count: u8 = 0,
    offsets: [4]i64 = @splat(0),
    chunks: [4]Chunk = undefined,

    const Chunk = union(enum) {
        b1: jet.Val(u8),
        b2: jet.Val(u16),
        b4: jet.Val(u32),
        b8: jet.Val(u64),
        b16: jet.Val(U32x4),
    };
};

const Dim3 = struct {
    fx: jet.Val(f32),
    fy: jet.Val(f32),
    fz: jet.Val(f32),
    fx_m_half: jet.Val(f32),
    fy_m_half: jet.Val(f32),
    fz_m_half: jet.Val(f32),
    max_ix: jet.Val(i32),
    max_iy: jet.Val(i32),
    max_iz: jet.Val(i32),
    iz: jet.Val(i32),
};

const Hoisted = struct {
    params: jet.Ptr(BlitParams),
    scratch: jet.Ptr(F32x4),
    default_f32x4: jet.Val(F32x4) = undefined,
    default_u32x4: jet.Val(U32x4) = undefined,
    one_f32x4: jet.Val(F32x4) = undefined,
    zero_f32x4: jet.Val(F32x4) = undefined,
    zero_i32x4: jet.Val(I32x4) = undefined,
    neg_one_f32x4: jet.Val(F32x4) = undefined,
    half_f32: jet.Val(f32) = undefined,
    inv_u8_f32: jet.Val(f32) = undefined,
    src_scale_vec: jet.Val(F32x4) = undefined,
    dst_clamp_min: jet.Val(F32x4) = undefined,
    dst_clamp_max: jet.Val(F32x4) = undefined,
    dst_scale_vec: jet.Val(F32x4) = undefined,
    apply_scale_hi: jet.Val(F32x4) = undefined,
    apply_scale_lo: jet.Val(F32x4) = undefined,
    srgb8_lut: jet.Ptr(u32) = undefined,
    lin_to_srgb_lut: jet.Ptr(u32) = undefined,
    lin_to_srgb_cutoff_vec: jet.Val(F32x4) = undefined,
    lin_to_srgb_cutoff_sel: jet.Val(F32x4) = undefined,
    lin_to_srgb_slope_vec: jet.Val(F32x4) = undefined,
    lin_to_srgb_min_bits_vec: jet.Val(U32x4) = undefined,
    lin_to_srgb_max_idx_vec: jet.Val(U32x4) = undefined,
    ufloat11_lut: jet.Ptr(u32) = undefined,
    fn_read_compressed: jet.Val(*const @TypeOf(helperReadCompressed)) = undefined,
    fn_read_f16: jet.Val(*const @TypeOf(helperReadF16)) = undefined,
    fn_write_f16: jet.Val(*const @TypeOf(helperWriteF16)) = undefined,
    fn_write_ufloat: jet.Val(*const @TypeOf(helperWriteUFloat)) = undefined,
    int_clamp_u_max: jet.Val(U32x4) = undefined,
    int_clamp_i_min: jet.Val(I32x4) = undefined,
    int_clamp_i_max: jet.Val(I32x4) = undefined,
    convert_src_srgb_at_read: bool = false,
};

const RowSlice = struct {
    row00: jet.Ptr(u8),
    row10: jet.Ptr(u8) = undefined,
    row01: jet.Ptr(u8) = undefined,
    row11: jet.Ptr(u8) = undefined,
    fy: jet.Val(F32x4) = undefined,
    iy_w: jet.Val(F32x4) = undefined,
    fz: jet.Val(F32x4) = undefined,
    iz_w: jet.Val(F32x4) = undefined,
    in_y0: jet.Val(u32) = undefined,
    in_y1: jet.Val(u32) = undefined,
};

fn isSrgb8Format(format: vk.Format) bool {
    return switch (format) {
        .r8_srgb,
        .r8g8_srgb,
        .r8g8b8a8_srgb,
        .a8b8g8r8_srgb_pack32,
        .b8g8r8a8_srgb,
        => true,
        else => false,
    };
}

fn srgbDestChannels(format: vk.Format) usize {
    return switch (format) {
        .r8_srgb => 1,
        .r8g8_srgb => 2,
        else => 3,
    };
}

fn srcFormatScale(format: vk.Format) ?F32x4 {
    const inv_u2: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u2)));
    const inv_u4: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u4)));
    const inv_u5: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u5)));
    const inv_u6: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u6)));
    const inv_u8: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u8)));
    const inv_i8: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(i8)));
    const inv_u10: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u10)));
    const inv_u16: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u16)));
    const inv_i16: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(i16)));
    const inv_d24: f32 = 1.0 / @as(f32, @floatFromInt(0x00ff_ffff));

    return switch (format) {
        .r8_uint, .r8_unorm, .r8_srgb => .{ inv_u8, 1.0, 1.0, 1.0 },
        .r8_sint, .r8_snorm => .{ inv_i8, 1.0, 1.0, 1.0 },
        .r8g8_uint, .r8g8_unorm, .r8g8_srgb => .{ inv_u8, inv_u8, 1.0, 1.0 },
        .r8g8_sint, .r8g8_snorm => .{ inv_i8, inv_i8, 1.0, 1.0 },
        .r8g8b8a8_sint,
        .r8g8b8a8_uint,
        .r8g8b8a8_srgb,
        .r8g8b8a8_unorm,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .b8g8r8a8_srgb,
        .b8g8r8a8_unorm,
        => @splat(inv_u8),
        .r8g8b8a8_snorm, .a8b8g8r8_sint_pack32, .a8b8g8r8_snorm_pack32 => @splat(inv_i8),
        .r16_unorm, .d16_unorm => .{ inv_u16, 1.0, 1.0, 1.0 },
        .r16_snorm => .{ inv_i16, 1.0, 1.0, 1.0 },
        .r16g16_unorm => .{ inv_u16, inv_u16, 1.0, 1.0 },
        .r16g16_snorm => .{ inv_i16, inv_i16, 1.0, 1.0 },
        .r16g16b16a16_uint, .r16g16b16a16_unorm => @splat(inv_u16),
        .r16g16b16a16_sint, .r16g16b16a16_snorm => @splat(inv_i16),
        .x8_d24_unorm_pack32, .d24_unorm_s8_uint => .{ inv_d24, 1.0, 1.0, 1.0 },
        .r4g4b4a4_unorm_pack16,
        .b4g4r4a4_unorm_pack16,
        .a4r4g4b4_unorm_pack16,
        .a4b4g4r4_unorm_pack16,
        => @splat(inv_u4),
        .r5g6b5_unorm_pack16, .b5g6r5_unorm_pack16 => .{ inv_u5, inv_u6, inv_u5, 1.0 },
        .r5g5b5a1_unorm_pack16, .b5g5r5a1_unorm_pack16, .a1r5g5b5_unorm_pack16 => .{ inv_u5, inv_u5, inv_u5, 1.0 },
        .a2b10g10r10_uint_pack32,
        .a2b10g10r10_unorm_pack32,
        .a2r10g10b10_uint_pack32,
        .a2r10g10b10_unorm_pack32,
        => .{ inv_u10, inv_u10, inv_u10, inv_u2 },
        .a2b10g10r10_snorm_pack32, .a2r10g10b10_snorm_pack32 => .{ 1.0 / 511.0, 1.0 / 511.0, 1.0 / 511.0, 1.0 },
        else => null,
    };
}

fn dstFormatScale(format: vk.Format) ?F32x4 {
    const max_u2_f: f32 = @floatFromInt(std.math.maxInt(u2));
    const max_u4_f: f32 = @floatFromInt(std.math.maxInt(u4));
    const max_u5_f: f32 = @floatFromInt(std.math.maxInt(u5));
    const max_u6_f: f32 = @floatFromInt(std.math.maxInt(u6));
    const max_u8_f: f32 = @floatFromInt(std.math.maxInt(u8));
    const max_i8_f: f32 = @floatFromInt(std.math.maxInt(i8));
    const max_u10_f: f32 = @floatFromInt(std.math.maxInt(u10));
    const max_u16_f: f32 = @floatFromInt(std.math.maxInt(u16));
    const max_i16_f: f32 = @floatFromInt(std.math.maxInt(i16));
    const max_d24_f: f32 = @floatFromInt(0x00ff_ffff);

    return switch (format) {
        .r8_unorm,
        .r8_srgb,
        .s8_uint,
        .r8g8_unorm,
        .r8g8_srgb,
        .r8g8b8a8_unorm,
        .r8g8b8a8_srgb,
        .r8g8b8a8_uint,
        .r8g8b8a8_uscaled,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_uscaled_pack32,
        .b8g8r8a8_unorm,
        .b8g8r8a8_srgb,
        => @splat(max_u8_f),
        .r8_snorm,
        .r8g8_snorm,
        .r8g8b8a8_snorm,
        .a8b8g8r8_sint_pack32,
        .a8b8g8r8_snorm_pack32,
        => @splat(max_i8_f),
        .r16_unorm,
        .d16_unorm,
        .r16g16_unorm,
        .r16g16b16a16_uint,
        .r16g16b16a16_unorm,
        => @splat(max_u16_f),
        .r16_snorm,
        .r16g16_snorm,
        .r16g16b16a16_sint,
        .r16g16b16a16_snorm,
        => @splat(max_i16_f),
        .x8_d24_unorm_pack32, .d24_unorm_s8_uint => .{ max_d24_f, 1.0, 1.0, 1.0 },
        .r4g4b4a4_unorm_pack16,
        .b4g4r4a4_unorm_pack16,
        .a4r4g4b4_unorm_pack16,
        .a4b4g4r4_unorm_pack16,
        => @splat(max_u4_f),
        .r5g6b5_unorm_pack16, .b5g6r5_unorm_pack16 => .{ max_u5_f, max_u6_f, max_u5_f, 1.0 },
        .r5g5b5a1_unorm_pack16, .b5g5r5a1_unorm_pack16, .a1r5g5b5_unorm_pack16 => .{ max_u5_f, max_u5_f, max_u5_f, 1.0 },
        .a2r10g10b10_uint_pack32,
        .a2r10g10b10_unorm_pack32,
        .a2b10g10r10_uint_pack32,
        .a2b10g10r10_unorm_pack32,
        => .{ max_u10_f, max_u10_f, max_u10_f, max_u2_f },
        else => null,
    };
}

fn isF16Format(format: vk.Format) bool {
    return switch (format) {
        .r16_sfloat, .r16g16_sfloat, .r16g16b16a16_sfloat => true,
        else => false,
    };
}

fn isUFloatFormat(format: vk.Format) bool {
    return switch (format) {
        .b10g11r11_ufloat_pack32, .e5b9g9r9_ufloat_pack32 => true,
        else => false,
    };
}

fn hoistConst(b: *jet.Builder, comptime T: type, val: T) jet.Val(T) {
    return .{ .b = b, .storage = .{ .reg = b.materialize(T, .{ .imm = val }) } };
}

fn hoistFnPtr(b: *jet.Builder, comptime Fn: type, target: *const Fn) jet.Val(*const Fn) {
    return .{ .b = b, .storage = .{ .reg = b.materialize(*const Fn, .{ .imm = target }) } };
}

fn generate(f: *jet.Function(KernelFn), state: blitter.State) GenerateError!void {
    const b = &f.b;
    const params = f.arg(0);
    const scratch = params.field(.scratch_color).cast(F32x4);

    const is_src_int = base.format.isUint(state.src_format) or base.format.isSint(state.src_format);
    const is_dst_int = base.format.isUint(state.dst_format) or base.format.isSint(state.dst_format);
    const are_both_int = is_src_int and is_dst_int;
    const dst_texel_size = base.format.texelSize(state.dst_format);
    const src_texel_size = base.format.texelSize(state.src_format);
    const is_src_compressed = base.format.isCompressed(state.src_format);

    if (dst_texel_size == 0)
        return error.Unsupported;
    if (!state.clear and src_texel_size == 0)
        return error.Unsupported;

    const preserves_upper_byte = state.dst_format == .x8_d24_unorm_pack32 or state.dst_format == .d24_unorm_s8_uint;
    const raw_copy = !state.clear and
        state.filter == .nearest and
        state.src_samples == 1 and
        !state.allow_srgb_conversion and
        !is_src_compressed and
        !preserves_upper_byte and
        state.src_format == state.dst_format and
        dst_texel_size <= 16;

    const dst_base = loadPtr(u8, params.field(.dst_ptr));
    const dst_slice_pitch = params.field(.dst_slice_pitch_bytes).load().as(i64);
    const dst_row_pitch = params.field(.dst_row_pitch_bytes).load().as(i64);

    const x0 = params.field(.dst_x0).load();
    const y0 = params.field(.dst_y0).load();
    const z0 = params.field(.dst_z0).load();
    const x1 = params.field(.dst_x1).load();
    const y1 = params.field(.dst_y1).load();
    const z1 = params.field(.dst_z1).load();

    const dst_x0_bytes = emitMulSize(x0.as(i64), dst_texel_size);
    const dst_slice = dst_base.addBytes(z0.as(i64).mul(dst_slice_pitch)).toVar();

    if (state.clear) {
        if (dst_texel_size > 16)
            return error.Unsupported;

        const clear_ptr = params.field(.clear_texel).cast(u8);
        const clear_val = emitLoadRaw(clear_ptr, dst_texel_size);
        const fast_splat = canSplatClear(dst_texel_size);
        const clear_vec16 = if (fast_splat) clear_ptr.cast(U32x4).loadUnaligned() else undefined;
        const row_bytes = if (fast_splat) emitMulSize(x1.sub(x0).as(i64), dst_texel_size) else undefined;

        var z_loop = b.forRange(i32, z0, z1, 1);
        {
            const dst_row = dst_slice.ptr().addBytes(y0.as(i64).mul(dst_row_pitch)).addBytes(dst_x0_bytes).toVar();

            var y_loop = b.forRange(i32, y0, y1, 1);
            {
                if (fast_splat) {
                    const sample_row = dst_row.ptr().toVar();
                    for (0..state.dst_samples) |sample_idx| {
                        const px = sample_row.ptr().toVar();
                        const rem = b.local(i64, row_bytes);

                        var vec_loop = b.whileLoop();
                        vec_loop.cond(rem.ge(@as(i64, 16)));
                        {
                            px.ptr().cast(U32x4).storeUnaligned(clear_vec16);
                            px.advanceBytes(@as(i64, 16));
                            rem.subAssign(@as(i64, 16));
                        }
                        vec_loop.end();

                        if (dst_texel_size < 16) {
                            var tail_loop = b.whileLoop();
                            tail_loop.cond(rem.gt(@as(i64, 0)));
                            {
                                emitStoreRaw(px.ptr(), clear_val);
                                px.advanceBytes(@as(i64, @intCast(dst_texel_size)));
                                rem.subAssign(@as(i64, @intCast(dst_texel_size)));
                            }
                            tail_loop.end();
                        }

                        if (sample_idx + 1 < state.dst_samples)
                            sample_row.advanceBytes(dst_slice_pitch);
                    }
                } else {
                    const dst_px = dst_row.ptr().toVar();
                    var x_loop = b.forRange(i32, x0, x1, 1);
                    {
                        emitWriteRawSamples(dst_px.ptr(), clear_val, dst_slice_pitch, state.dst_samples);
                        dst_px.advanceBytes(@as(i64, @intCast(dst_texel_size)));
                    }
                    x_loop.end();
                }
                dst_row.advanceBytes(dst_row_pitch);
            }
            y_loop.end();
            dst_slice.advanceBytes(dst_slice_pitch);
        }
        z_loop.end();
        return;
    }

    const src_base = loadPtr(u8, params.field(.src_ptr));
    const src_slice_pitch = params.field(.src_slice_pitch_bytes).load().as(i64);
    const src_row_pitch = params.field(.src_row_pitch_bytes).load().as(i64);

    const pos_x = params.field(.pos_x).load();
    const pos_y = params.field(.pos_y).load();
    const pos_z = params.field(.pos_z).load();
    const width_ratio = params.field(.width_ratio).load();
    const height_ratio = params.field(.height_ratio).load();
    const depth_ratio = params.field(.depth_ratio).load();
    const dim_x = params.field(.dim_x).load();
    const dim_y = params.field(.dim_y).load();
    const dim_z = params.field(.dim_z).load();

    const is_linear = !raw_copy and !are_both_int and state.filter != .nearest and !base.format.isUnnormalizedInteger(state.src_format);
    const half_f32 = if (is_linear) hoistConst(b, f32, 0.5) else undefined;

    const dim: Dim3 = .{
        .fx = dim_x,
        .fy = dim_y,
        .fz = dim_z,
        .fx_m_half = if (is_linear and state.clamp_to_edge) dim_x.sub(half_f32) else undefined,
        .fy_m_half = if (is_linear and state.clamp_to_edge) dim_y.sub(half_f32) else undefined,
        .fz_m_half = if (is_linear and state.clamp_to_edge) dim_z.sub(half_f32) else undefined,
        .max_ix = dim_x.as(i32).sub(1),
        .max_iy = dim_y.as(i32).sub(1),
        .max_iz = dim_z.as(i32).sub(1),
        .iz = dim_z.as(i32),
    };

    var ctx: Hoisted = .{
        .params = params,
        .scratch = scratch,
        .half_f32 = half_f32,
    };

    if (!raw_copy and are_both_int) {
        ctx.default_u32x4 = hoistConst(b, U32x4, U32x4{ 0, 0, 0, 1 });
        switch (state.dst_format) {
            .a2r10g10b10_uint_pack32, .a2b10g10r10_uint_pack32 => {
                ctx.int_clamp_u_max = hoistConst(b, U32x4, U32x4{ 0x03FF, 0x03FF, 0x03FF, 0x0003 });
            },
            .a8b8g8r8_uint_pack32,
            .r8g8b8a8_uint,
            .r8g8b8_uint,
            .r8g8_uint,
            .r8_uint,
            .r8g8b8a8_uscaled,
            .r8g8b8_uscaled,
            .r8g8_uscaled,
            .r8_uscaled,
            => {
                ctx.int_clamp_u_max = hoistConst(b, U32x4, @as(U32x4, @splat(0xFF)));
            },
            .r16g16b16a16_uint,
            .r16g16b16_uint,
            .r16g16_uint,
            .r16_uint,
            .r16g16b16a16_uscaled,
            .r16g16b16_uscaled,
            .r16g16_uscaled,
            .r16_uscaled,
            => {
                ctx.int_clamp_u_max = hoistConst(b, U32x4, @as(U32x4, @splat(0xFFFF)));
            },
            .a8b8g8r8_sint_pack32,
            .r8g8b8a8_sint,
            .r8g8_sint,
            .r8_sint,
            .r8g8b8a8_sscaled,
            .r8g8b8_sscaled,
            .r8g8_sscaled,
            .r8_sscaled,
            => {
                ctx.int_clamp_i_min = hoistConst(b, I32x4, @as(I32x4, @splat(-0x80)));
                ctx.int_clamp_i_max = hoistConst(b, I32x4, @as(I32x4, @splat(0x7F)));
            },
            .r16g16b16a16_sint,
            .r16g16b16_sint,
            .r16g16_sint,
            .r16_sint,
            .r16g16b16a16_sscaled,
            .r16g16b16_sscaled,
            .r16g16_sscaled,
            .r16_sscaled,
            => {
                ctx.int_clamp_i_min = hoistConst(b, I32x4, @as(I32x4, @splat(-0x8000)));
                ctx.int_clamp_i_max = hoistConst(b, I32x4, @as(I32x4, @splat(0x7FFF)));
            },
            else => {},
        }
    } else if (!raw_copy) {
        ctx.default_f32x4 = hoistConst(b, F32x4, F32x4{ 0.0, 0.0, 0.0, 1.0 });
        ctx.zero_f32x4 = hoistConst(b, F32x4, @as(F32x4, @splat(0.0)));
        ctx.zero_i32x4 = hoistConst(b, I32x4, @as(I32x4, @splat(0)));
        if (is_linear or (state.allow_srgb_conversion and base.format.isSrgb(state.dst_format)))
            ctx.one_f32x4 = hoistConst(b, F32x4, @as(F32x4, @splat(1.0)));

        if (base.format.isSnorm(state.src_format) or
            state.src_format == .r8_sint or
            state.src_format == .r8g8_sint or
            state.src_format == .a8b8g8r8_sint_pack32 or
            state.src_format == .r16g16b16a16_sint)
            ctx.neg_one_f32x4 = hoistConst(b, F32x4, @as(F32x4, @splat(-1.0)));

        if (srcFormatScale(state.src_format)) |sc|
            ctx.src_scale_vec = hoistConst(b, F32x4, sc);

        const min_v = base.format.minElementValue(state.dst_format);
        const max_v = base.format.maxElementValue(state.dst_format);
        ctx.dst_clamp_min = hoistConst(b, F32x4, @as(F32x4, @splat(min_v)));
        ctx.dst_clamp_max = hoistConst(b, F32x4, @as(F32x4, @splat(max_v)));

        if (dstFormatScale(state.dst_format)) |sc|
            ctx.dst_scale_vec = hoistConst(b, F32x4, sc);

        if (base.format.isFloat(state.src_format) and !base.format.isFloat(state.dst_format)) {
            const scale = base.format.getScale(state.dst_format);
            const lo: F32x4 = .{
                if (base.format.isUnsignedComponent(state.dst_format, 0)) 0.0 else -scale[0],
                if (base.format.isUnsignedComponent(state.dst_format, 1)) 0.0 else -scale[1],
                if (base.format.isUnsignedComponent(state.dst_format, 2)) 0.0 else -scale[2],
                if (base.format.isUnsignedComponent(state.dst_format, 3)) 0.0 else -scale[3],
            };
            ctx.apply_scale_hi = hoistConst(b, F32x4, scale);
            ctx.apply_scale_lo = hoistConst(b, F32x4, lo);
        }

        const is_src_srgb = base.format.isSrgb(state.src_format);
        const is_dst_srgb = base.format.isSrgb(state.dst_format);
        ctx.convert_src_srgb_at_read = state.allow_srgb_conversion and is_src_srgb and (isSrgb8Format(state.src_format) or is_src_compressed);

        if (ctx.convert_src_srgb_at_read and isSrgb8Format(state.src_format)) {
            ctx.srgb8_lut = b.constPtr(u32, &srgb8_to_linear_lut);
            ctx.inv_u8_f32 = hoistConst(b, f32, 1.0 / 255.0);
        }

        if (state.allow_srgb_conversion and is_dst_srgb) {
            ctx.lin_to_srgb_lut = b.constPtr(u32, &linear_to_srgb_lut);
            ctx.lin_to_srgb_cutoff_vec = hoistConst(b, F32x4, @as(F32x4, @splat(lin_to_srgb_cutoff)));
            ctx.lin_to_srgb_cutoff_sel = hoistConst(b, F32x4, F32x4{ lin_to_srgb_cutoff, lin_to_srgb_cutoff, lin_to_srgb_cutoff, -1.0 });
            ctx.lin_to_srgb_slope_vec = hoistConst(b, F32x4, F32x4{ 12.92, 12.92, 12.92, 1.0 });
            ctx.lin_to_srgb_min_bits_vec = hoistConst(b, U32x4, @as(U32x4, @splat(lin_to_srgb_min_bits)));
            ctx.lin_to_srgb_max_idx_vec = hoistConst(b, U32x4, @as(U32x4, @splat(@as(u32, @intCast(lin_to_srgb_len - 1)))));
        }

        if (state.src_format == .b10g11r11_ufloat_pack32)
            ctx.ufloat11_lut = b.constPtr(u32, &ufloat11_lut);

        if (is_src_compressed)
            ctx.fn_read_compressed = hoistFnPtr(b, @TypeOf(helperReadCompressed), &helperReadCompressed);
        if (isF16Format(state.src_format))
            ctx.fn_read_f16 = hoistFnPtr(b, @TypeOf(helperReadF16), &helperReadF16);
        if (isF16Format(state.dst_format))
            ctx.fn_write_f16 = hoistFnPtr(b, @TypeOf(helperWriteF16), &helperWriteF16);
        if (isUFloatFormat(state.dst_format))
            ctx.fn_write_ufloat = hoistFnPtr(b, @TypeOf(helperWriteUFloat), &helperWriteUFloat);
    }

    const block_height = if (is_src_compressed) base.format.blockHeight(state.src_format) else 1;
    const sample_stride = if (!raw_copy and !are_both_int and !is_linear and state.src_samples > 1 and state.dst_samples == 1 and !base.format.isUnnormalizedInteger(state.src_format))
        src_slice_pitch.mul(dim.iz.as(i64))
    else
        undefined;

    var z_loop = b.forRange(i32, z0, z1, 1);
    {
        var z_val = z_loop.iv.as(f32).fma(depth_ratio, pos_z);
        var src_slice0: jet.Ptr(u8) = undefined;
        var src_slice1: jet.Ptr(u8) = undefined;
        var fz: jet.Val(F32x4) = undefined;
        var iz_w: jet.Val(F32x4) = undefined;

        if (is_linear) {
            if (state.clamp_to_edge)
                z_val = z_val.max(half_f32).min(dim.fz_m_half);
            const fz0 = z_val.sub(half_f32);
            const iz0 = fz0.as(i32).max(0);
            src_slice0 = src_base.addBytes(iz0.as(i64).mul(src_slice_pitch));
            if (state.filter_3D) {
                const iz1 = iz0.add(1).min(dim.max_iz);
                fz = b.splat(F32x4, fz0.sub(iz0.as(f32)));
                iz_w = ctx.one_f32x4.sub(fz);
                src_slice1 = src_base.addBytes(iz1.as(i64).mul(src_slice_pitch));
            }
        } else {
            var iz = z_val.as(i32);
            if (state.clamp_to_edge)
                iz = iz.max(0).min(dim.max_iz);
            src_slice0 = src_base.addBytes(iz.as(i64).mul(src_slice_pitch));
        }

        const dst_row = dst_slice.ptr().addBytes(y0.as(i64).mul(dst_row_pitch)).addBytes(dst_x0_bytes).toVar();

        var y_loop = b.forRange(i32, y0, y1, 1);
        {
            var y_val = y_loop.iv.as(f32).fma(height_ratio, pos_y);
            var row_slice: RowSlice = .{
                .row00 = undefined,
                .fz = fz,
                .iz_w = iz_w,
            };

            if (is_linear) {
                if (state.clamp_to_edge)
                    y_val = y_val.max(half_f32).min(dim.fy_m_half);
                const fy0 = y_val.sub(half_f32);
                const iy0 = fy0.as(i32).max(0);
                const iy1 = iy0.add(1).min(dim.max_iy);
                row_slice.fy = b.splat(F32x4, fy0.sub(iy0.as(f32)));
                row_slice.iy_w = ctx.one_f32x4.sub(row_slice.fy);

                if (is_src_compressed) {
                    const uy0 = iy0.as(u32);
                    const uy1 = iy1.as(u32);
                    const by0 = emitDivSize(uy0, block_height).as(i64).mul(src_row_pitch);
                    const by1 = emitDivSize(uy1, block_height).as(i64).mul(src_row_pitch);
                    row_slice.in_y0 = emitRemSize(uy0, block_height);
                    row_slice.in_y1 = emitRemSize(uy1, block_height);
                    row_slice.row00 = src_slice0.addBytes(by0);
                    row_slice.row10 = src_slice0.addBytes(by1);
                    if (state.filter_3D) {
                        row_slice.row01 = src_slice1.addBytes(by0);
                        row_slice.row11 = src_slice1.addBytes(by1);
                    }
                } else {
                    const row0_off = iy0.as(i64).mul(src_row_pitch);
                    const row1_off = iy1.as(i64).mul(src_row_pitch);
                    row_slice.row00 = src_slice0.addBytes(row0_off);
                    row_slice.row10 = src_slice0.addBytes(row1_off);
                    if (state.filter_3D) {
                        row_slice.row01 = src_slice1.addBytes(row0_off);
                        row_slice.row11 = src_slice1.addBytes(row1_off);
                    }
                }
            } else {
                var iy = y_val.as(i32);
                if (state.clamp_to_edge)
                    iy = iy.max(0).min(dim.max_iy);
                if (is_src_compressed) {
                    const uy = iy.as(u32);
                    const by = emitDivSize(uy, block_height).as(i64).mul(src_row_pitch);
                    row_slice.in_y0 = emitRemSize(uy, block_height);
                    row_slice.row00 = src_slice0.addBytes(by);
                } else {
                    row_slice.row00 = src_slice0.addBytes(iy.as(i64).mul(src_row_pitch));
                }
            }

            const dst_px = dst_row.ptr().toVar();

            var x_loop = b.forRange(i32, x0, x1, 1);
            {
                const x = x_loop.iv.as(f32).fma(width_ratio, pos_x);

                if (raw_copy) {
                    var ix = x.as(i32);
                    if (state.clamp_to_edge)
                        ix = ix.max(0).min(dim.max_ix);
                    const raw_val = emitLoadRaw(row_slice.row00.addBytes(emitMulSize(ix.as(i64), src_texel_size)), dst_texel_size);
                    emitWriteRawSamples(dst_px.ptr(), raw_val, dst_slice_pitch, state.dst_samples);
                } else if (are_both_int) {
                    var ix = x.as(i32);
                    if (state.clamp_to_edge)
                        ix = ix.max(0).min(dim.max_ix);
                    const color = try emitReadInt4(b, &ctx, row_slice.row00.addBytes(emitMulSize(ix.as(i64), src_texel_size)), state.src_format);
                    const sample_dst = dst_px.ptr().toVar();
                    for (0..state.dst_samples) |sample_idx| {
                        try emitWriteInt4(b, &ctx, color, sample_dst.ptr(), state.dst_format);
                        if (sample_idx + 1 < state.dst_samples)
                            sample_dst.advanceBytes(dst_slice_pitch);
                    }
                } else {
                    const color = try emitSample(b, &ctx, row_slice, x, dim, sample_stride, state, is_linear);
                    const sample_dst = dst_px.ptr().toVar();
                    for (0..state.dst_samples) |sample_idx| {
                        try emitWriteFloat4(b, &ctx, color, sample_dst.ptr(), state.dst_format);
                        if (sample_idx + 1 < state.dst_samples)
                            sample_dst.advanceBytes(dst_slice_pitch);
                    }
                }

                dst_px.advanceBytes(@as(i64, @intCast(dst_texel_size)));
            }
            x_loop.end();
            dst_row.advanceBytes(dst_row_pitch);
        }
        y_loop.end();
        dst_slice.advanceBytes(dst_slice_pitch);
    }
    z_loop.end();
}

fn emitMulSize(val_i64: jet.Val(i64), size: usize) jet.Val(i64) {
    if (size == 1)
        return val_i64;
    if (std.math.isPowerOfTwo(size)) {
        const shift: u32 = @ctz(size);
        return val_i64.shl(shift);
    }
    return val_i64.mul(@as(i64, @intCast(size)));
}

fn emitDivSize(val_u32: jet.Val(u32), divisor: usize) jet.Val(u32) {
    if (divisor == 1)
        return val_u32;
    if (std.math.isPowerOfTwo(divisor)) {
        const shift: u32 = @ctz(divisor);
        return val_u32.shr(shift);
    }
    return val_u32.div(@as(u32, @intCast(divisor)));
}

fn emitRemSize(val_u32: jet.Val(u32), divisor: usize) jet.Val(u32) {
    if (divisor == 1)
        return val_u32.b.val(u32, 0);
    if (std.math.isPowerOfTwo(divisor))
        return val_u32.bitAnd(@as(u32, @intCast(divisor - 1)));
    return val_u32.rem(@as(u32, @intCast(divisor)));
}

fn emitReadRowTexel(
    b: *jet.Builder,
    ctx: *const Hoisted,
    row_base: jet.Ptr(u8),
    x: jet.Val(i32),
    in_y: jet.Val(u32),
    format: vk.Format,
) GenerateError!jet.Val(F32x4) {
    const texel_bytes = base.format.texelSize(format);
    if (base.format.isCompressed(format)) {
        const block_width = base.format.blockWidth(format);
        const ux = x.as(u32);
        const bx = emitDivSize(ux, block_width).as(i64);
        const in_x = emitRemSize(ux, block_width);
        const block_ptr = row_base.addBytes(emitMulSize(bx, texel_bytes));

        b.call(
            @TypeOf(helperReadCompressed),
            ctx.fn_read_compressed,
            .{
                block_ptr,
                @as(i32, @backingInt(format)),
                in_x,
                in_y,
                @as(u32, if (ctx.convert_src_srgb_at_read) 1 else 0),
                ctx.scratch,
            },
        );
        return ctx.scratch.loadUnaligned();
    }

    return emitReadFloat4(b, ctx, row_base.addBytes(emitMulSize(x.as(i64), texel_bytes)), format);
}

fn emitSample(
    b: *jet.Builder,
    ctx: *const Hoisted,
    row_slice: RowSlice,
    x_in: jet.Val(f32),
    dim: Dim3,
    sample_stride: jet.Val(i64),
    state: blitter.State,
    is_linear: bool,
) GenerateError!jet.Val(F32x4) {
    var apply_srgb = !ctx.convert_src_srgb_at_read;
    var color: jet.Val(F32x4) = undefined;

    if (!is_linear) {
        var ix = x_in.as(i32);
        if (state.clamp_to_edge)
            ix = ix.max(0).min(dim.max_ix);

        if (state.src_samples > 1 and state.dst_samples == 1 and !base.format.isUnnormalizedInteger(state.src_format)) {
            const sample_row = row_slice.row00.toVar();
            const acc = b.local(F32x4, ctx.zero_f32x4);

            for (0..state.src_samples) |sample_idx| {
                const sample_color = try emitReadRowTexel(b, ctx, sample_row.ptr(), ix, row_slice.in_y0, state.src_format);
                acc.addAssign(sample_color);
                if (sample_idx + 1 < state.src_samples)
                    sample_row.advanceBytes(sample_stride);
            }
            const inv_samples: f32 = 1.0 / @as(f32, @floatFromInt(state.src_samples));
            color = acc.mul(b.splat(F32x4, inv_samples));
        } else {
            color = try emitReadRowTexel(b, ctx, row_slice.row00, ix, row_slice.in_y0, state.src_format);
        }
    } else {
        var x = x_in;
        if (state.clamp_to_edge)
            x = x.max(ctx.half_f32).min(dim.fx_m_half);

        const fx0 = x.sub(ctx.half_f32);
        const ix0 = fx0.as(i32).max(0);
        const ix1 = ix0.add(1).min(dim.max_ix);

        const fx = b.splat(F32x4, fx0.sub(ix0.as(f32)));
        const ix_w = ctx.one_f32x4.sub(fx);

        if (state.filter_3D) {
            const p000 = try emitReadRowTexel(b, ctx, row_slice.row00, ix0, row_slice.in_y0, state.src_format);
            const p010 = try emitReadRowTexel(b, ctx, row_slice.row00, ix1, row_slice.in_y0, state.src_format);
            const p100 = try emitReadRowTexel(b, ctx, row_slice.row10, ix0, row_slice.in_y1, state.src_format);
            const p110 = try emitReadRowTexel(b, ctx, row_slice.row10, ix1, row_slice.in_y1, state.src_format);
            const p001 = try emitReadRowTexel(b, ctx, row_slice.row01, ix0, row_slice.in_y0, state.src_format);
            const p011 = try emitReadRowTexel(b, ctx, row_slice.row01, ix1, row_slice.in_y0, state.src_format);
            const p101 = try emitReadRowTexel(b, ctx, row_slice.row11, ix0, row_slice.in_y1, state.src_format);
            const p111 = try emitReadRowTexel(b, ctx, row_slice.row11, ix1, row_slice.in_y1, state.src_format);

            const slice0 = p110.fma(fx, p100.mul(ix_w)).fma(row_slice.fy, p010.fma(fx, p000.mul(ix_w)).mul(row_slice.iy_w));
            const slice1 = p111.fma(fx, p101.mul(ix_w)).fma(row_slice.fy, p011.fma(fx, p001.mul(ix_w)).mul(row_slice.iy_w));
            color = slice1.fma(row_slice.fz, slice0.mul(row_slice.iz_w));
        } else {
            const p00 = try emitReadRowTexel(b, ctx, row_slice.row00, ix0, row_slice.in_y0, state.src_format);
            const p01 = try emitReadRowTexel(b, ctx, row_slice.row00, ix1, row_slice.in_y0, state.src_format);
            const p10 = try emitReadRowTexel(b, ctx, row_slice.row10, ix0, row_slice.in_y1, state.src_format);
            const p11 = try emitReadRowTexel(b, ctx, row_slice.row10, ix1, row_slice.in_y1, state.src_format);

            const top = p01.fma(fx, p00.mul(ix_w));
            const bot = p11.fma(fx, p10.mul(ix_w));
            color = bot.fma(row_slice.fy, top.mul(row_slice.iy_w));
        }

        if (ctx.convert_src_srgb_at_read)
            apply_srgb = false;
    }

    return emitApplyScaleAndClamp(b, ctx, color, state, apply_srgb);
}

fn emitLinearToSrgb(b: *jet.Builder, ctx: *const Hoisted, color: jet.Val(F32x4), dst_format: vk.Format) jet.Val(F32x4) {
    const v = color.max(ctx.zero_f32x4).min(ctx.one_f32x4);
    const clamped_hi = v.max(ctx.lin_to_srgb_cutoff_vec);
    const idx_vec = clamped_hi.bitCast(U32x4)
        .shr(lin_to_srgb_shift)
        .sub(ctx.lin_to_srgb_min_bits_vec)
        .min(ctx.lin_to_srgb_max_idx_vec);

    const srgb_hi_bits = b.local(U32x4, color.bitCast(U32x4));
    const channels = srgbDestChannels(dst_format);
    if (channels >= 1)
        srgb_hi_bits.setLane(0, ctx.lin_to_srgb_lut.index(idx_vec.extract(0).as(usize)).load());
    if (channels >= 2)
        srgb_hi_bits.setLane(1, ctx.lin_to_srgb_lut.index(idx_vec.extract(1).as(usize)).load());
    if (channels >= 3)
        srgb_hi_bits.setLane(2, ctx.lin_to_srgb_lut.index(idx_vec.extract(2).as(usize)).load());

    const srgb_lo = v.mul(ctx.lin_to_srgb_slope_vec);
    return b.select(F32x4, v.lt(ctx.lin_to_srgb_cutoff_sel), srgb_lo, srgb_hi_bits.snapshot().bitCast(F32x4));
}

fn emitApplyScaleAndClamp(
    b: *jet.Builder,
    ctx: *const Hoisted,
    base_color: jet.Val(F32x4),
    state: blitter.State,
    apply_srgb: bool,
) GenerateError!jet.Val(F32x4) {
    var color = base_color;

    if (base.format.isFloat(state.src_format) and !base.format.isFloat(state.dst_format))
        color = color.min(ctx.apply_scale_hi).max(ctx.apply_scale_lo);

    const is_src_srgb = base.format.isSrgb(state.src_format);
    const is_dst_srgb = base.format.isSrgb(state.dst_format);
    if (state.allow_srgb_conversion and ((is_src_srgb and apply_srgb) or is_dst_srgb)) {
        if (is_src_srgb and apply_srgb) {
            ctx.scratch.storeUnaligned(color);
            b.call(@TypeOf(helperSrgbToRgb), &helperSrgbToRgb, .{ctx.scratch});
            color = ctx.scratch.loadUnaligned();
        } else {
            color = emitLinearToSrgb(b, ctx, color, state.dst_format);
        }
    }

    if (!base.format.isUnsigned(state.src_format) and base.format.isUnsigned(state.dst_format))
        color = color.max(ctx.zero_f32x4);

    return color;
}

fn emitSignedBits(val_u32: jet.Val(u32), comptime bits: u5) jet.Val(i32) {
    const shift: u32 = 32 - @as(u32, bits);
    return val_u32.shl(shift).as(i32).shr(shift);
}

fn emitU32ToF32(val_u32: jet.Val(u32)) jet.Val(f32) {
    return val_u32.as(u64).as(i64).as(f64).as(f32);
}

fn emitF32RoundToU32(val_f32: jet.Val(f32)) jet.Val(u32) {
    return val_f32.as(f64).roundToInt(i64).as(u32);
}

fn emitPackI32ToF32x4(
    b: *jet.Builder,
    ctx: *const Hoisted,
    r: jet.Val(i32),
    g: ?jet.Val(i32),
    bl: ?jet.Val(i32),
    a: ?jet.Val(i32),
) jet.Val(F32x4) {
    const vec = b.local(I32x4, ctx.zero_i32x4);
    vec.setLane(0, r);
    if (g) |gv|
        vec.setLane(1, gv);
    if (bl) |bv|
        vec.setLane(2, bv);
    if (a) |av| {
        vec.setLane(3, av);
    } else {
        vec.setLane(3, @as(i32, 1));
    }
    return vec.snapshot().as(F32x4);
}

fn emitReadFloat4(b: *jet.Builder, ctx: *const Hoisted, ptr: jet.Ptr(u8), src_format: vk.Format) GenerateError!jet.Val(F32x4) {
    if (ctx.convert_src_srgb_at_read and isSrgb8Format(src_format)) {
        const out_bits = b.local(U32x4, ctx.default_f32x4.bitCast(U32x4));
        switch (src_format) {
            .r8_srgb => {
                out_bits.setLane(0, ctx.srgb8_lut.index(ptr.load().as(usize)).load());
            },
            .r8g8_srgb => {
                out_bits.setLane(0, ctx.srgb8_lut.index(ptr.load().as(usize)).load());
                out_bits.setLane(1, ctx.srgb8_lut.index(ptr.byteOffset(u8, 1).load().as(usize)).load());
            },
            .r8g8b8a8_srgb, .a8b8g8r8_srgb_pack32 => {
                out_bits.setLane(0, ctx.srgb8_lut.index(ptr.load().as(usize)).load());
                out_bits.setLane(1, ctx.srgb8_lut.index(ptr.byteOffset(u8, 1).load().as(usize)).load());
                out_bits.setLane(2, ctx.srgb8_lut.index(ptr.byteOffset(u8, 2).load().as(usize)).load());
                const a_f = ptr.byteOffset(u8, 3).load().as(i32).as(f32).mul(ctx.inv_u8_f32);
                out_bits.setLane(3, a_f.bitCast(u32));
            },
            .b8g8r8a8_srgb => {
                out_bits.setLane(2, ctx.srgb8_lut.index(ptr.load().as(usize)).load());
                out_bits.setLane(1, ctx.srgb8_lut.index(ptr.byteOffset(u8, 1).load().as(usize)).load());
                out_bits.setLane(0, ctx.srgb8_lut.index(ptr.byteOffset(u8, 2).load().as(usize)).load());
                const a_f = ptr.byteOffset(u8, 3).load().as(i32).as(f32).mul(ctx.inv_u8_f32);
                out_bits.setLane(3, a_f.bitCast(u32));
            },
            else => unreachable,
        }
        return out_bits.snapshot().bitCast(F32x4);
    }

    return switch (src_format) {
        .r8_uscaled, .s8_uint => emitPackI32ToF32x4(b, ctx, ptr.load().as(i32), null, null, null),
        .r8_uint, .r8_unorm, .r8_srgb => emitPackI32ToF32x4(b, ctx, ptr.load().as(i32), null, null, null).mul(ctx.src_scale_vec),
        .r8_sscaled => emitPackI32ToF32x4(b, ctx, ptr.cast(i8).load().as(i32), null, null, null),
        .r8_sint, .r8_snorm => emitPackI32ToF32x4(b, ctx, ptr.cast(i8).load().as(i32), null, null, null)
            .mul(ctx.src_scale_vec)
            .max(ctx.neg_one_f32x4),

        .r8g8_uscaled => emitPackI32ToF32x4(b, ctx, ptr.load().as(i32), ptr.byteOffset(u8, 1).load().as(i32), null, null),
        .r8g8_uint, .r8g8_unorm, .r8g8_srgb => emitPackI32ToF32x4(
            b,
            ctx,
            ptr.load().as(i32),
            ptr.byteOffset(u8, 1).load().as(i32),
            null,
            null,
        ).mul(ctx.src_scale_vec),
        .r8g8_sscaled => emitPackI32ToF32x4(
            b,
            ctx,
            ptr.cast(i8).load().as(i32),
            ptr.byteOffset(i8, 1).load().as(i32),
            null,
            null,
        ),
        .r8g8_sint, .r8g8_snorm => emitPackI32ToF32x4(
            b,
            ctx,
            ptr.cast(i8).load().as(i32),
            ptr.byteOffset(i8, 1).load().as(i32),
            null,
            null,
        ).mul(ctx.src_scale_vec).max(ctx.neg_one_f32x4),

        .r8g8b8a8_sint,
        .r8g8b8a8_uint,
        .r8g8b8a8_srgb,
        .r8g8b8a8_unorm,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        => emitLoadU8x4AsFloat4(b, ptr).mul(ctx.src_scale_vec),
        .b8g8r8a8_srgb, .b8g8r8a8_unorm => emitLoadU8x4AsFloat4(b, ptr).swizzle(.{ 2, 1, 0, 3 }).mul(ctx.src_scale_vec),
        .r8g8b8a8_uscaled, .a8b8g8r8_uscaled_pack32 => emitLoadU8x4AsFloat4(b, ptr),
        .r8g8b8a8_sscaled, .a8b8g8r8_sscaled_pack32 => emitLoadI8x4AsFloat4(b, ptr),
        .r8g8b8a8_snorm, .a8b8g8r8_sint_pack32, .a8b8g8r8_snorm_pack32 => emitLoadI8x4AsFloat4(b, ptr)
            .mul(ctx.src_scale_vec)
            .max(ctx.neg_one_f32x4),

        .r16_uscaled, .r16_sint, .r16_uint => emitPackI32ToF32x4(b, ctx, ptr.cast(u16).load().as(i32), null, null, null),
        .r16_sscaled => emitPackI32ToF32x4(b, ctx, ptr.cast(i16).load().as(i32), null, null, null),
        .r16_snorm => emitPackI32ToF32x4(b, ctx, ptr.cast(i16).load().as(i32), null, null, null)
            .mul(ctx.src_scale_vec)
            .max(ctx.neg_one_f32x4),
        .r16_unorm, .d16_unorm => emitPackI32ToF32x4(b, ctx, ptr.cast(u16).load().as(i32), null, null, null).mul(ctx.src_scale_vec),
        .r16_sfloat => emitCallReadF16(b, ctx, ptr, 1),

        .r16g16_uscaled, .r16g16_sint, .r16g16_uint => blk: {
            const p16 = ptr.cast(u16);
            break :blk emitPackI32ToF32x4(b, ctx, p16.load().as(i32), p16.index(1).load().as(i32), null, null);
        },
        .r16g16_sscaled => blk: {
            const p16 = ptr.cast(i16);
            break :blk emitPackI32ToF32x4(b, ctx, p16.load().as(i32), p16.index(1).load().as(i32), null, null);
        },
        .r16g16_snorm => blk: {
            const p16 = ptr.cast(i16);
            break :blk emitPackI32ToF32x4(b, ctx, p16.load().as(i32), p16.index(1).load().as(i32), null, null)
                .mul(ctx.src_scale_vec)
                .max(ctx.neg_one_f32x4);
        },
        .r16g16_unorm => blk: {
            const p16 = ptr.cast(u16);
            break :blk emitPackI32ToF32x4(b, ctx, p16.load().as(i32), p16.index(1).load().as(i32), null, null).mul(ctx.src_scale_vec);
        },
        .r16g16_sfloat => emitCallReadF16(b, ctx, ptr, 2),

        .r16g16b16a16_uint, .r16g16b16a16_unorm => emitLoadU16x4AsFloat4(b, ptr).mul(ctx.src_scale_vec),
        .r16g16b16a16_uscaled => emitLoadU16x4AsFloat4(b, ptr),
        .r16g16b16a16_sscaled => emitLoadI16x4AsFloat4(b, ptr),
        .r16g16b16a16_sint, .r16g16b16a16_snorm => emitLoadI16x4AsFloat4(b, ptr)
            .mul(ctx.src_scale_vec)
            .max(ctx.neg_one_f32x4),
        .r16g16b16a16_sfloat => emitCallReadF16(b, ctx, ptr, 4),

        .x8_d24_unorm_pack32, .d24_unorm_s8_uint => blk: {
            const depth_u = ptr.cast(u32).load().bitAnd(@as(u32, 0x00ff_ffff));
            break :blk emitPackI32ToF32x4(b, ctx, depth_u.as(i32), null, null, null).mul(ctx.src_scale_vec);
        },

        .r32_sint, .r32_uint => blk: {
            const out = b.local(F32x4, ctx.default_f32x4);
            out.setLane(0, emitU32ToF32(ptr.cast(u32).load()));
            break :blk out.snapshot();
        },
        .r32_sfloat, .d32_sfloat => blk: {
            const out = b.local(U32x4, ctx.default_f32x4.bitCast(U32x4));
            out.setLane(0, ptr.cast(u32).load());
            break :blk out.snapshot().bitCast(F32x4);
        },
        .r32g32_sfloat => blk: {
            const p32 = ptr.cast(u32);
            const out = b.local(U32x4, ctx.default_f32x4.bitCast(U32x4));
            out.setLane(0, p32.load());
            out.setLane(1, p32.index(1).load());
            break :blk out.snapshot().bitCast(F32x4);
        },
        .r32g32b32_sfloat => blk: {
            const p32 = ptr.cast(u32);
            const out = b.local(U32x4, ctx.default_f32x4.bitCast(U32x4));
            out.setLane(0, p32.load());
            out.setLane(1, p32.index(1).load());
            out.setLane(2, p32.index(2).load());
            break :blk out.snapshot().bitCast(F32x4);
        },
        .r32g32b32a32_sfloat => ptr.cast(F32x4).loadUnaligned(),
        .r32g32b32a32_uint => blk: {
            const p32 = ptr.cast(u32);
            const out = b.local(F32x4, ctx.default_f32x4);
            out.setLane(0, emitU32ToF32(p32.load()));
            out.setLane(1, emitU32ToF32(p32.index(1).load()));
            out.setLane(2, emitU32ToF32(p32.index(2).load()));
            out.setLane(3, emitU32ToF32(p32.index(3).load()));
            break :blk out.snapshot();
        },

        .r4g4b4a4_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(12).bitAnd(0xF).as(i32),
                pack.shr(8).bitAnd(0xF).as(i32),
                pack.shr(4).bitAnd(0xF).as(i32),
                pack.bitAnd(0xF).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .b4g4r4a4_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(4).bitAnd(0xF).as(i32),
                pack.shr(8).bitAnd(0xF).as(i32),
                pack.shr(12).bitAnd(0xF).as(i32),
                pack.bitAnd(0xF).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .a4r4g4b4_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(8).bitAnd(0xF).as(i32),
                pack.shr(4).bitAnd(0xF).as(i32),
                pack.bitAnd(0xF).as(i32),
                pack.shr(12).bitAnd(0xF).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .a4b4g4r4_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.bitAnd(0xF).as(i32),
                pack.shr(4).bitAnd(0xF).as(i32),
                pack.shr(8).bitAnd(0xF).as(i32),
                pack.shr(12).bitAnd(0xF).as(i32),
            ).mul(ctx.src_scale_vec);
        },

        .r5g6b5_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(11).bitAnd(0x1F).as(i32),
                pack.shr(5).bitAnd(0x3F).as(i32),
                pack.bitAnd(0x1F).as(i32),
                null,
            ).mul(ctx.src_scale_vec);
        },
        .b5g6r5_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.bitAnd(0x1F).as(i32),
                pack.shr(5).bitAnd(0x3F).as(i32),
                pack.shr(11).bitAnd(0x1F).as(i32),
                null,
            ).mul(ctx.src_scale_vec);
        },
        .r5g5b5a1_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(11).bitAnd(0x1F).as(i32),
                pack.shr(6).bitAnd(0x1F).as(i32),
                pack.shr(1).bitAnd(0x1F).as(i32),
                pack.bitAnd(1).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .b5g5r5a1_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(1).bitAnd(0x1F).as(i32),
                pack.shr(6).bitAnd(0x1F).as(i32),
                pack.shr(11).bitAnd(0x1F).as(i32),
                pack.bitAnd(1).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .a1r5g5b5_unorm_pack16 => blk: {
            const pack = ptr.cast(u16).load().as(u32);
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(10).bitAnd(0x1F).as(i32),
                pack.shr(5).bitAnd(0x1F).as(i32),
                pack.bitAnd(0x1F).as(i32),
                pack.shr(15).bitAnd(1).as(i32),
            ).mul(ctx.src_scale_vec);
        },

        .a2b10g10r10_uint_pack32, .a2b10g10r10_unorm_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.bitAnd(0x3FF).as(i32),
                pack.shr(10).bitAnd(0x3FF).as(i32),
                pack.shr(20).bitAnd(0x3FF).as(i32),
                pack.shr(30).bitAnd(0x3).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .a2b10g10r10_uscaled_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.bitAnd(0x3FF).as(i32),
                pack.shr(10).bitAnd(0x3FF).as(i32),
                pack.shr(20).bitAnd(0x3FF).as(i32),
                pack.shr(30).bitAnd(0x3).as(i32),
            );
        },
        .a2b10g10r10_sscaled_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                emitSignedBits(pack.bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(30).bitAnd(0x3), 2),
            );
        },
        .a2b10g10r10_snorm_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                emitSignedBits(pack.bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(30).bitAnd(0x3), 2),
            ).mul(ctx.src_scale_vec).max(ctx.neg_one_f32x4);
        },

        .a2r10g10b10_uint_pack32, .a2r10g10b10_unorm_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(20).bitAnd(0x3FF).as(i32),
                pack.shr(10).bitAnd(0x3FF).as(i32),
                pack.bitAnd(0x3FF).as(i32),
                pack.shr(30).bitAnd(0x3).as(i32),
            ).mul(ctx.src_scale_vec);
        },
        .a2r10g10b10_uscaled_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                pack.shr(20).bitAnd(0x3FF).as(i32),
                pack.shr(10).bitAnd(0x3FF).as(i32),
                pack.bitAnd(0x3FF).as(i32),
                pack.shr(30).bitAnd(0x3).as(i32),
            );
        },
        .a2r10g10b10_sscaled_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10),
                emitSignedBits(pack.bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(30).bitAnd(0x3), 2),
            );
        },
        .a2r10g10b10_snorm_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            break :blk emitPackI32ToF32x4(
                b,
                ctx,
                emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10),
                emitSignedBits(pack.bitAnd(0x3FF), 10),
                emitSignedBits(pack.shr(30).bitAnd(0x3), 2),
            ).mul(ctx.src_scale_vec).max(ctx.neg_one_f32x4);
        },

        .b10g11r11_ufloat_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const out_bits = b.local(U32x4, ctx.default_f32x4.bitCast(U32x4));
            out_bits.setLane(0, ctx.ufloat11_lut.index(pack.bitAnd(0x7FF).as(usize)).load());
            out_bits.setLane(1, ctx.ufloat11_lut.index(pack.shr(11).bitAnd(0x7FF).as(usize)).load());
            out_bits.setLane(2, ctx.ufloat11_lut.index(pack.shr(22).bitAnd(0x3FF).shl(1).as(usize)).load());
            break :blk out_bits.snapshot().bitCast(F32x4);
        },
        .e5b9g9r9_ufloat_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const rgb_i = b.local(I32x4, ctx.zero_i32x4);
            rgb_i.setLane(0, pack.bitAnd(0x1FF).as(i32));
            rgb_i.setLane(1, pack.shr(9).bitAnd(0x1FF).as(i32));
            rgb_i.setLane(2, pack.shr(18).bitAnd(0x1FF).as(i32));
            const scale_bits = pack.shr(27).add(@as(u32, 103)).shl(23);
            const scale_vec = b.splat(U32x4, scale_bits).bitCast(F32x4);
            const rgb_f = rgb_i.snapshot().as(F32x4).mul(scale_vec);
            const out_bits = b.local(U32x4, rgb_f.bitCast(U32x4));
            out_bits.setLane(3, @as(u32, @bitCast(@as(f32, 1.0))));
            break :blk out_bits.snapshot().bitCast(F32x4);
        },

        else => return error.Unsupported,
    };
}

fn emitWriteFloat4(b: *jet.Builder, ctx: *const Hoisted, c: jet.Val(F32x4), ptr: jet.Ptr(u8), dst_format: vk.Format) GenerateError!void {
    const color = c.max(ctx.dst_clamp_min).min(ctx.dst_clamp_max);

    switch (dst_format) {
        .r8_unorm, .r8_srgb, .s8_uint => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            ptr.store(q.extract(0).max(0).min(255).as(u8));
        },
        .r8_snorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            ptr.cast(i8).store(q.extract(0).as(i8));
        },

        .r8g8_unorm, .r8g8_srgb => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            const r = q.extract(0).max(0).min(255).as(u32);
            const g = q.extract(1).max(0).min(255).as(u32);
            ptr.cast(u16).store(r.bitOr(g.shl(8)).as(u16));
        },
        .r8g8_snorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            const r = q.extract(0).as(u32).bitAnd(0xFF);
            const g = q.extract(1).as(u32).bitAnd(0xFF);
            ptr.cast(u16).store(r.bitOr(g.shl(8)).as(u16));
        },

        .r8g8b8a8_unorm,
        .r8g8b8a8_srgb,
        .r8g8b8a8_uint,
        .r8g8b8a8_uscaled,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_uscaled_pack32,
        => emitStoreFloat4AsU8x4(b, ptr, color.mul(ctx.dst_scale_vec)),

        .b8g8r8a8_unorm, .b8g8r8a8_srgb => emitStoreFloat4AsU8x4(b, ptr, color.swizzle(.{ 2, 1, 0, 3 }).mul(ctx.dst_scale_vec)),

        .r8g8b8a8_snorm, .a8b8g8r8_sint_pack32, .a8b8g8r8_snorm_pack32 => emitStoreFloat4AsI8x4(b, ptr, color.mul(ctx.dst_scale_vec)),

        .r16_sint, .r16_uint => ptr.cast(u16).store(color.extract(0).roundToInt(i32).as(u16)),
        .r16_snorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            ptr.cast(i16).store(q.extract(0).as(i16));
        },
        .r16_unorm, .d16_unorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            ptr.cast(u16).store(q.extract(0).max(0).min(65535).as(u16));
        },
        .r16_sfloat => emitCallWriteF16(b, ctx, color, ptr, 1),

        .r16g16_snorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            const r = q.extract(0).as(u32).bitAnd(0xFFFF);
            const g = q.extract(1).as(u32).bitAnd(0xFFFF);
            ptr.cast(u32).store(r.bitOr(g.shl(16)));
        },
        .r16g16_unorm => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            const r = q.extract(0).max(0).min(65535).as(u32);
            const g = q.extract(1).max(0).min(65535).as(u32);
            ptr.cast(u32).store(r.bitOr(g.shl(16)));
        },
        .r16g16_uint => {
            const q = color.roundToInt(I32x4);
            const r = q.extract(0).as(u32).bitAnd(0xFFFF);
            const g = q.extract(1).as(u32).bitAnd(0xFFFF);
            ptr.cast(u32).store(r.bitOr(g.shl(16)));
        },
        .r16g16_sfloat => emitCallWriteF16(b, ctx, color, ptr, 2),

        .r16g16b16a16_uint, .r16g16b16a16_unorm => emitStoreFloat4AsU16x4(b, ptr, color.mul(ctx.dst_scale_vec)),
        .r16g16b16a16_sint, .r16g16b16a16_snorm => emitStoreFloat4AsI16x4(b, ptr, color.mul(ctx.dst_scale_vec)),
        .r16g16b16a16_sfloat => emitCallWriteF16(b, ctx, color, ptr, 4),

        .x8_d24_unorm_pack32, .d24_unorm_s8_uint => {
            const p32 = ptr.cast(u32);
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4);
            const depth = q.extract(0).as(u32).bitAnd(@as(u32, 0x00ff_ffff));
            const preserved = p32.load().bitAnd(@as(u32, 0xff00_0000));
            p32.store(preserved.bitOr(depth));
        },

        .r32_sint, .r32_uint => ptr.cast(u32).store(emitF32RoundToU32(color.extract(0))),
        .r32_sfloat, .d32_sfloat => ptr.cast(u32).store(color.bitCast(U32x4).extract(0)),
        .r32g32_sfloat => {
            const tmp = color.materialize();
            b.emit(b.compiler.vecStore(.store64_u64, ptr.mem(), tmp, 1, 0));
        },
        .r32g32b32a32_sfloat => ptr.cast(F32x4).storeUnaligned(color),
        .r32g32b32a32_uint => {
            const p32 = ptr.cast(u32);
            p32.store(emitF32RoundToU32(color.extract(0)));
            p32.index(1).store(emitF32RoundToU32(color.extract(1)));
            p32.index(2).store(emitF32RoundToU32(color.extract(2)));
            p32.index(3).store(emitF32RoundToU32(color.extract(3)));
        },

        .r4g4b4a4_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0xF);
            const g = q.extract(1).bitAnd(0xF);
            const bl = q.extract(2).bitAnd(0xF);
            const a = q.extract(3).bitAnd(0xF);
            ptr.cast(u16).store(r.shl(12).bitOr(g.shl(8)).bitOr(bl.shl(4)).bitOr(a).as(u16));
        },
        .b4g4r4a4_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0xF);
            const g = q.extract(1).bitAnd(0xF);
            const bl = q.extract(2).bitAnd(0xF);
            const a = q.extract(3).bitAnd(0xF);
            ptr.cast(u16).store(bl.shl(12).bitOr(g.shl(8)).bitOr(r.shl(4)).bitOr(a).as(u16));
        },
        .a4r4g4b4_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0xF);
            const g = q.extract(1).bitAnd(0xF);
            const bl = q.extract(2).bitAnd(0xF);
            const a = q.extract(3).bitAnd(0xF);
            ptr.cast(u16).store(a.shl(12).bitOr(r.shl(8)).bitOr(g.shl(4)).bitOr(bl).as(u16));
        },
        .a4b4g4r4_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0xF);
            const g = q.extract(1).bitAnd(0xF);
            const bl = q.extract(2).bitAnd(0xF);
            const a = q.extract(3).bitAnd(0xF);
            ptr.cast(u16).store(a.shl(12).bitOr(bl.shl(8)).bitOr(g.shl(4)).bitOr(r).as(u16));
        },

        .r5g6b5_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x1F);
            const g = q.extract(1).bitAnd(0x3F);
            const bl = q.extract(2).bitAnd(0x1F);
            ptr.cast(u16).store(r.shl(11).bitOr(g.shl(5)).bitOr(bl).as(u16));
        },
        .b5g6r5_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x1F);
            const g = q.extract(1).bitAnd(0x3F);
            const bl = q.extract(2).bitAnd(0x1F);
            ptr.cast(u16).store(bl.shl(11).bitOr(g.shl(5)).bitOr(r).as(u16));
        },
        .r5g5b5a1_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x1F);
            const g = q.extract(1).bitAnd(0x1F);
            const bl = q.extract(2).bitAnd(0x1F);
            const a = q.extract(3).bitAnd(1);
            ptr.cast(u16).store(r.shl(11).bitOr(g.shl(6)).bitOr(bl.shl(1)).bitOr(a).as(u16));
        },
        .b5g5r5a1_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x1F);
            const g = q.extract(1).bitAnd(0x1F);
            const bl = q.extract(2).bitAnd(0x1F);
            const a = q.extract(3).bitAnd(1);
            ptr.cast(u16).store(bl.shl(11).bitOr(g.shl(6)).bitOr(r.shl(1)).bitOr(a).as(u16));
        },
        .a1r5g5b5_unorm_pack16 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x1F);
            const g = q.extract(1).bitAnd(0x1F);
            const bl = q.extract(2).bitAnd(0x1F);
            const a = q.extract(3).bitAnd(1);
            ptr.cast(u16).store(bl.bitOr(g.shl(5)).bitOr(r.shl(10)).bitOr(a.shl(15)).as(u16));
        },

        .a2r10g10b10_uint_pack32, .a2r10g10b10_unorm_pack32 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x3FF);
            const g = q.extract(1).bitAnd(0x3FF);
            const bl = q.extract(2).bitAnd(0x3FF);
            const a = q.extract(3).bitAnd(0x3);
            ptr.cast(u32).store(bl.bitOr(g.shl(10)).bitOr(r.shl(20)).bitOr(a.shl(30)));
        },
        .a2b10g10r10_uint_pack32, .a2b10g10r10_unorm_pack32 => {
            const q = color.mul(ctx.dst_scale_vec).roundToInt(I32x4).bitCast(U32x4);
            const r = q.extract(0).bitAnd(0x3FF);
            const g = q.extract(1).bitAnd(0x3FF);
            const bl = q.extract(2).bitAnd(0x3FF);
            const a = q.extract(3).bitAnd(0x3);
            ptr.cast(u32).store(r.bitOr(g.shl(10)).bitOr(bl.shl(20)).bitOr(a.shl(30)));
        },

        .b10g11r11_ufloat_pack32, .e5b9g9r9_ufloat_pack32 => {
            ctx.scratch.storeUnaligned(color);
            b.call(@TypeOf(helperWriteUFloat), ctx.fn_write_ufloat, .{ ctx.scratch, ptr, @as(i32, @backingInt(dst_format)) });
        },

        else => return error.Unsupported,
    }
}

fn emitReadInt4(b: *jet.Builder, ctx: *const Hoisted, ptr: jet.Ptr(u8), src_format: vk.Format) GenerateError!jet.Val(U32x4) {
    return switch (src_format) {
        .r8_uint, .s8_uint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.load().as(u32));
            break :blk out.snapshot();
        },
        .r8_sint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.cast(i8).load().as(i32).as(u32));
            break :blk out.snapshot();
        },
        .r8g8_uint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.load().as(u32));
            out.setLane(1, ptr.byteOffset(u8, 1).load().as(u32));
            break :blk out.snapshot();
        },
        .r8g8_sint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.cast(i8).load().as(i32).as(u32));
            out.setLane(1, ptr.byteOffset(i8, 1).load().as(i32).as(u32));
            break :blk out.snapshot();
        },
        .r8g8b8a8_uint,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_snorm_pack32,
        => emitLoadU8x4AsU32x4(b, ptr),
        .r8g8b8a8_sint, .a8b8g8r8_sint_pack32 => emitLoadI8x4AsU32x4(b, ptr),

        .r16_uint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.cast(u16).load().as(u32));
            break :blk out.snapshot();
        },
        .r16_sint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.cast(i16).load().as(i32).as(u32));
            break :blk out.snapshot();
        },
        .r16g16_uint => blk: {
            const p16 = ptr.cast(u16);
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, p16.load().as(u32));
            out.setLane(1, p16.index(1).load().as(u32));
            break :blk out.snapshot();
        },
        .r16g16_sint => blk: {
            const p16 = ptr.cast(i16);
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, p16.load().as(i32).as(u32));
            out.setLane(1, p16.index(1).load().as(i32).as(u32));
            break :blk out.snapshot();
        },
        .r16g16b16a16_uint => emitLoadU16x4AsU32x4(b, ptr),
        .r16g16b16a16_sint => emitLoadI16x4AsU32x4(b, ptr),

        .r32_uint, .r32_sint => blk: {
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, ptr.cast(u32).load());
            break :blk out.snapshot();
        },
        .r32g32_uint, .r32g32_sint => blk: {
            const p32 = ptr.cast(u32);
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, p32.load());
            out.setLane(1, p32.index(1).load());
            break :blk out.snapshot();
        },
        .r32g32b32_uint, .r32g32b32_sint => blk: {
            const p32 = ptr.cast(u32);
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, p32.load());
            out.setLane(1, p32.index(1).load());
            out.setLane(2, p32.index(2).load());
            break :blk out.snapshot();
        },
        .r32g32b32a32_uint, .r32g32b32a32_sint => ptr.cast(U32x4).loadUnaligned(),

        .a2b10g10r10_unorm_pack32, .a2b10g10r10_uint_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, pack.bitAnd(0x3FF));
            out.setLane(1, pack.shr(10).bitAnd(0x3FF));
            out.setLane(2, pack.shr(20).bitAnd(0x3FF));
            out.setLane(3, pack.shr(30).bitAnd(0x3));
            break :blk out.snapshot();
        },
        .a2b10g10r10_sint_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(0, emitSignedBits(pack.bitAnd(0x3FF), 10).as(u32));
            out.setLane(1, emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10).as(u32));
            out.setLane(2, emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10).as(u32));
            out.setLane(3, emitSignedBits(pack.shr(30).bitAnd(0x3), 2).as(u32));
            break :blk out.snapshot();
        },

        .a2r10g10b10_unorm_pack32, .a2r10g10b10_uint_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(2, pack.bitAnd(0x3FF));
            out.setLane(1, pack.shr(10).bitAnd(0x3FF));
            out.setLane(0, pack.shr(20).bitAnd(0x3FF));
            out.setLane(3, pack.shr(30).bitAnd(0x3));
            break :blk out.snapshot();
        },
        .a2r10g10b10_sint_pack32 => blk: {
            const pack = ptr.cast(u32).load();
            const out = b.local(U32x4, ctx.default_u32x4);
            out.setLane(2, emitSignedBits(pack.bitAnd(0x3FF), 10).as(u32));
            out.setLane(1, emitSignedBits(pack.shr(10).bitAnd(0x3FF), 10).as(u32));
            out.setLane(0, emitSignedBits(pack.shr(20).bitAnd(0x3FF), 10).as(u32));
            out.setLane(3, emitSignedBits(pack.shr(30).bitAnd(0x3), 2).as(u32));
            break :blk out.snapshot();
        },

        else => return error.Unsupported,
    };
}

fn emitWriteInt4(b: *jet.Builder, ctx: *const Hoisted, c: jet.Val(U32x4), ptr: jet.Ptr(u8), dst_format: vk.Format) GenerateError!void {
    var color = c;
    switch (dst_format) {
        .a2r10g10b10_uint_pack32,
        .a2b10g10r10_uint_pack32,
        .a8b8g8r8_uint_pack32,
        .r8g8b8a8_uint,
        .r8g8b8_uint,
        .r8g8_uint,
        .r8_uint,
        .r8g8b8a8_uscaled,
        .r8g8b8_uscaled,
        .r8g8_uscaled,
        .r8_uscaled,
        .r16g16b16a16_uint,
        .r16g16b16_uint,
        .r16g16_uint,
        .r16_uint,
        .r16g16b16a16_uscaled,
        .r16g16b16_uscaled,
        .r16g16_uscaled,
        .r16_uscaled,
        => {
            color = color.min(ctx.int_clamp_u_max);
        },
        .a8b8g8r8_sint_pack32,
        .r8g8b8a8_sint,
        .r8g8_sint,
        .r8_sint,
        .r8g8b8a8_sscaled,
        .r8g8b8_sscaled,
        .r8g8_sscaled,
        .r8_sscaled,
        .r16g16b16a16_sint,
        .r16g16b16_sint,
        .r16g16_sint,
        .r16_sint,
        .r16g16b16a16_sscaled,
        .r16g16b16_sscaled,
        .r16g16_sscaled,
        .r16_sscaled,
        => {
            color = color.bitCast(I32x4)
                .max(ctx.int_clamp_i_min)
                .min(ctx.int_clamp_i_max)
                .bitCast(U32x4);
        },
        else => {},
    }

    switch (dst_format) {
        .r8_uint, .r8_sint, .s8_uint => ptr.store(color.extract(0).as(u8)),
        .r8g8_uint, .r8g8_sint => {
            const r = color.extract(0).bitAnd(0xFF);
            const g = color.extract(1).bitAnd(0xFF);
            ptr.cast(u16).store(r.bitOr(g.shl(8)).as(u16));
        },
        .r8g8b8a8_uint,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_uscaled_pack32,
        => emitStoreI32x4AsU8x4(b, ptr, color.bitCast(I32x4)),

        .r8g8b8a8_sint, .a8b8g8r8_sint_pack32 => emitStoreI32x4AsI8x4(b, ptr, color.bitCast(I32x4)),

        .r16_uint, .r16_sint => ptr.cast(u16).store(color.extract(0).as(u16)),
        .r16g16_uint, .r16g16_sint => {
            const r = color.extract(0).bitAnd(0xFFFF);
            const g = color.extract(1).bitAnd(0xFFFF);
            ptr.cast(u32).store(r.bitOr(g.shl(16)));
        },
        .r16g16b16a16_uint => emitStoreI32x4AsU16x4(b, ptr, color.bitCast(I32x4)),
        .r16g16b16a16_sint => emitStoreI32x4AsI16x4(b, ptr, color.bitCast(I32x4)),

        .r32_uint, .r32_sint => ptr.cast(u32).store(color.extract(0)),
        .r32g32_uint, .r32g32_sint => {
            const tmp = color.materialize();
            b.emit(b.compiler.vecStore(.store64_u64, ptr.mem(), tmp, 1, 0));
        },
        .r32g32b32a32_uint, .r32g32b32a32_sint => ptr.cast(U32x4).storeUnaligned(color),

        .a2r10g10b10_unorm_pack32,
        .a2r10g10b10_uint_pack32,
        .a2r10g10b10_uscaled_pack32,
        .a2r10g10b10_sscaled_pack32,
        => {
            const r = color.extract(0);
            const g = color.extract(1);
            const bl = color.extract(2);
            const a = color.extract(3);
            ptr.cast(u32).store(r.shl(20).bitOr(bl).bitOr(g.shl(10)).bitOr(a.shl(30)));
        },
        .a2b10g10r10_unorm_pack32, .a2b10g10r10_uint_pack32 => {
            const r = color.extract(0).bitAnd(0x3FF);
            const g = color.extract(1).bitAnd(0x3FF);
            const bl = color.extract(2).bitAnd(0x3FF);
            const a = color.extract(3).bitAnd(0x3);
            ptr.cast(u32).store(r.bitOr(g.shl(10)).bitOr(bl.shl(20)).bitOr(a.shl(30)));
        },

        else => return error.Unsupported,
    }
}

fn fastSrgbToLinearChannel(v: f32) f32 {
    const clamped = @min(@max(v, 0.0), 1.0);
    const scaled = clamped * 1024.0;
    const idx: usize = @intFromFloat(scaled);
    if (idx >= 1024)
        return srgb_curve_lut[1024];
    const frac = scaled - @as(f32, @floatFromInt(idx));
    return srgb_curve_lut[idx] + (srgb_curve_lut[idx + 1] - srgb_curve_lut[idx]) * frac;
}

fn fastSrgbToRgb(c: F32x4) F32x4 {
    return .{
        fastSrgbToLinearChannel(c[0]),
        fastSrgbToLinearChannel(c[1]),
        fastSrgbToLinearChannel(c[2]),
        c[3],
    };
}

fn helperReadCompressed(block_ptr: [*]const u8, format_raw: i32, in_x: u32, in_y: u32, convert_srgb: u32, out: *F32x4) callconv(.c) void {
    const format: vk.Format = @fromBackingInt(format_raw);
    const block_size = base.format.texelSize(format);
    var c = compressed.readFloat4(block_ptr[0..block_size], format, in_x, in_y);
    if (convert_srgb != 0)
        c = fastSrgbToRgb(c);
    out.* = c;
}

fn helperSrgbToRgb(color: *F32x4) callconv(.c) void {
    color.* = fastSrgbToRgb(color.*);
}

fn helperReadF16(ptr: [*]const u8, count: u32, out: *F32x4) callconv(.c) void {
    var c: F32x4 = .{ 0.0, 0.0, 0.0, 1.0 };
    if (count >= 1)
        c[0] = std.mem.bytesToValue(f16, ptr[0..2]);
    if (count >= 2)
        c[1] = std.mem.bytesToValue(f16, ptr[2..4]);
    if (count >= 4) {
        c[2] = std.mem.bytesToValue(f16, ptr[4..6]);
        c[3] = std.mem.bytesToValue(f16, ptr[6..8]);
    }
    out.* = c;
}

fn helperWriteF16(color: *const F32x4, ptr: [*]u8, count: u32) callconv(.c) void {
    const c = color.*;
    if (count >= 1)
        std.mem.bytesAsValue(f16, ptr[0..2]).* = @floatCast(c[0]);
    if (count >= 2)
        std.mem.bytesAsValue(f16, ptr[2..4]).* = @floatCast(c[1]);
    if (count >= 4) {
        std.mem.bytesAsValue(f16, ptr[4..6]).* = @floatCast(c[2]);
        std.mem.bytesAsValue(f16, ptr[6..8]).* = @floatCast(c[3]);
    }
}

fn encodeUFloatFast(value: f32, comptime mantissa_bits: u5) u32 {
    const max_exponent: u32 = 31;
    if (std.math.isNan(value))
        return (max_exponent << mantissa_bits) | 1;
    if (std.math.isInf(value))
        return max_exponent << mantissa_bits;
    if (value <= 0.0)
        return 0;

    const bits: u32 = @bitCast(value);
    const f_exp: i32 = @as(i32, @intCast((bits >> 23) & 0xFF)) - 127;
    const adjusted_exponent = f_exp + 15;

    if (adjusted_exponent >= @as(i32, max_exponent))
        return max_exponent << mantissa_bits;

    if (adjusted_exponent <= 0) {
        const sub_scale: f32 = @floatFromInt(@as(u32, 1) << (mantissa_bits + 14));
        return @intFromFloat(@round(value * sub_scale));
    }

    const frac_bits = bits & 0x7FFFFF;
    const shift: u5 = 23 - mantissa_bits;
    var mantissa = (frac_bits + (@as(u32, 1) << (shift - 1))) >> shift;
    var exp_bits: u32 = @intCast(adjusted_exponent);

    if (mantissa == (@as(u32, 1) << mantissa_bits)) {
        mantissa = 0;
        exp_bits += 1;
        if (exp_bits >= max_exponent)
            return max_exponent << mantissa_bits;
    }

    return (exp_bits << mantissa_bits) | mantissa;
}

fn encodeE5B9G9R9Fast(color: F32x4) u32 {
    const max_value: f32 = 511.0 * @as(f32, @bitCast(@as(u32, (127 + 31 - 15 - 9) << 23)));
    const r = if (std.math.isNan(color[0]) or color[0] <= 0.0) 0.0 else @min(color[0], max_value);
    const g = if (std.math.isNan(color[1]) or color[1] <= 0.0) 0.0 else @min(color[1], max_value);
    const bl = if (std.math.isNan(color[2]) or color[2] <= 0.0) 0.0 else @min(color[2], max_value);

    const max_c = @max(r, @max(g, bl));
    if (max_c == 0.0)
        return 0;

    const bits: u32 = @bitCast(max_c);
    const f_exp: i32 = @as(i32, @intCast((bits >> 23) & 0xFF)) - 127 + 1;
    const exp_i = std.math.clamp(f_exp + 15, 0, 31);
    var exponent: u32 = @intCast(exp_i);

    var inv_scale: f32 = @bitCast((127 + 24 - exponent) << 23);
    const rounded_max: u32 = @intFromFloat(@round(max_c * inv_scale));
    if (rounded_max > 0x1FF and exponent < 31) {
        exponent += 1;
        inv_scale *= 0.5;
    }

    const rm: u32 = @min(@as(u32, @intFromFloat(@round(r * inv_scale))), 0x1FF);
    const gm: u32 = @min(@as(u32, @intFromFloat(@round(g * inv_scale))), 0x1FF);
    const bm: u32 = @min(@as(u32, @intFromFloat(@round(bl * inv_scale))), 0x1FF);

    return rm | (gm << 9) | (bm << 18) | (exponent << 27);
}

fn helperWriteUFloat(color: *const F32x4, ptr: [*]u8, format_raw: i32) callconv(.c) void {
    const format: vk.Format = @fromBackingInt(format_raw);
    const c = color.*;
    const packed_val: u32 = switch (format) {
        .b10g11r11_ufloat_pack32 => encodeUFloatFast(c[0], 6) |
            (encodeUFloatFast(c[1], 6) << 11) |
            (encodeUFloatFast(c[2], 5) << 22),
        .e5b9g9r9_ufloat_pack32 => encodeE5B9G9R9Fast(c),
        else => 0,
    };
    std.mem.bytesAsValue(u32, ptr[0..4]).* = packed_val;
}

fn emitCallReadF16(b: *jet.Builder, ctx: *const Hoisted, ptr: jet.Ptr(u8), count: u32) jet.Val(F32x4) {
    b.call(@TypeOf(helperReadF16), ctx.fn_read_f16, .{ ptr, count, ctx.scratch });
    return ctx.scratch.loadUnaligned();
}

fn emitCallWriteF16(b: *jet.Builder, ctx: *const Hoisted, color: jet.Val(F32x4), ptr: jet.Ptr(u8), count: u32) void {
    ctx.scratch.storeUnaligned(color);
    b.call(@TypeOf(helperWriteF16), ctx.fn_write_f16, .{ ctx.scratch, ptr, count });
}

fn loadPtr(comptime T: type, field_ptr: anytype) jet.Ptr(T) {
    return .{
        .b = field_ptr.b,
        .base = field_ptr.load().materialize(),
        .disp = 0,
    };
}

fn emitLoadRaw(ptr: jet.Ptr(u8), texel_size: usize) RawTexel {
    var result: RawTexel = .{};
    var offset: i64 = 0;
    var remaining = texel_size;

    while (remaining > 0) {
        const idx = result.chunk_count;
        result.offsets[idx] = offset;
        if (remaining >= 16) {
            result.chunks[idx] = .{ .b16 = ptr.byteOffset(u8, offset).cast(U32x4).loadUnaligned() };
            offset += 16;
            remaining -= 16;
        } else if (remaining >= 8) {
            result.chunks[idx] = .{ .b8 = ptr.byteOffset(u8, offset).cast(u64).load() };
            offset += 8;
            remaining -= 8;
        } else if (remaining >= 4) {
            result.chunks[idx] = .{ .b4 = ptr.byteOffset(u8, offset).cast(u32).load() };
            offset += 4;
            remaining -= 4;
        } else if (remaining >= 2) {
            result.chunks[idx] = .{ .b2 = ptr.byteOffset(u8, offset).cast(u16).load() };
            offset += 2;
            remaining -= 2;
        } else {
            result.chunks[idx] = .{ .b1 = ptr.byteOffset(u8, offset).load() };
            offset += 1;
            remaining -= 1;
        }
        result.chunk_count += 1;
    }

    return result;
}

fn emitStoreRaw(ptr: jet.Ptr(u8), value: RawTexel) void {
    for (0..value.chunk_count) |idx| {
        const dst = ptr.byteOffset(u8, value.offsets[idx]);
        switch (value.chunks[idx]) {
            .b1 => |v| dst.store(v),
            .b2 => |v| dst.cast(u16).store(v),
            .b4 => |v| dst.cast(u32).store(v),
            .b8 => |v| dst.cast(u64).store(v),
            .b16 => |v| dst.cast(U32x4).storeUnaligned(v),
        }
    }
}

fn emitWriteRawSamples(
    dst_px: jet.Ptr(u8),
    value: RawTexel,
    dst_slice_pitch: jet.Val(i64),
    dst_samples: usize,
) void {
    if (dst_samples == 1) {
        emitStoreRaw(dst_px, value);
        return;
    }
    const sample_ptr = dst_px.toVar();
    for (0..dst_samples) |sample_idx| {
        emitStoreRaw(sample_ptr.ptr(), value);
        if (sample_idx + 1 < dst_samples)
            sample_ptr.advanceBytes(dst_slice_pitch);
    }
}

fn emitLoadU8x4AsU32x4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(U32x4) {
    const vec = b.allocReg(U32x4);
    b.emit(b.compiler.vecLoad(.load_cvt32_u8_to_u32, vec, ptr.mem(), 1, 0));
    return .{ .b = b, .storage = .{ .reg = vec } };
}

fn emitLoadI8x4AsU32x4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(U32x4) {
    const vec = b.allocReg(U32x4);
    b.emit(b.compiler.vecLoad(.load_cvt32_i8_to_i32, vec, ptr.mem(), 1, 0));
    return .{ .b = b, .storage = .{ .reg = vec } };
}

fn emitLoadU16x4AsU32x4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(U32x4) {
    const vec = b.allocReg(U32x4);
    b.emit(b.compiler.vecLoad(.load_cvt64_u16_to_u32, vec, ptr.mem(), 1, 0));
    return .{ .b = b, .storage = .{ .reg = vec } };
}

fn emitLoadI16x4AsU32x4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(U32x4) {
    const vec = b.allocReg(U32x4);
    b.emit(b.compiler.vecLoad(.load_cvt64_i16_to_i32, vec, ptr.mem(), 1, 0));
    return .{ .b = b, .storage = .{ .reg = vec } };
}

fn emitLoadU8x4AsFloat4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(F32x4) {
    return emitLoadU8x4AsU32x4(b, ptr).bitCast(I32x4).as(F32x4);
}

fn emitLoadI8x4AsFloat4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(F32x4) {
    return emitLoadI8x4AsU32x4(b, ptr).bitCast(I32x4).as(F32x4);
}

fn emitLoadU16x4AsFloat4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(F32x4) {
    return emitLoadU16x4AsU32x4(b, ptr).bitCast(I32x4).as(F32x4);
}

fn emitLoadI16x4AsFloat4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(F32x4) {
    return emitLoadI16x4AsU32x4(b, ptr).bitCast(I32x4).as(F32x4);
}

fn emitStoreI32x4AsU8x4(b: *jet.Builder, ptr: jet.Ptr(u8), vals: jet.Val(I32x4)) void {
    const v = vals.materialize();
    const tmp = b.allocReg(I32x4);
    b.emit(b.compiler.vecBinary(.packs_i32_i16, tmp, v, v));
    b.emit(b.compiler.vecBinary(.packs_i16_u8, tmp, tmp, tmp));
    b.emit(b.compiler.vecStore(.store32_u32, ptr.mem(), tmp, 1, 0));
}

fn emitStoreI32x4AsI8x4(b: *jet.Builder, ptr: jet.Ptr(u8), vals: jet.Val(I32x4)) void {
    const v = vals.materialize();
    const tmp = b.allocReg(I32x4);
    b.emit(b.compiler.vecBinary(.packs_i32_i16, tmp, v, v));
    b.emit(b.compiler.vecBinary(.packs_i16_i8, tmp, tmp, tmp));
    b.emit(b.compiler.vecStore(.store32_u32, ptr.mem(), tmp, 1, 0));
}

fn emitStoreI32x4AsU16x4(b: *jet.Builder, ptr: jet.Ptr(u8), vals: jet.Val(I32x4)) void {
    const v = vals.materialize();
    const tmp = b.allocReg(I32x4);
    b.emit(b.compiler.vecBinary(.packs_i32_u16, tmp, v, v));
    b.emit(b.compiler.vecStore(.store64_u64, ptr.mem(), tmp, 1, 0));
}

fn emitStoreI32x4AsI16x4(b: *jet.Builder, ptr: jet.Ptr(u8), vals: jet.Val(I32x4)) void {
    const v = vals.materialize();
    const tmp = b.allocReg(I32x4);
    b.emit(b.compiler.vecBinary(.packs_i32_i16, tmp, v, v));
    b.emit(b.compiler.vecStore(.store64_u64, ptr.mem(), tmp, 1, 0));
}

fn emitStoreFloat4AsU8x4(b: *jet.Builder, ptr: jet.Ptr(u8), scaled_color: jet.Val(F32x4)) void {
    emitStoreI32x4AsU8x4(b, ptr, scaled_color.roundToInt(I32x4));
}

fn emitStoreFloat4AsI8x4(b: *jet.Builder, ptr: jet.Ptr(u8), scaled_color: jet.Val(F32x4)) void {
    emitStoreI32x4AsI8x4(b, ptr, scaled_color.roundToInt(I32x4));
}

fn emitStoreFloat4AsU16x4(b: *jet.Builder, ptr: jet.Ptr(u8), scaled_color: jet.Val(F32x4)) void {
    emitStoreI32x4AsU16x4(b, ptr, scaled_color.roundToInt(I32x4));
}

fn emitStoreFloat4AsI16x4(b: *jet.Builder, ptr: jet.Ptr(u8), scaled_color: jet.Val(F32x4)) void {
    emitStoreI32x4AsI16x4(b, ptr, scaled_color.roundToInt(I32x4));
}

fn validateDstBounds(data: blitter.BlitData, dst_samples: usize, dst_texel_size: usize) bool {
    const last_z: usize = @intCast(data.dst_offset_1.z - 1);
    const max_slice = std.math.add(usize, last_z, dst_samples - 1) catch return false;
    const last_y: usize = @intCast(data.dst_offset_1.y - 1);
    const last_x: usize = @intCast(data.dst_offset_1.x - 1);

    const slice_off = std.math.mul(usize, max_slice, data.dst_slice_pitch_bytes) catch return false;
    const row_off = std.math.mul(usize, last_y, data.dst_row_pitch_bytes) catch return false;
    const px_off = std.math.mul(usize, last_x, dst_texel_size) catch return false;

    const end = blk: {
        const a = std.math.add(usize, slice_off, row_off) catch return false;
        const c = std.math.add(usize, a, px_off) catch return false;
        break :blk std.math.add(usize, c, dst_texel_size) catch return false;
    };
    return end <= data.dst_map.len;
}

fn validateSrcBounds(state: blitter.State, data: blitter.BlitData, src_texel_size: usize) bool {
    const dim_x_i: i32 = @intFromFloat(data.dim[0]);
    const dim_y_i: i32 = @intFromFloat(data.dim[1]);
    const dim_z_i: i32 = @intFromFloat(data.dim[2]);
    if (dim_x_i <= 0 or dim_y_i <= 0 or dim_z_i <= 0)
        return false;

    if (!state.clamp_to_edge) {
        const z_filter: vk.Filter = if (state.filter_3D) state.filter else .nearest;
        if (!coordsInBounds(data.pos[0], data.width_ratio, data.dst_offset_0.x, data.dst_offset_1.x - 1, dim_x_i, state.filter))
            return false;
        if (!coordsInBounds(data.pos[1], data.height_ratio, data.dst_offset_0.y, data.dst_offset_1.y - 1, dim_y_i, state.filter))
            return false;
        if (!coordsInBounds(data.pos[2], data.depth_ratio, data.dst_offset_0.z, data.dst_offset_1.z - 1, dim_z_i, z_filter))
            return false;
    }

    const block_width = base.format.blockWidth(state.src_format);
    const block_height = base.format.blockHeight(state.src_format);
    const max_bx: usize = @divTrunc(@as(usize, @intCast(dim_x_i - 1)), block_width);
    const max_by: usize = @divTrunc(@as(usize, @intCast(dim_y_i - 1)), block_height);

    const total_slices = std.math.mul(usize, @intCast(dim_z_i), state.src_samples) catch return false;
    const slice_off = std.math.mul(usize, total_slices - 1, data.src_slice_pitch_bytes) catch return false;
    const row_off = std.math.mul(usize, max_by, data.src_row_pitch_bytes) catch return false;
    const px_off = std.math.mul(usize, max_bx, src_texel_size) catch return false;

    const end = blk: {
        const a = std.math.add(usize, slice_off, row_off) catch return false;
        const c = std.math.add(usize, a, px_off) catch return false;
        break :blk std.math.add(usize, c, src_texel_size) catch return false;
    };
    return end <= data.src_map.len;
}

fn coordsInBounds(pos: f32, ratio: f32, first: i32, last: i32, dim: i32, filter: vk.Filter) bool {
    const c0 = pos + @as(f32, @floatFromInt(first)) * ratio;
    const c1 = pos + @as(f32, @floatFromInt(last)) * ratio;
    const lo = @min(c0, c1);
    const hi = @max(c0, c1);
    if (filter == .nearest) {
        if (lo < 0.0)
            return false;
        const max_idx: i32 = @intFromFloat(hi);
        return max_idx >= 0 and max_idx < dim;
    }
    const max_idx: i32 = @intFromFloat(hi - 0.5);
    return max_idx < dim;
}

const std = @import("std");
const vk = @import("vulkan");
const base = @import("base");
const jet = @import("../../jet/jet.zig");
const RoutineCache = @import("../routine_cache.zig").RoutineCache;
const blitter = @import("blitter.zig");

const F32x4 = @Vector(4, f32);
const U32x4 = @Vector(4, u32);
const I32x4 = @Vector(4, i32);

pub const Cache = RoutineCache(blitter.State, KernelFn, 256);

const GenerateError = error{Unsupported};

pub const BlitParams = extern struct {
    src_ptr: [*]const u8,
    dst_ptr: [*]u8,
    clear_texel: [16]u8,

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

pub const KernelFn = fn (*const BlitParams) callconv(.c) void;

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
        if (base.format.isCompressed(state.src_format))
            return false;

        const src_texel_size = base.format.texelSize(state.src_format);
        if (src_texel_size == 0)
            return false;

        if (!validateSrcBounds(state, data, src_texel_size))
            return false;
    }

    const handle = cache.getOrCompile(io, state, compile) orelse return false;
    defer handle.release(io);

    const params: BlitParams = .{
        .src_ptr = data.src_map.ptr,
        .dst_ptr = data.dst_map.ptr,
        .clear_texel = clear_texel,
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

const RawWidth = enum { b1, b2, b4, b8, b16 };

fn rawWidthFor(texel_size: usize) ?RawWidth {
    return switch (texel_size) {
        1 => .b1,
        2 => .b2,
        4 => .b4,
        8 => .b8,
        16 => .b16,
        else => null,
    };
}

const RawTexel = union(RawWidth) {
    b1: jet.Val(u8),
    b2: jet.Val(u16),
    b4: jet.Val(u32),
    b8: jet.Val(u64),
    b16: jet.Val(U32x4),
};

fn generate(f: *jet.Function(KernelFn), state: blitter.State) GenerateError!void {
    const b = &f.b;
    const params = f.arg(0);

    const is_src_int = base.format.isUint(state.src_format) or base.format.isSint(state.src_format);
    const is_dst_int = base.format.isUint(state.dst_format) or base.format.isSint(state.dst_format);
    const are_both_int = is_src_int and is_dst_int;
    const dst_texel_size = base.format.texelSize(state.dst_format);
    const src_texel_size = base.format.texelSize(state.src_format);

    if (dst_texel_size == 0)
        return error.Unsupported;
    if (!state.clear and (src_texel_size == 0 or base.format.isCompressed(state.src_format)))
        return error.Unsupported;

    const raw_dst_width = rawWidthFor(dst_texel_size);
    const raw_copy = !state.clear and
        state.filter == .nearest and
        state.src_samples == 1 and
        !state.allow_srgb_conversion and
        state.src_format == state.dst_format and
        raw_dst_width != null;

    const clear_val: RawTexel = if (state.clear) blk: {
        const width = raw_dst_width orelse return error.Unsupported;
        break :blk emitLoadRaw(params.field(.clear_texel).cast(u8), width);
    } else undefined;

    const src_base = loadPtr(u8, params.field(.src_ptr));
    const dst_base = loadPtr(u8, params.field(.dst_ptr));
    const src_slice_pitch = params.field(.src_slice_pitch_bytes).load().as(i64);
    const src_row_pitch = params.field(.src_row_pitch_bytes).load().as(i64);
    const dst_slice_pitch = params.field(.dst_slice_pitch_bytes).load().as(i64);
    const dst_row_pitch = params.field(.dst_row_pitch_bytes).load().as(i64);

    const x0 = params.field(.dst_x0).load();
    const y0 = params.field(.dst_y0).load();
    const z0 = params.field(.dst_z0).load();
    const x1 = params.field(.dst_x1).load();
    const y1 = params.field(.dst_y1).load();
    const z1 = params.field(.dst_z1).load();

    const pos_x = if (!state.clear) params.field(.pos_x).load() else undefined;
    const pos_y = if (!state.clear) params.field(.pos_y).load() else undefined;
    const pos_z = if (!state.clear) params.field(.pos_z).load() else undefined;
    const width_ratio = if (!state.clear) params.field(.width_ratio).load() else undefined;
    const height_ratio = if (!state.clear) params.field(.height_ratio).load() else undefined;
    const depth_ratio = if (!state.clear) params.field(.depth_ratio).load() else undefined;
    const dim_x = if (!state.clear) params.field(.dim_x).load() else undefined;
    const dim_y = if (!state.clear) params.field(.dim_y).load() else undefined;
    const dim_z = if (!state.clear) params.field(.dim_z).load() else undefined;
    const dim: Dim3 = if (!state.clear) .{
        .fx = dim_x,
        .fy = dim_y,
        .fz = dim_z,
        .max_ix = dim_x.as(i32).sub(1),
        .max_iy = dim_y.as(i32).sub(1),
        .max_iz = dim_z.as(i32).sub(1),
        .iz = dim_z.as(i32),
    } else undefined;

    const dst_x0_bytes = emitMulSize(x0.as(i64), dst_texel_size);
    const dst_slice = dst_base.addBytes(z0.as(i64).mul(dst_slice_pitch)).toVar();

    var z_loop = b.forRange(i32, z0, z1, 1);
    {
        const z = if (!state.clear) z_loop.iv.as(f32).fma(depth_ratio, pos_z) else undefined;
        const dst_row = dst_slice.ptr().addBytes(y0.as(i64).mul(dst_row_pitch)).addBytes(dst_x0_bytes).toVar();

        var y_loop = b.forRange(i32, y0, y1, 1);
        {
            const y = if (!state.clear) y_loop.iv.as(f32).fma(height_ratio, pos_y) else undefined;
            const dst_px = dst_row.ptr().toVar();

            var x_loop = b.forRange(i32, x0, x1, 1);
            {
                if (state.clear) {
                    emitWriteRawSamples(dst_px.ptr(), clear_val, dst_slice_pitch, state.dst_samples);
                } else {
                    const x = x_loop.iv.as(f32).fma(width_ratio, pos_x);

                    if (raw_copy) {
                        var ix = x.as(i32);
                        var iy = y.as(i32);
                        var iz = z.as(i32);
                        if (state.clamp_to_edge) {
                            ix = ix.max(0).min(dim.max_ix);
                            iy = iy.max(0).min(dim.max_iy);
                            iz = iz.max(0).min(dim.max_iz);
                        }
                        const src_off = emitComputeOffset3D(ix, iy, iz, src_slice_pitch, src_row_pitch, src_texel_size);
                        const raw_val = emitLoadRaw(src_base.addBytes(src_off), raw_dst_width.?);
                        emitWriteRawSamples(dst_px.ptr(), raw_val, dst_slice_pitch, state.dst_samples);
                    } else if (are_both_int) {
                        var ix = x.as(i32);
                        var iy = y.as(i32);
                        var iz = z.as(i32);
                        if (state.clamp_to_edge) {
                            ix = ix.max(0).min(dim.max_ix);
                            iy = iy.max(0).min(dim.max_iy);
                            iz = iz.max(0).min(dim.max_iz);
                        }
                        const src_off = emitComputeOffset3D(ix, iy, iz, src_slice_pitch, src_row_pitch, src_texel_size);
                        const color = try emitReadInt4(b, src_base.addBytes(src_off), state.src_format);
                        const sample_dst = dst_px.ptr().toVar();
                        for (0..state.dst_samples) |sample_idx| {
                            try emitWriteInt4(b, color, sample_dst.ptr(), state.dst_format);
                            if (sample_idx + 1 < state.dst_samples)
                                sample_dst.advanceBytes(dst_slice_pitch);
                        }
                    } else {
                        const color = try emitSample(b, src_base, x, y, z, dim, src_slice_pitch, src_row_pitch, state);
                        const sample_dst = dst_px.ptr().toVar();
                        for (0..state.dst_samples) |sample_idx| {
                            try emitWriteFloat4(b, color, sample_dst.ptr(), state.dst_format);
                            if (sample_idx + 1 < state.dst_samples)
                                sample_dst.advanceBytes(dst_slice_pitch);
                        }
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

const Dim3 = struct {
    fx: jet.Val(f32),
    fy: jet.Val(f32),
    fz: jet.Val(f32),
    max_ix: jet.Val(i32),
    max_iy: jet.Val(i32),
    max_iz: jet.Val(i32),
    iz: jet.Val(i32),
};

fn emitMulSize(val_i64: jet.Val(i64), size: usize) jet.Val(i64) {
    if (size == 1)
        return val_i64;
    if (std.math.isPowerOfTwo(size)) {
        const shift: u32 = @ctz(size);
        return val_i64.shl(shift);
    }
    return val_i64.mul(@as(i64, @intCast(size)));
}

fn emitComputeOffset3D(
    x: jet.Val(i32),
    y: jet.Val(i32),
    z: jet.Val(i32),
    slice_bytes: jet.Val(i64),
    pitch_bytes: jet.Val(i64),
    texel_bytes: usize,
) jet.Val(i64) {
    return z.as(i64).mul(slice_bytes)
        .add(y.as(i64).mul(pitch_bytes))
        .add(emitMulSize(x.as(i64), texel_bytes));
}

fn emitSample(
    b: *jet.Builder,
    src_base: jet.Ptr(u8),
    x_in: jet.Val(f32),
    y_in: jet.Val(f32),
    z_in: jet.Val(f32),
    dim: Dim3,
    slice_bytes: jet.Val(i64),
    pitch_bytes: jet.Val(i64),
    state: blitter.State,
) GenerateError!jet.Val(F32x4) {
    const src_texel_size = base.format.texelSize(state.src_format);
    var apply_srgb = true;
    var color: jet.Val(F32x4) = undefined;

    if (state.filter == .nearest or base.format.isUnnormalizedInteger(state.src_format)) {
        var ix = x_in.as(i32);
        var iy = y_in.as(i32);
        var iz = z_in.as(i32);

        if (state.clamp_to_edge) {
            ix = ix.max(0).min(dim.max_ix);
            iy = iy.max(0).min(dim.max_iy);
            iz = iz.max(0).min(dim.max_iz);
        }

        const base_off = emitComputeOffset3D(ix, iy, iz, slice_bytes, pitch_bytes, src_texel_size);

        if (state.src_samples > 1 and state.dst_samples == 1 and !base.format.isUnnormalizedInteger(state.src_format)) {
            const sample_stride = slice_bytes.mul(dim.iz.as(i64));
            const sample_ptr = src_base.addBytes(base_off).toVar();
            const acc = b.local(F32x4, @as(F32x4, @splat(0.0)));

            for (0..state.src_samples) |sample_idx| {
                var sample_color = try emitReadFloat4(b, sample_ptr.ptr(), state.src_format);
                if (state.allow_srgb_conversion and base.format.isSrgb(state.src_format)) {
                    sample_color = try emitApplyScaleAndClamp(b, sample_color, state, true);
                    apply_srgb = false;
                }
                acc.addAssign(sample_color);
                if (sample_idx + 1 < state.src_samples)
                    sample_ptr.advanceBytes(sample_stride);
            }
            const inv_samples: f32 = 1.0 / @as(f32, @floatFromInt(state.src_samples));
            color = acc.mul(b.splat(F32x4, inv_samples));
        } else {
            color = try emitReadFloat4(b, src_base.addBytes(base_off), state.src_format);
        }
    } else {
        var x = x_in;
        var y = y_in;
        var z = z_in;

        if (state.clamp_to_edge) {
            x = x.max(0.5).min(dim.fx.sub(0.5));
            y = y.max(0.5).min(dim.fy.sub(0.5));
            z = z.max(0.5).min(dim.fz.sub(0.5));
        }

        const fx0 = x.sub(0.5);
        const fy0 = y.sub(0.5);
        const fz0 = z.sub(0.5);

        const ix0 = fx0.as(i32).max(0);
        const iy0 = fy0.as(i32).max(0);
        const iz0 = fz0.as(i32).max(0);

        const ix1 = ix0.add(1).min(dim.max_ix);
        const iy1 = iy0.add(1).min(dim.max_iy);

        const fx = b.splat(F32x4, fx0.sub(ix0.as(f32)));
        const fy = b.splat(F32x4, fy0.sub(iy0.as(f32)));
        const ix = b.val(F32x4, @as(F32x4, @splat(1.0))).sub(fx);
        const iy = b.val(F32x4, @as(F32x4, @splat(1.0))).sub(fy);

        if (state.filter_3D) {
            const iz1 = iz0.add(1).min(dim.max_iz);
            const fz = b.splat(F32x4, fz0.sub(iz0.as(f32)));
            const iz = b.val(F32x4, @as(F32x4, @splat(1.0))).sub(fz);

            var p000 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy0, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p010 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy0, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p100 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy1, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p110 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy1, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p001 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy0, iz1, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p011 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy0, iz1, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p101 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy1, iz1, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p111 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy1, iz1, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);

            if (state.allow_srgb_conversion and base.format.isSrgb(state.src_format)) {
                p000 = try emitApplyScaleAndClamp(b, p000, state, true);
                p010 = try emitApplyScaleAndClamp(b, p010, state, true);
                p100 = try emitApplyScaleAndClamp(b, p100, state, true);
                p110 = try emitApplyScaleAndClamp(b, p110, state, true);
                p001 = try emitApplyScaleAndClamp(b, p001, state, true);
                p011 = try emitApplyScaleAndClamp(b, p011, state, true);
                p101 = try emitApplyScaleAndClamp(b, p101, state, true);
                p111 = try emitApplyScaleAndClamp(b, p111, state, true);
                apply_srgb = false;
            }

            const slice0 = p110.fma(fx, p100.mul(ix)).fma(fy, p010.fma(fx, p000.mul(ix)).mul(iy));
            const slice1 = p111.fma(fx, p101.mul(ix)).fma(fy, p011.fma(fx, p001.mul(ix)).mul(iy));
            color = slice1.fma(fz, slice0.mul(iz));
        } else {
            var p00 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy0, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p01 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy0, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p10 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix0, iy1, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);
            var p11 = try emitReadFloat4(b, src_base.addBytes(emitComputeOffset3D(ix1, iy1, iz0, slice_bytes, pitch_bytes, src_texel_size)), state.src_format);

            if (state.allow_srgb_conversion and base.format.isSrgb(state.src_format)) {
                p00 = try emitApplyScaleAndClamp(b, p00, state, true);
                p01 = try emitApplyScaleAndClamp(b, p01, state, true);
                p10 = try emitApplyScaleAndClamp(b, p10, state, true);
                p11 = try emitApplyScaleAndClamp(b, p11, state, true);
                apply_srgb = false;
            }

            const top = p01.fma(fx, p00.mul(ix));
            const bot = p11.fma(fx, p10.mul(ix));
            color = bot.fma(fy, top.mul(iy));
        }
    }

    return emitApplyScaleAndClamp(b, color, state, apply_srgb);
}

fn emitApplyScaleAndClamp(
    b: *jet.Builder,
    base_color: jet.Val(F32x4),
    state: blitter.State,
    apply_srgb: bool,
) GenerateError!jet.Val(F32x4) {
    var color = base_color;

    const is_src_srgb = base.format.isSrgb(state.src_format);
    const is_dst_srgb = base.format.isSrgb(state.dst_format);
    if (state.allow_srgb_conversion and ((is_src_srgb and apply_srgb) or is_dst_srgb))
        return error.Unsupported;

    if (base.format.isFloat(state.src_format) and !base.format.isFloat(state.dst_format)) {
        const hi: F32x4 = if (base.format.isUnorm(state.dst_format) or base.format.isSnorm(state.dst_format))
            @splat(1.0)
        else
            base.format.getScale(state.dst_format);
        const lo: F32x4 = .{
            if (base.format.isUnsignedComponent(state.dst_format, 0)) 0.0 else -hi[0],
            if (base.format.isUnsignedComponent(state.dst_format, 1)) 0.0 else -hi[1],
            if (base.format.isUnsignedComponent(state.dst_format, 2)) 0.0 else -hi[2],
            if (base.format.isUnsignedComponent(state.dst_format, 3)) 0.0 else -hi[3],
        };
        color = color.min(b.val(F32x4, hi)).max(b.val(F32x4, lo));
    }

    if (!base.format.isUnsigned(state.src_format) and base.format.isUnsigned(state.dst_format))
        color = color.max(b.val(F32x4, @as(F32x4, @splat(0.0))));

    return color;
}

fn emitReadFloat4(b: *jet.Builder, ptr: jet.Ptr(u8), src_format: vk.Format) GenerateError!jet.Val(F32x4) {
    const inv_u8: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u8)));
    const inv_u16: f32 = 1.0 / @as(f32, @floatFromInt(std.math.maxInt(u16)));
    const default_color = b.val(F32x4, F32x4{ 0.0, 0.0, 0.0, 1.0 });

    return switch (src_format) {
        .r8_unorm, .r8_srgb => blk: {
            const r = ptr.load().as(i32).as(f32).mul(inv_u8);
            break :blk default_color.insert(0, r);
        },
        .r8g8_unorm, .r8g8_srgb => blk: {
            const r = ptr.load().as(i32).as(f32).mul(inv_u8);
            const g = ptr.byteOffset(u8, 1).load().as(i32).as(f32).mul(inv_u8);
            break :blk default_color.insert(0, r).insert(1, g);
        },
        .r8g8b8a8_unorm, .r8g8b8a8_srgb, .a8b8g8r8_unorm_pack32, .a8b8g8r8_srgb_pack32 => emitLoadU8x4AsFloat4(b, ptr).mul(b.splat(F32x4, inv_u8)),
        .b8g8r8a8_unorm, .b8g8r8a8_srgb => emitLoadU8x4AsFloat4(b, ptr).swizzle(.{ 2, 1, 0, 3 }).mul(b.splat(F32x4, inv_u8)),

        .r16_unorm, .d16_unorm => blk: {
            const r = ptr.cast(u16).load().as(i32).as(f32).mul(inv_u16);
            break :blk default_color.insert(0, r);
        },
        .r16g16_unorm => blk: {
            const p16 = ptr.cast(u16);
            const r = p16.load().as(i32).as(f32).mul(inv_u16);
            const g = p16.index(1).load().as(i32).as(f32).mul(inv_u16);
            break :blk default_color.insert(0, r).insert(1, g);
        },
        .r16g16b16a16_unorm => emitLoadU16x4AsFloat4(b, ptr).mul(b.splat(F32x4, inv_u16)),

        .r32_sfloat, .d32_sfloat => default_color.insert(0, ptr.cast(f32).loadUnaligned()),
        .r32g32_sfloat => blk: {
            const pf = ptr.cast(f32);
            break :blk default_color.insert(0, pf.loadUnaligned()).insert(1, pf.index(1).loadUnaligned());
        },
        .r32g32b32a32_sfloat => ptr.cast(F32x4).loadUnaligned(),

        else => return error.Unsupported,
    };
}

fn emitWriteFloat4(b: *jet.Builder, color: jet.Val(F32x4), ptr: jet.Ptr(u8), dst_format: vk.Format) GenerateError!void {
    const max_u8_f: f32 = @floatFromInt(std.math.maxInt(u8));
    const max_u16_f: f32 = @floatFromInt(std.math.maxInt(u16));

    switch (dst_format) {
        .r8_unorm, .r8_srgb => {
            const r = color.extract(0).mul(max_u8_f).roundToInt(i32).max(0).min(255).as(u8);
            ptr.store(r);
        },
        .r8g8_unorm, .r8g8_srgb => {
            const r = color.extract(0).mul(max_u8_f).roundToInt(i32).max(0).min(255).as(u8);
            const g = color.extract(1).mul(max_u8_f).roundToInt(i32).max(0).min(255).as(u8);
            ptr.store(r);
            ptr.byteOffset(u8, 1).store(g);
        },
        .r8g8b8a8_unorm, .r8g8b8a8_srgb, .a8b8g8r8_unorm_pack32, .a8b8g8r8_srgb_pack32 => {
            emitStoreFloat4AsU8x4(b, ptr, color.mul(b.splat(F32x4, max_u8_f)));
        },
        .b8g8r8a8_unorm, .b8g8r8a8_srgb => {
            emitStoreFloat4AsU8x4(b, ptr, color.swizzle(.{ 2, 1, 0, 3 }).mul(b.splat(F32x4, max_u8_f)));
        },

        .r16_unorm, .d16_unorm => {
            const r = color.extract(0).mul(max_u16_f).roundToInt(i32).max(0).min(65535).as(u16);
            ptr.cast(u16).store(r);
        },
        .r16g16_unorm => {
            const p16 = ptr.cast(u16);
            const r = color.extract(0).mul(max_u16_f).roundToInt(i32).max(0).min(65535).as(u16);
            const g = color.extract(1).mul(max_u16_f).roundToInt(i32).max(0).min(65535).as(u16);
            p16.store(r);
            p16.index(1).store(g);
        },
        .r16g16b16a16_unorm => {
            const scaled = color.mul(b.splat(F32x4, max_u16_f)).roundToInt(I32x4)
                .max(b.val(I32x4, @as(I32x4, @splat(0))))
                .min(b.val(I32x4, @as(I32x4, @splat(65535))));
            const p16 = ptr.cast(u16);
            p16.store(scaled.extract(0).as(u16));
            p16.index(1).store(scaled.extract(1).as(u16));
            p16.index(2).store(scaled.extract(2).as(u16));
            p16.index(3).store(scaled.extract(3).as(u16));
        },

        .r32_sfloat, .d32_sfloat => ptr.cast(f32).storeUnaligned(color.extract(0)),
        .r32g32_sfloat => {
            const pf = ptr.cast(f32);
            pf.storeUnaligned(color.extract(0));
            pf.index(1).storeUnaligned(color.extract(1));
        },
        .r32g32b32a32_sfloat => ptr.cast(F32x4).storeUnaligned(color),

        else => return error.Unsupported,
    }
}

fn emitReadInt4(b: *jet.Builder, ptr: jet.Ptr(u8), src_format: vk.Format) GenerateError!jet.Val(U32x4) {
    const default_color = b.val(U32x4, U32x4{ 0, 0, 0, 1 });

    return switch (src_format) {
        .r8_uint, .s8_uint => default_color.insert(0, ptr.load().as(u32)),
        .r8_sint => default_color.insert(0, ptr.cast(i8).load().as(i32).as(u32)),
        .r8g8_uint => default_color
            .insert(0, ptr.load().as(u32))
            .insert(1, ptr.byteOffset(u8, 1).load().as(u32)),
        .r8g8_sint => default_color
            .insert(0, ptr.cast(i8).load().as(i32).as(u32))
            .insert(1, ptr.byteOffset(i8, 1).load().as(i32).as(u32)),
        .r8g8b8a8_uint, .a8b8g8r8_uint_pack32 => emitLoadU8x4AsU32x4(b, ptr),
        .r8g8b8a8_sint, .a8b8g8r8_sint_pack32 => emitLoadI8x4AsU32x4(b, ptr),

        .r16_uint => default_color.insert(0, ptr.cast(u16).load().as(u32)),
        .r16_sint => default_color.insert(0, ptr.cast(i16).load().as(i32).as(u32)),
        .r16g16_uint => blk: {
            const p16 = ptr.cast(u16);
            break :blk default_color.insert(0, p16.load().as(u32)).insert(1, p16.index(1).load().as(u32));
        },
        .r16g16_sint => blk: {
            const p16 = ptr.cast(i16);
            break :blk default_color.insert(0, p16.load().as(i32).as(u32)).insert(1, p16.index(1).load().as(i32).as(u32));
        },
        .r16g16b16a16_uint => emitLoadU16x4AsU32x4(b, ptr),
        .r16g16b16a16_sint => emitLoadI16x4AsU32x4(b, ptr),

        .r32_uint, .r32_sint => default_color.insert(0, ptr.cast(u32).load()),
        .r32g32_uint, .r32g32_sint => blk: {
            const p32 = ptr.cast(u32);
            break :blk default_color.insert(0, p32.load()).insert(1, p32.index(1).load());
        },
        .r32g32b32a32_uint, .r32g32b32a32_sint => ptr.cast(U32x4).loadUnaligned(),

        else => return error.Unsupported,
    };
}

fn emitWriteInt4(b: *jet.Builder, c: jet.Val(U32x4), ptr: jet.Ptr(u8), dst_format: vk.Format) GenerateError!void {
    var color = c;
    switch (dst_format) {
        .r8_uint, .r8g8_uint, .r8g8b8a8_uint, .a8b8g8r8_uint_pack32 => {
            color = color.min(b.val(U32x4, @as(U32x4, @splat(0xFF))));
        },
        .r16_uint, .r16g16_uint, .r16g16b16a16_uint => {
            color = color.min(b.val(U32x4, @as(U32x4, @splat(0xFFFF))));
        },
        .r8_sint, .r8g8_sint, .r8g8b8a8_sint, .a8b8g8r8_sint_pack32 => {
            const signed = color.bitCast(I32x4)
                .max(b.val(I32x4, @as(I32x4, @splat(-0x80))))
                .min(b.val(I32x4, @as(I32x4, @splat(0x7F))));
            color = signed.bitCast(U32x4);
        },
        .r16_sint, .r16g16_sint, .r16g16b16a16_sint => {
            const signed = color.bitCast(I32x4)
                .max(b.val(I32x4, @as(I32x4, @splat(-0x8000))))
                .min(b.val(I32x4, @as(I32x4, @splat(0x7FFF))));
            color = signed.bitCast(U32x4);
        },
        else => {},
    }

    switch (dst_format) {
        .r8_uint, .r8_sint, .s8_uint => ptr.store(color.extract(0).as(u8)),
        .r8g8_uint, .r8g8_sint => {
            ptr.store(color.extract(0).as(u8));
            ptr.byteOffset(u8, 1).store(color.extract(1).as(u8));
        },
        .r8g8b8a8_uint, .r8g8b8a8_sint, .a8b8g8r8_uint_pack32, .a8b8g8r8_sint_pack32 => {
            ptr.store(color.extract(0).as(u8));
            ptr.byteOffset(u8, 1).store(color.extract(1).as(u8));
            ptr.byteOffset(u8, 2).store(color.extract(2).as(u8));
            ptr.byteOffset(u8, 3).store(color.extract(3).as(u8));
        },

        .r16_uint, .r16_sint => ptr.cast(u16).store(color.extract(0).as(u16)),
        .r16g16_uint, .r16g16_sint => {
            const p16 = ptr.cast(u16);
            p16.store(color.extract(0).as(u16));
            p16.index(1).store(color.extract(1).as(u16));
        },
        .r16g16b16a16_uint, .r16g16b16a16_sint => {
            const p16 = ptr.cast(u16);
            p16.store(color.extract(0).as(u16));
            p16.index(1).store(color.extract(1).as(u16));
            p16.index(2).store(color.extract(2).as(u16));
            p16.index(3).store(color.extract(3).as(u16));
        },

        .r32_uint, .r32_sint => ptr.cast(u32).store(color.extract(0)),
        .r32g32_uint, .r32g32_sint => {
            const p32 = ptr.cast(u32);
            p32.store(color.extract(0));
            p32.index(1).store(color.extract(1));
        },
        .r32g32b32a32_uint, .r32g32b32a32_sint => ptr.cast(U32x4).storeUnaligned(color),

        else => return error.Unsupported,
    }
}

fn loadPtr(comptime T: type, field_ptr: anytype) jet.Ptr(T) {
    return .{
        .b = field_ptr.b,
        .base = field_ptr.load().materialize(),
        .disp = 0,
    };
}

fn emitLoadRaw(ptr: jet.Ptr(u8), width: RawWidth) RawTexel {
    return switch (width) {
        .b1 => .{ .b1 = ptr.load() },
        .b2 => .{ .b2 = ptr.cast(u16).load() },
        .b4 => .{ .b4 = ptr.cast(u32).load() },
        .b8 => .{ .b8 = ptr.cast(u64).load() },
        .b16 => .{ .b16 = ptr.cast(U32x4).loadUnaligned() },
    };
}

fn emitStoreRaw(ptr: jet.Ptr(u8), value: RawTexel) void {
    switch (value) {
        .b1 => |v| ptr.store(v),
        .b2 => |v| ptr.cast(u16).store(v),
        .b4 => |v| ptr.cast(u32).store(v),
        .b8 => |v| ptr.cast(u64).store(v),
        .b16 => |v| ptr.cast(U32x4).storeUnaligned(v),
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

fn emitLoadU16x4AsFloat4(b: *jet.Builder, ptr: jet.Ptr(u8)) jet.Val(F32x4) {
    return emitLoadU16x4AsU32x4(b, ptr).bitCast(I32x4).as(F32x4);
}

fn emitStoreFloat4AsU8x4(b: *jet.Builder, ptr: jet.Ptr(u8), scaled_color: jet.Val(F32x4)) void {
    const rounded = scaled_color.roundToInt(I32x4).materialize();
    const tmp = b.allocReg(I32x4);
    b.emit(b.compiler.vecBinary(.packs_i32_i16, tmp, rounded, rounded));
    b.emit(b.compiler.vecBinary(.packs_i16_u8, tmp, tmp, tmp));
    b.emit(b.compiler.vecStore(.store32_u32, ptr.mem(), tmp, 1, 0));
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

    const total_slices = std.math.mul(usize, @intCast(dim_z_i), state.src_samples) catch return false;
    const slice_off = std.math.mul(usize, total_slices - 1, data.src_slice_pitch_bytes) catch return false;
    const row_off = std.math.mul(usize, @intCast(dim_y_i - 1), data.src_row_pitch_bytes) catch return false;
    const px_off = std.math.mul(usize, @intCast(dim_x_i - 1), src_texel_size) catch return false;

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

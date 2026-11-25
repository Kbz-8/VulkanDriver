const std = @import("std");
const vk = @import("vulkan");
const base = @import("base");
const zm = base.zm;

pub const F32x4 = zm.F32x4;

pub fn isBc1(format: vk.Format) bool {
    return switch (format) {
        .bc1_rgb_unorm_block,
        .bc1_rgb_srgb_block,
        .bc1_rgba_unorm_block,
        .bc1_rgba_srgb_block,
        => true,
        else => false,
    };
}

pub fn readFloat4(block: []const u8, format: vk.Format, x_in_block: usize, y_in_block: usize) F32x4 {
    return switch (format) {
        .bc1_rgb_unorm_block,
        .bc1_rgb_srgb_block,
        .bc1_rgba_unorm_block,
        .bc1_rgba_srgb_block,
        => readBc1(block, format, x_in_block, y_in_block),
        .bc2_unorm_block,
        .bc2_srgb_block,
        => readBc2(block, x_in_block, y_in_block),
        .bc3_unorm_block,
        .bc3_srgb_block,
        => readBc3(block, x_in_block, y_in_block),
        .bc6h_ufloat_block,
        .bc6h_sfloat_block,
        => Bc6h.read(block, x_in_block, y_in_block, format == .bc6h_sfloat_block),
        .bc7_unorm_block,
        .bc7_srgb_block,
        => Bc7.read(block, x_in_block, y_in_block),
        .bc4_unorm_block,
        .bc4_snorm_block,
        => .{ readBc4(block, format, x_in_block, y_in_block), 0.0, 0.0, 1.0 },
        .bc5_unorm_block,
        .bc5_snorm_block,
        => readBc5(block, format, x_in_block, y_in_block),
        else => blk: {
            base.unsupported("Compressed read from format {any}", .{format});
            break :blk .{ 0.0, 0.0, 0.0, 1.0 };
        },
    };
}

pub fn writeFloat4(block: []u8, format: vk.Format, x_in_block: usize, y_in_block: usize, color: F32x4) void {
    switch (format) {
        .bc1_rgb_unorm_block,
        .bc1_rgb_srgb_block,
        .bc1_rgba_unorm_block,
        .bc1_rgba_srgb_block,
        => writeBc1Texel(block, format, x_in_block, y_in_block, color),
        else => base.unsupported("Compressed write to format {any}", .{format}),
    }
}

fn readBc1(block: []const u8, format: vk.Format, x_in_block: usize, y_in_block: usize) F32x4 {
    var color = readBcColor(block, x_in_block, y_in_block, false);
    if (format == .bc1_rgb_unorm_block or format == .bc1_rgb_srgb_block)
        color[3] = 1.0;
    return color;
}

fn readBcColor(block: []const u8, x_in_block: usize, y_in_block: usize, force_four_colors: bool) F32x4 {
    std.debug.assert(block.len >= 8);
    std.debug.assert(x_in_block < 4);
    std.debug.assert(y_in_block < 4);

    const color_0 = std.mem.readInt(u16, block[0..2], .little);
    const color_1 = std.mem.readInt(u16, block[2..4], .little);
    const selectors = std.mem.readInt(u32, block[4..8], .little);
    const selector_shift: u5 = @intCast(2 * (y_in_block * 4 + x_in_block));
    const selector = (selectors >> selector_shift) & 0x3;

    var palette: [4]F32x4 = undefined;
    palette[0] = decodeRgb565(color_0);
    palette[1] = decodeRgb565(color_1);

    if (color_0 > color_1 or force_four_colors) {
        palette[2] = mix(palette[0], palette[1], 2.0 / 3.0, 1.0 / 3.0, 1.0);
        palette[3] = mix(palette[0], palette[1], 1.0 / 3.0, 2.0 / 3.0, 1.0);
    } else {
        palette[2] = mix(palette[0], palette[1], 0.5, 0.5, 1.0);
        palette[3] = .{ 0.0, 0.0, 0.0, 0.0 };
    }

    return palette[@intCast(selector)];
}

fn readBc2(block: []const u8, x: usize, y: usize) F32x4 {
    std.debug.assert(block.len >= 16);
    var color = readBcColor(block[8..16], x, y, true);
    const alpha = std.mem.readInt(u64, block[0..8], .little);
    color[3] = @as(f32, @floatFromInt((alpha >> @as(u6, @intCast(4 * (y * 4 + x)))) & 15)) / 15.0;
    return color;
}

fn readBc3(block: []const u8, x: usize, y: usize) F32x4 {
    std.debug.assert(block.len >= 16);
    var color = readBcColor(block[8..16], x, y, true);
    color[3] = readBc4(block[0..8], .bc4_unorm_block, x, y);
    return color;
}

fn readBc4(block: []const u8, format: vk.Format, x_in_block: usize, y_in_block: usize) f32 {
    std.debug.assert(block.len >= 8);
    std.debug.assert(x_in_block < 4);
    std.debug.assert(y_in_block < 4);

    const selector_shift: u6 = @intCast(3 * (y_in_block * 4 + x_in_block));
    const selectors = std.mem.readInt(u64, block[0..8], .little) >> 16;
    const selector: usize = @intCast((selectors >> selector_shift) & 0x7);

    return switch (format) {
        .bc4_unorm_block,
        .bc5_unorm_block,
        => readBc4Unorm(block, selector),
        .bc4_snorm_block,
        .bc5_snorm_block,
        => readBc4Snorm(block, selector),
        else => unreachable,
    };
}

fn readBc5(block: []const u8, format: vk.Format, x_in_block: usize, y_in_block: usize) F32x4 {
    std.debug.assert(block.len >= 16);
    return .{
        readBc4(block[0..8], format, x_in_block, y_in_block),
        readBc4(block[8..16], format, x_in_block, y_in_block),
        0.0,
        1.0,
    };
}

fn readBc4Unorm(block: []const u8, selector: usize) f32 {
    const endpoint_0 = @as(f32, @floatFromInt(block[0])) / 255.0;
    const endpoint_1 = @as(f32, @floatFromInt(block[1])) / 255.0;

    var palette: [8]f32 = undefined;
    palette[0] = endpoint_0;
    palette[1] = endpoint_1;

    if (block[0] > block[1]) {
        palette[2] = (6.0 * endpoint_0 + 1.0 * endpoint_1) / 7.0;
        palette[3] = (5.0 * endpoint_0 + 2.0 * endpoint_1) / 7.0;
        palette[4] = (4.0 * endpoint_0 + 3.0 * endpoint_1) / 7.0;
        palette[5] = (3.0 * endpoint_0 + 4.0 * endpoint_1) / 7.0;
        palette[6] = (2.0 * endpoint_0 + 5.0 * endpoint_1) / 7.0;
        palette[7] = (1.0 * endpoint_0 + 6.0 * endpoint_1) / 7.0;
    } else {
        palette[2] = (4.0 * endpoint_0 + 1.0 * endpoint_1) / 5.0;
        palette[3] = (3.0 * endpoint_0 + 2.0 * endpoint_1) / 5.0;
        palette[4] = (2.0 * endpoint_0 + 3.0 * endpoint_1) / 5.0;
        palette[5] = (1.0 * endpoint_0 + 4.0 * endpoint_1) / 5.0;
        palette[6] = 0.0;
        palette[7] = 1.0;
    }

    return palette[selector];
}

fn readBc4Snorm(block: []const u8, selector: usize) f32 {
    const raw_0: i8 = @bitCast(block[0]);
    const raw_1: i8 = @bitCast(block[1]);
    const endpoint_0 = decodeBcSnorm(raw_0);
    const endpoint_1 = decodeBcSnorm(raw_1);

    var palette: [8]f32 = undefined;
    palette[0] = endpoint_0;
    palette[1] = endpoint_1;

    if (endpoint_0 > endpoint_1) {
        palette[2] = (6.0 * endpoint_0 + 1.0 * endpoint_1) / 7.0;
        palette[3] = (5.0 * endpoint_0 + 2.0 * endpoint_1) / 7.0;
        palette[4] = (4.0 * endpoint_0 + 3.0 * endpoint_1) / 7.0;
        palette[5] = (3.0 * endpoint_0 + 4.0 * endpoint_1) / 7.0;
        palette[6] = (2.0 * endpoint_0 + 5.0 * endpoint_1) / 7.0;
        palette[7] = (1.0 * endpoint_0 + 6.0 * endpoint_1) / 7.0;
    } else {
        palette[2] = (4.0 * endpoint_0 + 1.0 * endpoint_1) / 5.0;
        palette[3] = (3.0 * endpoint_0 + 2.0 * endpoint_1) / 5.0;
        palette[4] = (2.0 * endpoint_0 + 3.0 * endpoint_1) / 5.0;
        palette[5] = (1.0 * endpoint_0 + 4.0 * endpoint_1) / 5.0;
        palette[6] = -1.0;
        palette[7] = 1.0;
    }

    return palette[selector];
}

fn decodeBcSnorm(value: i8) f32 {
    return @max(@as(f32, @floatFromInt(value)) / 127.0, -1.0);
}

fn writeBc1Texel(block: []u8, format: vk.Format, x_in_block: usize, y_in_block: usize, color: F32x4) void {
    var pixels: [16]F32x4 = undefined;
    for (&pixels, 0..) |*pixel, i| {
        pixel.* = readBc1(block, format, i & 3, i >> 2);
    }
    pixels[y_in_block * 4 + x_in_block] = color;
    encodeBc1(block, format, pixels);
}

pub fn encodeBc1(block: []u8, format: vk.Format, pixels: [16]F32x4) void {
    std.debug.assert(block.len >= 8);

    var min_color: F32x4 = .{ 1.0, 1.0, 1.0, 1.0 };
    var max_color: F32x4 = .{ 0.0, 0.0, 0.0, 1.0 };
    var has_alpha = false;

    for (pixels) |pixel| {
        if (pixel[3] < 0.5) {
            has_alpha = true;
            continue;
        }
        min_color[0] = @min(min_color[0], pixel[0]);
        min_color[1] = @min(min_color[1], pixel[1]);
        min_color[2] = @min(min_color[2], pixel[2]);
        max_color[0] = @max(max_color[0], pixel[0]);
        max_color[1] = @max(max_color[1], pixel[1]);
        max_color[2] = @max(max_color[2], pixel[2]);
    }

    var color_0 = encodeRgb565(max_color);
    var color_1 = encodeRgb565(min_color);
    const supports_alpha = format == .bc1_rgba_unorm_block or format == .bc1_rgba_srgb_block;
    if (has_alpha and supports_alpha) {
        if (color_0 > color_1)
            std.mem.swap(u16, &color_0, &color_1);
    } else if (color_0 <= color_1) {
        std.mem.swap(u16, &color_0, &color_1);
    }

    std.mem.bytesAsValue(u16, block[0..2]).* = color_0;
    std.mem.bytesAsValue(u16, block[2..4]).* = color_1;

    var selectors: u32 = 0;
    for (pixels, 0..) |pixel, i| {
        const selector = nearestSelector(pixel, color_0, color_1, supports_alpha);
        selectors |= @as(u32, selector) << @intCast(2 * i);
    }
    std.mem.bytesAsValue(u32, block[4..8]).* = selectors;
}

fn nearestSelector(color: F32x4, color_0: u16, color_1: u16, supports_alpha: bool) u2 {
    if (supports_alpha and color[3] < 0.5 and color_0 <= color_1)
        return 3;

    var palette: [4]F32x4 = undefined;
    palette[0] = decodeRgb565(color_0);
    palette[1] = decodeRgb565(color_1);
    if (color_0 > color_1 or !supports_alpha) {
        palette[2] = mix(palette[0], palette[1], 2.0 / 3.0, 1.0 / 3.0, 1.0);
        palette[3] = mix(palette[0], palette[1], 1.0 / 3.0, 2.0 / 3.0, 1.0);
    } else {
        palette[2] = mix(palette[0], palette[1], 0.5, 0.5, 1.0);
        palette[3] = .{ 0.0, 0.0, 0.0, 0.0 };
    }

    var best_selector: u2 = 0;
    var best_distance = std.math.floatMax(f32);
    for (palette, 0..) |entry, i| {
        if (i == 3 and supports_alpha and color_0 <= color_1 and color[3] >= 0.5)
            continue;
        const dr = color[0] - entry[0];
        const dg = color[1] - entry[1];
        const db = color[2] - entry[2];
        const distance = dr * dr + dg * dg + db * db;
        if (distance < best_distance) {
            best_distance = distance;
            best_selector = @intCast(i);
        }
    }
    return best_selector;
}

fn decodeRgb565(value: u16) F32x4 {
    return .{
        @as(f32, @floatFromInt((value >> 11) & 0x1f)) / 31.0,
        @as(f32, @floatFromInt((value >> 5) & 0x3f)) / 63.0,
        @as(f32, @floatFromInt(value & 0x1f)) / 31.0,
        1.0,
    };
}

fn encodeRgb565(color: F32x4) u16 {
    const clamped = std.math.clamp(color, zm.f32x4s(0.0), zm.f32x4s(1.0));
    const r: u16 = @intFromFloat(@round(clamped[0] * 31.0));
    const g: u16 = @intFromFloat(@round(clamped[1] * 63.0));
    const b: u16 = @intFromFloat(@round(clamped[2] * 31.0));
    return (r << 11) | (g << 5) | b;
}

fn mix(a: F32x4, b: F32x4, a_weight: f32, b_weight: f32, alpha: f32) F32x4 {
    return .{
        a[0] * a_weight + b[0] * b_weight,
        a[1] * a_weight + b[1] * b_weight,
        a[2] * a_weight + b[2] * b_weight,
        alpha,
    };
}

// BC6H and BC7 decoders ported from bcdec v0.985.
// Source: https://github.com/iOrange/bcdec (Sergii "iOrange" Kudlai).
// Uses the MIT license option of the original dual MIT/Unlicense distribution.
//
// Copyright (c) 2022 Sergii Kudlai
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of
// this software and associated documentation files (the "Software"), to deal in
// the Software without restriction, including without limitation the rights to
// use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
// of the Software, and to permit persons to whom the Software is furnished to do
// so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

const Bc6h = struct {
    const actual_bits = [4][14]u5{
        .{ 10, 7, 11, 11, 11, 9, 8, 8, 8, 6, 10, 11, 12, 16 },
        .{ 5, 6, 5, 4, 4, 5, 6, 5, 5, 6, 10, 9, 8, 4 },
        .{ 5, 6, 4, 5, 4, 5, 5, 6, 5, 6, 10, 9, 8, 4 },
        .{ 5, 6, 4, 4, 5, 5, 5, 5, 6, 6, 10, 9, 8, 4 },
    };

    // Row-major subset membership; bit 0 always belongs to subset 0.
    const partitions = [32]u16{
        0xcccc, 0x8888, 0xeeee, 0xecc8, 0xc880, 0xfeec, 0xfec8, 0xec80,
        0xc800, 0xffec, 0xfe80, 0xe800, 0xffe8, 0xff00, 0xfff0, 0xf000,
        0xf710, 0x008e, 0x7100, 0x08ce, 0x008c, 0x7310, 0x3100, 0x8cce,
        0x088c, 0x3110, 0x6666, 0x366c, 0x17e8, 0x0ff0, 0x718e, 0x399c,
    };
    // Subset 0's anchor is texel 0. Both anchors omit their selector MSB.
    const anchors = [32]u4{
        15, 15, 15, 15, 15, 15, 15, 15,
        15, 15, 15, 15, 15, 15, 15, 15,
        15, 2,  8,  2,  2,  8,  8,  15,
        2,  8,  2,  2,  8,  8,  2,  2,
    };
    const weights3 = [8]i32{ 0, 9, 18, 27, 37, 46, 55, 64 };
    const weights4 = [16]i32{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

    const BitReader = struct {
        low: u64,
        high: u64,

        fn take(self: *BitReader, count: u6) i32 {
            const result = self.low & ((@as(u64, 1) << count) - 1);
            self.low = (self.low >> count) | (self.high << @intCast(64 - @as(u7, count)));
            self.high >>= count;
            return @intCast(result);
        }

        fn reversed(self: *BitReader, count: u6) i32 {
            var value: u32 = @intCast(self.take(count));
            var result: u32 = 0;
            for (0..count) |_| {
                result = (result << 1) | (value & 1);
                value >>= 1;
            }
            return @intCast(result);
        }
    };

    /// Reads one texel from a 16-byte BC6H block (x and y must be less than 4).
    /// RGB is linear, unnormalized HDR; alpha is always 1, including reserved modes.
    pub fn read(block: []const u8, x: usize, y: usize, signed: bool) @Vector(4, f32) {
        std.debug.assert(block.len >= 16);
        std.debug.assert(x < 4 and y < 4);
        var bits = BitReader{
            .low = std.mem.readInt(u64, block[0..8], .little),
            .high = std.mem.readInt(u64, block[8..16], .little),
        };
        var r: [4]i32 = @splat(0);
        var g: [4]i32 = @splat(0);
        var b: [4]i32 = @splat(0);
        var mode: usize = @intCast(bits.take(2));
        if (mode > 1) mode |= @as(usize, @intCast(bits.take(3))) << 2;
        var partition: usize = 0;

        // The encoded mode is remapped to the precision-table index after parsing.
        switch (mode) {
            0b00 => {
                g[2] |= bits.take(1) << 4;
                b[2] |= bits.take(1) << 4;
                b[3] |= bits.take(1) << 4;
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(5);
                g[3] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(5);
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(5);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(5);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(5);
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 0;
            },
            0b01 => {
                g[2] |= bits.take(1) << 5;
                g[3] |= bits.take(1) << 4;
                g[3] |= bits.take(1) << 5;
                r[0] |= bits.take(7);
                b[3] |= bits.take(1);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(7);
                b[2] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 2;
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(7);
                b[3] |= bits.take(1) << 3;
                b[3] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(6);
                g[2] |= bits.take(4);
                g[1] |= bits.take(6);
                g[3] |= bits.take(4);
                b[1] |= bits.take(6);
                b[2] |= bits.take(4);
                r[2] |= bits.take(6);
                r[3] |= bits.take(6);
                partition = @intCast(bits.take(5));
                mode = 1;
            },
            0b00010 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(5);
                r[0] |= bits.take(1) << 10;
                g[2] |= bits.take(4);
                g[1] |= bits.take(4);
                g[0] |= bits.take(1) << 10;
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(4);
                b[0] |= bits.take(1) << 10;
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(5);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(5);
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 2;
            },
            0b00110 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(4);
                r[0] |= bits.take(1) << 10;
                g[3] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(5);
                g[0] |= bits.take(1) << 10;
                g[3] |= bits.take(4);
                b[1] |= bits.take(4);
                b[0] |= bits.take(1) << 10;
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(4);
                b[3] |= bits.take(1);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(4);
                g[2] |= bits.take(1) << 4;
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 3;
            },
            0b01010 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(4);
                r[0] |= bits.take(1) << 10;
                b[2] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(4);
                g[0] |= bits.take(1) << 10;
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(5);
                b[0] |= bits.take(1) << 10;
                b[2] |= bits.take(4);
                r[2] |= bits.take(4);
                b[3] |= bits.take(1) << 1;
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(4);
                b[3] |= bits.take(1) << 4;
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 4;
            },
            0b01110 => {
                r[0] |= bits.take(9);
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(9);
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(9);
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(5);
                g[3] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(5);
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(5);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(5);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(5);
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 5;
            },
            0b10010 => {
                r[0] |= bits.take(8);
                g[3] |= bits.take(1) << 4;
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(8);
                b[3] |= bits.take(1) << 2;
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(8);
                b[3] |= bits.take(1) << 3;
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(6);
                g[2] |= bits.take(4);
                g[1] |= bits.take(5);
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(5);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(6);
                r[3] |= bits.take(6);
                partition = @intCast(bits.take(5));
                mode = 6;
            },
            0b10110 => {
                r[0] |= bits.take(8);
                b[3] |= bits.take(1);
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(8);
                g[2] |= bits.take(1) << 5;
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(8);
                g[3] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(5);
                g[3] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(6);
                g[3] |= bits.take(4);
                b[1] |= bits.take(5);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(4);
                r[2] |= bits.take(5);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(5);
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 7;
            },
            0b11010 => {
                r[0] |= bits.take(8);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(8);
                b[2] |= bits.take(1) << 5;
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(8);
                b[3] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(5);
                g[3] |= bits.take(1) << 4;
                g[2] |= bits.take(4);
                g[1] |= bits.take(5);
                b[3] |= bits.take(1);
                g[3] |= bits.take(4);
                b[1] |= bits.take(6);
                b[2] |= bits.take(4);
                r[2] |= bits.take(5);
                b[3] |= bits.take(1) << 2;
                r[3] |= bits.take(5);
                b[3] |= bits.take(1) << 3;
                partition = @intCast(bits.take(5));
                mode = 8;
            },
            0b11110 => {
                r[0] |= bits.take(6);
                g[3] |= bits.take(1) << 4;
                b[3] |= bits.take(1);
                b[3] |= bits.take(1) << 1;
                b[2] |= bits.take(1) << 4;
                g[0] |= bits.take(6);
                g[2] |= bits.take(1) << 5;
                b[2] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 2;
                g[2] |= bits.take(1) << 4;
                b[0] |= bits.take(6);
                g[3] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 3;
                b[3] |= bits.take(1) << 5;
                b[3] |= bits.take(1) << 4;
                r[1] |= bits.take(6);
                g[2] |= bits.take(4);
                g[1] |= bits.take(6);
                g[3] |= bits.take(4);
                b[1] |= bits.take(6);
                b[2] |= bits.take(4);
                r[2] |= bits.take(6);
                r[3] |= bits.take(6);
                partition = @intCast(bits.take(5));
                mode = 9;
            },
            0b00011 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(10);
                g[1] |= bits.take(10);
                b[1] |= bits.take(10);
                mode = 10;
            },
            0b00111 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(9);
                r[0] |= bits.take(1) << 10;
                g[1] |= bits.take(9);
                g[0] |= bits.take(1) << 10;
                b[1] |= bits.take(9);
                b[0] |= bits.take(1) << 10;
                mode = 11;
            },
            0b01011 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(8);
                r[0] |= bits.reversed(2) << 10;
                g[1] |= bits.take(8);
                g[0] |= bits.reversed(2) << 10;
                b[1] |= bits.take(8);
                b[0] |= bits.reversed(2) << 10;
                mode = 12;
            },
            0b01111 => {
                r[0] |= bits.take(10);
                g[0] |= bits.take(10);
                b[0] |= bits.take(10);
                r[1] |= bits.take(4);
                r[0] |= bits.reversed(6) << 10;
                g[1] |= bits.take(4);
                g[0] |= bits.reversed(6) << 10;
                b[1] |= bits.take(4);
                b[0] |= bits.reversed(6) << 10;
                mode = 13;
            },
            // Encodings 10011, 10111, 11011 and 11111 are reserved.
            else => return .{ 0, 0, 0, 1 },
        }

        const texel = y * 4 + x;
        const two_subsets = mode < 10;
        const anchor: usize = if (two_subsets) anchors[partition] else 0;
        const subset: usize = if (two_subsets) (partitions[partition] >> @as(u4, @intCast(texel))) & 1 else 0;
        const selector_bits: u6 = if (two_subsets) 3 else 4;
        // Skip the omitted MSBs of anchors preceding this texel, not those at it.
        const offset: u6 = @intCast(texel * selector_bits - @intFromBool(texel > 0) - @intFromBool(two_subsets and texel > anchor));
        const count = selector_bits - @as(u6, @intFromBool(texel == 0 or (two_subsets and texel == anchor)));
        const index: usize = @intCast((bits.low >> offset) & ((@as(u64, 1) << count) - 1));
        const weight = if (two_subsets) weights3[index] else weights4[index];
        const endpoint = subset * 2;
        const precision = actual_bits[0][mode];
        const transformed = mode != 9 and mode != 10;
        var result: @Vector(4, f32) = .{ 0, 0, 0, 1 };
        const channels = [3][4]i32{ r, g, b };
        inline for (0..3) |channel| {
            const endpoint_base = if (signed) extend_sign(channels[channel][0], precision) else channels[channel][0];
            var endpoints: [2]i32 = undefined;
            for (0..2) |i| {
                const ep = endpoint + i;
                var value = channels[channel][ep];
                if (ep == 0) {
                    value = endpoint_base;
                } else {
                    // Delta endpoints are signed even in unsigned BC6H. Modes 10
                    // and 11 instead store independent endpoints (1-based modes).
                    if (transformed or signed) value = extend_sign(value, actual_bits[channel + 1][mode]);
                    if (transformed) {
                        value = (value + endpoint_base) & ((@as(i32, 1) << precision) - 1);
                        if (signed) value = extend_sign(value, precision);
                    }
                }
                endpoints[i] = unquantize(value, precision, signed);
            }
            const interpolated = (endpoints[0] * (64 - weight) + endpoints[1] * weight + 32) >> 6;
            const half: f16 = @bitCast(finish_unquantize(interpolated, signed));
            result[channel] = @floatCast(half);
        }
        return result;
    }

    fn extend_sign(value: i32, bits: u5) i32 {
        const sign = @as(i32, 1) << (bits - 1);
        return (value ^ sign) - sign;
    }

    fn unquantize(value: i32, bits: u5, signed: bool) i32 {
        if (!signed) {
            if (bits >= 15) return value;
            if (value == 0) return 0;
            if (value == (@as(i32, 1) << bits) - 1) return 0xffff;
            return ((value << 16) + 0x8000) >> bits;
        }
        if (bits >= 16) return value;
        const magnitude = if (value < 0) -value else value;
        const unquantized = if (magnitude == 0)
            @as(i32, 0)
        else if (magnitude >= (@as(i32, 1) << (bits - 1)) - 1)
            @as(i32, 0x7fff)
        else
            ((magnitude << 15) + 0x4000) >> (bits - 1);
        return if (value < 0) -unquantized else unquantized;
    }

    fn finish_unquantize(value: i32, signed: bool) u16 {
        if (!signed) return @intCast((value * 31) >> 6);
        const magnitude = if (value < 0) -value else value;
        const scaled: u16 = @intCast((magnitude * 31) >> 5);
        // Sign is applied after scaling, so tiny negative values round to +0.
        return scaled | (if (value < 0 and scaled != 0) @as(u16, 0x8000) else 0);
    }
};

const Bc7 = struct {
    const color_bits = [8]u4{ 4, 6, 5, 7, 5, 7, 7, 5 };
    const alpha_bits = [8]u4{ 0, 0, 0, 0, 6, 8, 7, 5 };
    const weights_2 = [4]u16{ 0, 21, 43, 64 };
    const weights_3 = [8]u16{ 0, 9, 18, 27, 37, 46, 55, 64 };
    const weights_4 = [16]u16{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

    const BitStream = struct {
        data: u128,
        offset: usize,

        fn at(self: BitStream, offset: usize, count: u4) u16 {
            const mask = (@as(u128, 1) << count) - 1;
            return @intCast((self.data >> @as(u7, @intCast(offset))) & mask);
        }

        fn read_bits(self: *BitStream, count: u4) u16 {
            const value = self.at(self.offset, count);
            self.offset += count;
            return value;
        }
    };

    // Two bits per texel select the subset; one bit per texel marks an anchor
    // whose index omits its (implicitly zero) most significant bit.
    const Partition = struct {
        subsets: u32,
        anchors: u16,
    };

    /// Reads one texel of a 16-byte BC7 block as raw RGBA UNORM (not sRGB).
    /// Reserved modes, short blocks, and coordinates outside 4x4 return RGBA zero.
    pub fn read(block: []const u8, x: usize, y: usize) @Vector(4, f32) {
        if (block.len < 16 or x >= 4 or y >= 4) return @splat(0.0);
        const mode: usize = @ctz(block[0]);
        if (mode == 8) return @splat(0.0);

        var stream: BitStream = .{
            .data = std.mem.readInt(u128, block[0..16], .little),
            .offset = mode + 1,
        };
        const subset_count: usize = switch (mode) {
            0, 2 => 3,
            1, 3, 7 => 2,
            else => 1,
        };
        var partition: Partition = .{ .subsets = 0, .anchors = 1 };
        if (subset_count > 1) {
            const partition_index = stream.read_bits(if (mode == 0) 4 else 6);
            partition = if (subset_count == 2) partitions_2[partition_index] else partitions_3[partition_index];
        }
        const rotation = if (mode == 4 or mode == 5) stream.read_bits(2) else 0;
        const index_selection = if (mode == 4) stream.read_bits(1) else 0;
        const texel = y * 4 + x;
        const subset: usize = (partition.subsets >> @as(u5, @intCast(texel * 2))) & 3;

        // Endpoints are component-major. Skip the other subsets rather than
        // unpacking all six endpoints when only one texel was requested.
        var endpoints: [2][4]u16 = undefined;
        for (0..4) |channel| {
            const precision = if (channel == 3) alpha_bits[mode] else color_bits[mode];
            if (precision == 0) {
                endpoints[0][channel] = 255;
                endpoints[1][channel] = 255;
                continue;
            }
            stream.offset += subset * 2 * precision;
            endpoints[0][channel] = stream.read_bits(precision);
            endpoints[1][channel] = stream.read_bits(precision);
            stream.offset += (subset_count - subset - 1) * 2 * precision;
        }

        const has_pbits = mode == 0 or mode == 1 or mode == 3 or mode == 6 or mode == 7;
        var pbits: [2]u16 = .{ 0, 0 };
        if (mode == 1) {
            const shared = stream.at(stream.offset + subset, 1);
            pbits = .{ shared, shared };
            stream.offset += subset_count;
        } else if (has_pbits) {
            pbits[0] = stream.at(stream.offset + subset * 2, 1);
            pbits[1] = stream.at(stream.offset + subset * 2 + 1, 1);
            stream.offset += subset_count * 2;
        }
        for (&endpoints, 0..) |*endpoint, i| {
            for (endpoint, 0..) |*component, channel| {
                var precision = if (channel == 3) alpha_bits[mode] else color_bits[mode];
                if (precision == 0) continue;
                if (has_pbits) {
                    component.* = (component.* << 1) | pbits[i];
                    precision += 1;
                }
                const aligned = component.* << (8 - precision);
                component.* = aligned | (aligned >> precision);
            }
        }

        const primary_bits: u4 = if (mode == 0 or mode == 1) 3 else if (mode == 6) 4 else 2;
        const secondary_bits: u4 = if (mode == 4) 3 else if (mode == 5) 2 else 0;
        const texel_bit = @as(u16, 1) << @as(u4, @intCast(texel));
        const preceding_anchors: usize = @popCount(partition.anchors & (texel_bit - 1));
        const is_anchor: u4 = @intFromBool(partition.anchors & texel_bit != 0);
        const primary_index = stream.at(stream.offset + texel * primary_bits - preceding_anchors, primary_bits - is_anchor);
        const primary_weights = weights(primary_bits);
        var color_weight = primary_weights[primary_index];
        var alpha_weight = color_weight;
        if (secondary_bits != 0) {
            // Each subset removes one bit from the primary plane; modes 4/5
            // have one subset and a separate index plane with its own anchor.
            const secondary_start = stream.offset + 16 * @as(usize, primary_bits) - subset_count;
            const secondary_offset = secondary_start + texel * secondary_bits - @intFromBool(texel != 0);
            const secondary_index = stream.at(secondary_offset, secondary_bits - @as(u4, @intFromBool(texel == 0)));
            const secondary_weight = weights(secondary_bits)[secondary_index];
            if (index_selection == 0) {
                alpha_weight = secondary_weight;
            } else {
                color_weight = secondary_weight;
            }
        }

        var result: [4]f32 = undefined;
        for (0..4) |channel| {
            const weight = if (channel == 3) alpha_weight else color_weight;
            const value = (endpoints[0][channel] * (64 - weight) + endpoints[1][channel] * weight + 32) >> 6;
            result[channel] = @as(f32, @floatFromInt(value)) / 255.0;
        }
        if (rotation != 0) {
            const channel = rotation - 1;
            const alpha = result[3];
            result[3] = result[channel];
            result[channel] = alpha;
        }
        return result;
    }

    fn weights(bits: u4) []const u16 {
        return switch (bits) {
            2 => &weights_2,
            3 => &weights_3,
            4 => &weights_4,
            else => unreachable,
        };
    }

    const partitions_2 = [64]Partition{
        .{ .subsets = 0x50505050, .anchors = 0x8001 }, // 0
        .{ .subsets = 0x40404040, .anchors = 0x8001 }, // 1
        .{ .subsets = 0x54545454, .anchors = 0x8001 }, // 2
        .{ .subsets = 0x54505040, .anchors = 0x8001 }, // 3
        .{ .subsets = 0x50404000, .anchors = 0x8001 }, // 4
        .{ .subsets = 0x55545450, .anchors = 0x8001 }, // 5
        .{ .subsets = 0x55545040, .anchors = 0x8001 }, // 6
        .{ .subsets = 0x54504000, .anchors = 0x8001 }, // 7
        .{ .subsets = 0x50400000, .anchors = 0x8001 }, // 8
        .{ .subsets = 0x55555450, .anchors = 0x8001 }, // 9
        .{ .subsets = 0x55544000, .anchors = 0x8001 }, // 10
        .{ .subsets = 0x54400000, .anchors = 0x8001 }, // 11
        .{ .subsets = 0x55555440, .anchors = 0x8001 }, // 12
        .{ .subsets = 0x55550000, .anchors = 0x8001 }, // 13
        .{ .subsets = 0x55555500, .anchors = 0x8001 }, // 14
        .{ .subsets = 0x55000000, .anchors = 0x8001 }, // 15
        .{ .subsets = 0x55150100, .anchors = 0x8001 }, // 16
        .{ .subsets = 0x00004054, .anchors = 0x0005 }, // 17
        .{ .subsets = 0x15010000, .anchors = 0x0101 }, // 18
        .{ .subsets = 0x00405054, .anchors = 0x0005 }, // 19
        .{ .subsets = 0x00004050, .anchors = 0x0005 }, // 20
        .{ .subsets = 0x15050100, .anchors = 0x0101 }, // 21
        .{ .subsets = 0x05010000, .anchors = 0x0101 }, // 22
        .{ .subsets = 0x40505054, .anchors = 0x8001 }, // 23
        .{ .subsets = 0x00404050, .anchors = 0x0005 }, // 24
        .{ .subsets = 0x05010100, .anchors = 0x0101 }, // 25
        .{ .subsets = 0x14141414, .anchors = 0x0005 }, // 26
        .{ .subsets = 0x05141450, .anchors = 0x0005 }, // 27
        .{ .subsets = 0x01155440, .anchors = 0x0101 }, // 28
        .{ .subsets = 0x00555500, .anchors = 0x0101 }, // 29
        .{ .subsets = 0x15014054, .anchors = 0x0005 }, // 30
        .{ .subsets = 0x05414150, .anchors = 0x0005 }, // 31
        .{ .subsets = 0x44444444, .anchors = 0x8001 }, // 32
        .{ .subsets = 0x55005500, .anchors = 0x8001 }, // 33
        .{ .subsets = 0x11441144, .anchors = 0x0041 }, // 34
        .{ .subsets = 0x05055050, .anchors = 0x0101 }, // 35
        .{ .subsets = 0x05500550, .anchors = 0x0005 }, // 36
        .{ .subsets = 0x11114444, .anchors = 0x0101 }, // 37
        .{ .subsets = 0x41144114, .anchors = 0x8001 }, // 38
        .{ .subsets = 0x44111144, .anchors = 0x8001 }, // 39
        .{ .subsets = 0x15055054, .anchors = 0x0005 }, // 40
        .{ .subsets = 0x01055040, .anchors = 0x0101 }, // 41
        .{ .subsets = 0x05041050, .anchors = 0x0005 }, // 42
        .{ .subsets = 0x05455150, .anchors = 0x0005 }, // 43
        .{ .subsets = 0x14414114, .anchors = 0x0005 }, // 44
        .{ .subsets = 0x50050550, .anchors = 0x8001 }, // 45
        .{ .subsets = 0x41411414, .anchors = 0x8001 }, // 46
        .{ .subsets = 0x00141400, .anchors = 0x0041 }, // 47
        .{ .subsets = 0x00041504, .anchors = 0x0041 }, // 48
        .{ .subsets = 0x00105410, .anchors = 0x0005 }, // 49
        .{ .subsets = 0x10541000, .anchors = 0x0041 }, // 50
        .{ .subsets = 0x04150400, .anchors = 0x0101 }, // 51
        .{ .subsets = 0x50410514, .anchors = 0x8001 }, // 52
        .{ .subsets = 0x41051450, .anchors = 0x8001 }, // 53
        .{ .subsets = 0x05415014, .anchors = 0x0005 }, // 54
        .{ .subsets = 0x14054150, .anchors = 0x0005 }, // 55
        .{ .subsets = 0x41050514, .anchors = 0x8001 }, // 56
        .{ .subsets = 0x41505014, .anchors = 0x8001 }, // 57
        .{ .subsets = 0x40011554, .anchors = 0x8001 }, // 58
        .{ .subsets = 0x54150140, .anchors = 0x8001 }, // 59
        .{ .subsets = 0x50505500, .anchors = 0x8001 }, // 60
        .{ .subsets = 0x00555050, .anchors = 0x0005 }, // 61
        .{ .subsets = 0x15151010, .anchors = 0x0005 }, // 62
        .{ .subsets = 0x54540404, .anchors = 0x8001 }, // 63
    };

    const partitions_3 = [64]Partition{
        .{ .subsets = 0xaa685050, .anchors = 0x8009 }, // 0
        .{ .subsets = 0x6a5a5040, .anchors = 0x0109 }, // 1
        .{ .subsets = 0x5a5a4200, .anchors = 0x8101 }, // 2
        .{ .subsets = 0x5450a0a8, .anchors = 0x8009 }, // 3
        .{ .subsets = 0xa5a50000, .anchors = 0x8101 }, // 4
        .{ .subsets = 0xa0a05050, .anchors = 0x8009 }, // 5
        .{ .subsets = 0x5555a0a0, .anchors = 0x8009 }, // 6
        .{ .subsets = 0x5a5a5050, .anchors = 0x8101 }, // 7
        .{ .subsets = 0xaa550000, .anchors = 0x8101 }, // 8
        .{ .subsets = 0xaa555500, .anchors = 0x8101 }, // 9
        .{ .subsets = 0xaaaa5500, .anchors = 0x8041 }, // 10
        .{ .subsets = 0x90909090, .anchors = 0x8041 }, // 11
        .{ .subsets = 0x94949494, .anchors = 0x8041 }, // 12
        .{ .subsets = 0xa4a4a4a4, .anchors = 0x8021 }, // 13
        .{ .subsets = 0xa9a59450, .anchors = 0x8009 }, // 14
        .{ .subsets = 0x2a0a4250, .anchors = 0x0109 }, // 15
        .{ .subsets = 0xa5945040, .anchors = 0x8009 }, // 16
        .{ .subsets = 0x0a425054, .anchors = 0x0109 }, // 17
        .{ .subsets = 0xa5a5a500, .anchors = 0x8101 }, // 18
        .{ .subsets = 0x55a0a0a0, .anchors = 0x8009 }, // 19
        .{ .subsets = 0xa8a85454, .anchors = 0x8009 }, // 20
        .{ .subsets = 0x6a6a4040, .anchors = 0x0109 }, // 21
        .{ .subsets = 0xa4a45000, .anchors = 0x8041 }, // 22
        .{ .subsets = 0x1a1a0500, .anchors = 0x0501 }, // 23
        .{ .subsets = 0x0050a4a4, .anchors = 0x0029 }, // 24
        .{ .subsets = 0xaaa59090, .anchors = 0x8101 }, // 25
        .{ .subsets = 0x14696914, .anchors = 0x0141 }, // 26
        .{ .subsets = 0x69691400, .anchors = 0x0441 }, // 27
        .{ .subsets = 0xa08585a0, .anchors = 0x8101 }, // 28
        .{ .subsets = 0xaa821414, .anchors = 0x8021 }, // 29
        .{ .subsets = 0x50a4a450, .anchors = 0x8401 }, // 30
        .{ .subsets = 0x6a5a0200, .anchors = 0x8101 }, // 31
        .{ .subsets = 0xa9a58000, .anchors = 0x8101 }, // 32
        .{ .subsets = 0x5090a0a8, .anchors = 0x8009 }, // 33
        .{ .subsets = 0xa8a09050, .anchors = 0x8009 }, // 34
        .{ .subsets = 0x24242424, .anchors = 0x0421 }, // 35
        .{ .subsets = 0x00aa5500, .anchors = 0x0441 }, // 36
        .{ .subsets = 0x24924924, .anchors = 0x0501 }, // 37
        .{ .subsets = 0x24499224, .anchors = 0x0301 }, // 38
        .{ .subsets = 0x50a50a50, .anchors = 0x8401 }, // 39
        .{ .subsets = 0x500aa550, .anchors = 0x8041 }, // 40
        .{ .subsets = 0xaaaa4444, .anchors = 0x8009 }, // 41
        .{ .subsets = 0x66660000, .anchors = 0x8101 }, // 42
        .{ .subsets = 0xa5a0a5a0, .anchors = 0x8021 }, // 43
        .{ .subsets = 0x50a050a0, .anchors = 0x8009 }, // 44
        .{ .subsets = 0x69286928, .anchors = 0x8041 }, // 45
        .{ .subsets = 0x44aaaa44, .anchors = 0x8041 }, // 46
        .{ .subsets = 0x66666600, .anchors = 0x8101 }, // 47
        .{ .subsets = 0xaa444444, .anchors = 0x8009 }, // 48
        .{ .subsets = 0x54a854a8, .anchors = 0x8009 }, // 49
        .{ .subsets = 0x95809580, .anchors = 0x8021 }, // 50
        .{ .subsets = 0x96969600, .anchors = 0x8021 }, // 51
        .{ .subsets = 0xa85454a8, .anchors = 0x8021 }, // 52
        .{ .subsets = 0x80959580, .anchors = 0x8101 }, // 53
        .{ .subsets = 0xaa141414, .anchors = 0x8021 }, // 54
        .{ .subsets = 0x96960000, .anchors = 0x8401 }, // 55
        .{ .subsets = 0xaaaa1414, .anchors = 0x8021 }, // 56
        .{ .subsets = 0xa05050a0, .anchors = 0x8401 }, // 57
        .{ .subsets = 0xa0a5a5a0, .anchors = 0x8101 }, // 58
        .{ .subsets = 0x96000000, .anchors = 0xa001 }, // 59
        .{ .subsets = 0x40804080, .anchors = 0x8009 }, // 60
        .{ .subsets = 0xa9a8a9a8, .anchors = 0x9001 }, // 61
        .{ .subsets = 0xaaaaaa44, .anchors = 0x8009 }, // 62
        .{ .subsets = 0x2a4a5254, .anchors = 0x0109 }, // 63
    };
};

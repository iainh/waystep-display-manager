//! A blurred background: an RGB picture shrunk by a whole factor
//! with a box filter, then blurred with three box blurs each way, which
//! together come close to a Gaussian (Kovesi, "Fast almost-Gaussian
//! filtering"). Each box blur slides a running sum along the row or
//! column, so its cost does not depend on the radius. Edges repeat their
//! last pixel, so a picture does not darken towards its borders. The
//! compositor enlarges the small result to the screen, which smooths it
//! further.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// XRGB8888 pixels, as a wl_shm buffer takes them.
pub const Blurred = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn deinit(b: Blurred, gpa: Allocator) void {
        gpa.free(b.pixels);
    }
};

/// `src` (`w` x `h` pixels of `ch` bytes, RGB or RGBA, rows `stride`
/// bytes apart) shrunk `factor` times and blurred with a Gaussian of
/// standard deviation `sigma`, measured in `src`'s pixels. Alpha is
/// ignored.
pub fn blur(gpa: Allocator, src: []const u8, stride: usize, ch: usize, w: u32, h: u32, factor: u32, sigma: f32) !Blurred {
    const sw = (w + factor - 1) / factor;
    const sh = (h + factor - 1) / factor;
    const n = @as(usize, sw) * sh * 3;
    const a = try gpa.alloc(u8, n);
    defer gpa.free(a);
    const tmp = try gpa.alloc(u8, n);
    defer gpa.free(tmp);
    shrink(src, stride, ch, w, h, factor, a);
    blurRgb(a, tmp, sw, sh, sigma / @as(f32, @floatFromInt(factor)));
    const out = try gpa.alloc(u32, @as(usize, sw) * sh);
    for (out, 0..) |*p, i| {
        const px = a[i * 3 ..][0..3];
        p.* = 0xff000000 | @as(u32, px[0]) << 16 | @as(u32, px[1]) << 8 | px[2];
    }
    return .{ .width = sw, .height = sh, .pixels = out };
}

/// Each `factor` x `factor` block of `src` (fewer at the right and
/// bottom edges) averaged into one RGB pixel of `dst`.
fn shrink(src: []const u8, stride: usize, px: usize, w: u32, h: u32, factor: u32, dst: []u8) void {
    const sw = (w + factor - 1) / factor;
    const sh = (h + factor - 1) / factor;
    var sums = [3]u32{ 0, 0, 0 };
    for (0..sh) |by| for (0..sw) |bx| {
        sums = .{ 0, 0, 0 };
        const y0 = by * factor;
        const x0 = bx * factor;
        const y1 = @min(y0 + factor, h);
        const x1 = @min(x0 + factor, w);
        for (y0..y1) |y| {
            const row = src[y * stride ..];
            for (x0..x1) |x| for (0..3) |ch| {
                sums[ch] += row[x * px + ch];
            };
        }
        const count: u32 = @intCast((y1 - y0) * (x1 - x0));
        const d = dst[(by * sw + bx) * 3 ..][0..3];
        for (0..3) |ch| d[ch] = @intCast((sums[ch] + count / 2) / count);
    };
}

/// The box widths, all odd, whose three passes make a Gaussian of
/// standard deviation `sigma`.
fn boxWidths(sigma: f32) [3]u32 {
    const n: f32 = 3;
    const ideal = @sqrt(12 * sigma * sigma / n + 1);
    var wl: i32 = @intFromFloat(@floor(ideal));
    if (@mod(wl, 2) == 0) wl -= 1;
    wl = @max(wl, 1);
    const fl: f32 = @floatFromInt(wl);
    const m_ideal = (12 * sigma * sigma - n * fl * fl - 4 * n * fl - 3 * n) / (-4 * fl - 4);
    const m: i32 = @intFromFloat(@round(m_ideal));
    var out: [3]u32 = undefined;
    for (&out, 0..) |*b, i| b.* = @intCast(if (@as(i32, @intCast(i)) < m) wl else wl + 2);
    return out;
}

/// Blurs the RGB pixels in `a` in place; `tmp` is the same size.
fn blurRgb(a: []u8, tmp: []u8, w: u32, h: u32, sigma: f32) void {
    if (sigma < 0.5) return;
    for (boxWidths(sigma)) |bw| {
        const r = (bw - 1) / 2;
        if (r == 0) continue;
        const row = @as(usize, w) * 3;
        // Along the rows, then down the columns.
        boxPass(a, tmp, h, w, r, 3, row);
        boxPass(tmp, a, w, h, r, row, 3);
    }
}

/// One box blur of radius `r` along each of `lines` lines of `src` into
/// `dst`: a line has `len` pixels `step` bytes apart, and lines start
/// `line_stride` bytes apart.
fn boxPass(src: []const u8, dst: []u8, lines: u32, len: u32, r: u32, step: usize, line_stride: usize) void {
    const d: u32 = 2 * r + 1;
    const last: isize = @as(isize, len) - 1;
    const ri: isize = @intCast(r);
    for (0..lines) |l| for (0..3) |ch| {
        const base = l * line_stride + ch;
        const at = struct {
            fn f(s: []const u8, b: usize, st: usize, i: isize, end: isize) u32 {
                return s[b + @as(usize, @intCast(std.math.clamp(i, 0, end))) * st];
            }
        }.f;
        var acc: u32 = 0;
        var i: isize = -ri;
        while (i <= ri) : (i += 1) acc += at(src, base, step, i, last);
        for (0..len) |x| {
            dst[base + x * step] = @intCast((acc + d / 2) / d);
            const xi: isize = @intCast(x);
            acc += at(src, base, step, xi + ri + 1, last);
            acc -= at(src, base, step, xi - ri, last);
        }
    };
}

test "the box widths approximate the Gaussian's variance" {
    for ([_]f32{ 1, 2.5, 5, 12 }) |sigma| {
        var variance: f32 = 0;
        for (boxWidths(sigma)) |bw| {
            const f: f32 = @floatFromInt(bw);
            variance += (f * f - 1) / 12;
        }
        try std.testing.expectApproxEqAbs(sigma * sigma, variance, sigma * sigma * 0.15 + 0.5);
    }
}

test "a flat picture stays flat up to its edges" {
    const gpa = std.testing.allocator;
    const w = 37;
    const h = 23;
    var src: [w * h * 3]u8 = undefined;
    for (0..w * h) |i| src[i * 3 ..][0..3].* = .{ 200, 90, 17 };
    const b = try blur(gpa, &src, w * 3, 3, w, h, 4, 20);
    defer b.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 10), b.width);
    try std.testing.expectEqual(@as(u32, 6), b.height);
    for (b.pixels) |p| try std.testing.expectEqual(@as(u32, 0xffc85a11), p);
}

test "a point spreads evenly around itself and keeps its brightness" {
    const w = 41;
    const h = 31;
    var a: [w * h * 3]u8 = @splat(0);
    var tmp: [w * h * 3]u8 = @splat(0);
    // Off centre, far enough from every edge that none is reached.
    const px = 17;
    const py = 13;
    a[(py * w + px) * 3 + 1] = 255;
    blurRgb(&a, &tmp, w, h, 2);
    const at = struct {
        fn f(s: []const u8, x: usize, y: usize) u8 {
            return s[(y * w + x) * 3 + 1];
        }
    }.f;
    try std.testing.expect(at(&a, px, py) < 255);
    try std.testing.expect(at(&a, px, py) > at(&a, px + 3, py));
    for (1..6) |d| {
        try std.testing.expectEqual(at(&a, px - d, py), at(&a, px + d, py));
        try std.testing.expectEqual(at(&a, px, py - d), at(&a, px, py + d));
        // Across and down agree up to the rounding of each pass.
        const across: i32 = at(&a, px - d, py);
        const down: i32 = at(&a, px, py - d);
        try std.testing.expect(@abs(across - down) <= 1);
    }
    var total: u32 = 0;
    for (0..w * h) |i| total += a[i * 3 + 1];
    // Rounding at each of the six passes moves it a little.
    try std.testing.expect(total > 200 and total < 310);
    // Red and blue stay black.
    for (0..w * h) |i| try std.testing.expect(a[i * 3] == 0 and a[i * 3 + 2] == 0);
}

test "shrinking averages each block, and the short ones at the edges" {
    // 3 x 2 RGBA by 2: blocks of 2 x 2 and 1 x 2; alpha is skipped.
    const src = [_]u8{
        0,  0, 0, 9, 100, 0, 0, 9, 50,  0, 0, 9,
        20, 0, 0, 9, 40,  0, 0, 9, 150, 0, 0, 9,
    };
    var dst: [2 * 1 * 3]u8 = undefined;
    shrink(&src, 12, 4, 3, 2, 2, &dst);
    try std.testing.expectEqual(@as(u8, 40), dst[0]);
    try std.testing.expectEqual(@as(u8, 100), dst[3]);
}

//! The user's desktop background, which the login screen fades to before
//! the session starts, so the desktop appears where the login screen was.
//! It is drawn as WayStep will draw it at startup: the first workspace's
//! WorkspaceSpecificBack, else WorkspaceBack, across the output layout
//! with each output a head, with WayStep's own code.
//!
//! This runs in a child that has already become the user, so the user's
//! files are read and their images decoded with the user's rights only.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const proto = @import("../proto.zig");
const raster = toolkit.raster;
const proplist = toolkit.proplist;
const PropList = proplist.PropList;
const common = toolkit.tools.common;

const gpa = std.heap.c_allocator;

/// The most pixels a preview may have: 8K by 4K.
const max_pixels = 8192 * 4096;

/// Renders the background for `areas` and sends it on `sock`. False when
/// there is nothing to send.
pub fn render(io: std.Io, sock: c_int, pw: *c.struct_passwd, areas: []const proto.Area) bool {
    const b = proto.bounds(areas);
    if (b.w <= 0 or b.h <= 0 or @as(u64, @intCast(b.w)) * @as(u64, @intCast(b.h)) > max_pixels) return false;
    proplist.setCaseSensitive(false);
    var env = std.process.Environ.Map.init(gpa);
    const home = std.mem.span(pw.pw_dir);
    env.put("HOME", home) catch return false;
    const conf = if (common.exists(gpa, build_options.pkgconfdir)) build_options.pkgconfdir else "/etc/waystep";
    const r: Reader = .{ .io = io, .env = &env, .home = home, .conf = conf };

    const tex = texture(&r) orelse return false;
    defer tex.release();
    const pp = r.read("PixmapPath");
    defer if (pp) |p| p.release();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const ctx: common.Ctx = .{ .gpa = gpa, .io = io, .env = &env, .prog = "", .out = &discard.writer, .err = &discard.writer, .pkgconfdir = conf, .version = "" };
    var loader: Loader = .{ .env = &env, .home = home, .paths = common.pixmapSearchPath(&ctx, pp) catch "" };

    var heads: [proto.max_areas]toolkit.wsback.Rect = undefined;
    for (areas, 0..) |a, i| heads[i] = .{ .x = a.x - b.x, .y = a.y - b.y, .width = a.w, .height = a.h };
    const img = toolkit.wsback.render(gpa, tex, .{
        .width = @intCast(b.w),
        .height = @intCast(b.h),
        .heads = heads[0..areas.len],
        .smooth = r.boolean("SmoothWorkspaceBack"),
        .loader = .{ .ctx = &loader, .load = Loader.load },
    }) orelse return false;
    defer img.release();
    return send(sock, img);
}

/// `img` as XRGB8888 in a sealed memfd, sent with its size.
fn send(sock: c_int, img: *raster.Image) bool {
    const size = @as(usize, img.width) * img.height * 4;
    const fd = c.memfd_create("waystep-dm-preview", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    if (c.ftruncate(fd, @intCast(size)) != 0) return false;
    const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (p == c.MAP_FAILED) return false;
    const out: [*]u8 = @ptrCast(p);
    toXrgb(out[0..size], img);
    _ = c.munmap(p, size);
    // Not F_SEAL_WRITE: the compositor maps wl_shm pools read-write, and
    // cannot map a write-sealed file.
    _ = c.fcntl(fd, c.F_ADD_SEALS, c.F_SEAL_SHRINK | c.F_SEAL_GROW | c.F_SEAL_SEAL);
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u32, payload[0..4], img.width, .little);
    std.mem.writeInt(u32, payload[4..8], img.height, .little);
    return proto.sendFd(sock, .preview, &payload, fd);
}

/// RGB or RGBA pixels to XRGB8888 (B, G, R, X in memory).
fn toXrgb(dst: []u8, img: *const raster.Image) void {
    const ch: usize = img.channels();
    const n = @as(usize, img.width) * img.height;
    for (0..n) |i| {
        const s = img.data[i * ch ..][0..3];
        dst[i * 4 ..][0..4].* = .{ s[2], s[1], s[0], 0xff };
    }
}

const Reader = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    conf: []const u8,

    /// The WindowMaker domain's `key`: the user's, else the global one.
    fn read(r: *const Reader, key: []const u8) ?*PropList {
        const user = toolkit.xdg_paths.userDefaultsPath(gpa, r.env, r.home, "WindowMaker") catch return null;
        const global = toolkit.xdg_paths.globalDefaultsPath(gpa, r.env, r.conf, "WindowMaker") catch return null;
        for ([_][]const u8{ user, global }) |path| {
            const d = proplist.parseFile(gpa, r.io, .cwd(), path, null) catch continue;
            defer d.release();
            if (!d.isDictionary()) continue;
            if (d.getStr(key)) |v| return v.retain();
        }
        return null;
    }

    fn boolean(r: *const Reader, key: []const u8) bool {
        const v = r.read(key) orelse return false;
        defer v.release();
        const s = v.getString() orelse return false;
        return s.len > 0 and switch (std.ascii.toLower(s[0])) {
            'y', 't', '1' => true,
            else => false,
        };
    }
};

/// The first workspace's background, as WayStep shows it at startup.
fn texture(r: *const Reader) ?*PropList {
    if (r.read("WorkspaceSpecificBack")) |sp| {
        defer sp.release();
        if (sp.isArray()) if (sp.at(0)) |t| if (t.isArray() and t.count() > 0) return t.retain();
    }
    return r.read("WorkspaceBack");
}

const Loader = struct {
    env: *const std.process.Environ.Map,
    home: []const u8,
    paths: []const u8,

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const l: *const Loader = @ptrCast(@alignCast(ctx));
        const found = (common.findFile(gpa, l.env, l.home, l.paths, file) catch return null) orelse return null;
        defer gpa.free(found);
        const z = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(z);
        return raster.loadImage(alloc, z, .{}) catch null;
    }
};

//! The users the login screen lists, and their pictures. Pictures come
//! from AccountsService (`/var/lib/AccountsService/icons/NAME`, which
//! GNOME and KDE set), else `~/.face`, read with the login screen's own
//! rights, so only pictures anyone may read are shown.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const Allocator = std.mem.Allocator;

pub const User = struct {
    name: []const u8,
    /// The full name from GECOS, else the login name.
    full: []const u8,
    avatar: ?*raster.Image = null,
};

/// The most users listed.
const max_users = 64;
/// The largest picture file read, and the side it is reduced to.
const max_avatar_bytes = 8 * 1024 * 1024;
const avatar_side = 256;

/// Whether an account is one a person logs in to.
pub fn listable(uid: u32, shell: []const u8, min_uid: u32, max_uid: u32) bool {
    if (uid < min_uid or uid > max_uid) return false;
    if (shell.len == 0) return false;
    const base = std.fs.path.basename(shell);
    return !(std.mem.eql(u8, base, "nologin") or std.mem.eql(u8, base, "false"));
}

/// The listable users with their pictures, sorted by full name, in
/// `arena`.
pub fn list(arena: Allocator, min_uid: u32, max_uid: u32) []User {
    var out: std.ArrayList(User) = .empty;
    c.setpwent();
    defer c.endpwent();
    while (out.items.len < max_users) {
        const pw = c.getpwent() orelse break;
        const shell: []const u8 = if (pw.*.pw_shell != null) std.mem.span(pw.*.pw_shell) else "";
        if (!listable(pw.*.pw_uid, shell, min_uid, max_uid)) continue;
        const name = arena.dupe(u8, std.mem.span(pw.*.pw_name)) catch break;
        const gecos: []const u8 = if (pw.*.pw_gecos != null) std.mem.span(pw.*.pw_gecos) else "";
        const first = gecos[0 .. std.mem.indexOfScalar(u8, gecos, ',') orelse gecos.len];
        const full = if (first.len > 0) arena.dupe(u8, first) catch name else name;
        const home = arena.dupe(u8, std.mem.span(pw.*.pw_dir)) catch break;
        // Each name once, the first entry winning, as getpwnam finds it.
        for (out.items) |u| {
            if (std.mem.eql(u8, u.name, name)) break;
        } else out.append(arena, .{ .name = name, .full = full, .avatar = avatar(arena, name, home) }) catch break;
    }
    std.mem.sort(User, out.items, {}, struct {
        fn less(_: void, a: User, b: User) bool {
            return std.ascii.lessThanIgnoreCase(a.full, b.full);
        }
    }.less);
    return out.items;
}

fn avatar(arena: Allocator, name: []const u8, home: []const u8) ?*raster.Image {
    const paths = [_][]const u8{
        std.fmt.allocPrint(arena, "/var/lib/AccountsService/icons/{s}", .{name}) catch return null,
        std.fmt.allocPrint(arena, "{s}/.face", .{home}) catch return null,
        std.fmt.allocPrint(arena, "{s}/.face.icon", .{home}) catch return null,
    };
    for (paths) |p| if (load(arena, p)) |img| return img;
    return null;
}

/// A picture file, reduced to `avatar_side` at most.
fn load(arena: Allocator, path: []const u8) ?*raster.Image {
    const z = arena.dupeSentinel(u8, path, 0) catch return null;
    var st: c.struct_stat = undefined;
    if (c.stat(z.ptr, &st) != 0 or st.st_mode & c.S_IFMT != c.S_IFREG or st.st_size > max_avatar_bytes) return null;
    if (c.access(z.ptr, c.R_OK) != 0) return null;
    const img = raster.loadImage(std.heap.c_allocator, z, .{}) catch return null;
    if (img.width <= avatar_side and img.height <= avatar_side) return img;
    defer img.release();
    // Square pictures keep their shape; others are fitted inside.
    const big = @max(img.width, img.height);
    const w: u32 = @max(1, img.width * avatar_side / big);
    const h: u32 = @max(1, img.height * avatar_side / big);
    return raster.smoothScaleImage(img, w, h, .mitchell) catch null;
}

test "only people's accounts are listed" {
    try std.testing.expect(listable(1000, "/bin/bash", 1000, 59999));
    try std.testing.expect(!listable(999, "/bin/bash", 1000, 59999));
    try std.testing.expect(!listable(65534, "/bin/bash", 1000, 59999));
    try std.testing.expect(!listable(1001, "/sbin/nologin", 1000, 59999));
    try std.testing.expect(!listable(1001, "/usr/bin/false", 1000, 59999));
    try std.testing.expect(!listable(1001, "", 1000, 59999));
}

//! What the login screen takes from WayStep's look: the system font, and
//! the icon tile (IconBack) that the users' pictures sit in, as
//! application icons sit in the Dock. Both come from the login screen's
//! own WayStep settings, which are the installed defaults unless an
//! administrator changes them.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const raster = toolkit.raster;
const Store = @import("store.zig").Store;

const gpa = std.heap.c_allocator;

/// The desktop's font from GTK's settings, else WINGs' system fonts from
/// WMGLOBAL, as WayStep's other programs choose it.
pub fn fontConfig(store: *Store) ui.FontConfig {
    if (toolkit.gtk_settings.fontConfig(gpa, store.io, store.env, store.home())) |g| return g;
    var cfg: ui.FontConfig = .{};
    if (store.read("WMGLOBAL", "SystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.system_font = gpa.dupe(u8, s) catch cfg.system_font;
    }
    if (store.read("WMGLOBAL", "BoldSystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.bold_system_font = gpa.dupe(u8, s) catch cfg.bold_system_font;
    }
    if (store.read("WMGLOBAL", "DefaultFontSize")) |v| {
        defer v.release();
        if (v.getString()) |s| if (std.fmt.parseInt(i32, s, 10)) |n| {
            if (n > 0 and n < 72) cfg.default_font_size = n;
        } else |_| {};
    }
    return cfg;
}

fn ignoreWarning(_: []const u8) void {}

/// The icon tile at `size` pixels, as WayStep draws the Dock's; null
/// when the theme cannot be read.
pub fn iconTile(store: *Store, size: u32) ?*raster.Image {
    const env = store.env;
    const user = toolkit.xdg_paths.userDefaultsPath(gpa, env, store.home(), "WindowMaker") catch return null;
    const global = toolkit.xdg_paths.globalDefaultsPath(gpa, env, store.pkgconfdir, "WindowMaker") catch return null;
    var d = toolkit.defaults.Defaults.load(gpa, store.io, .{
        .screen_width = 1920,
        .screen_height = 1080,
        .pkgdatadir = store.pkgdatadir,
        .warn = ignoreWarning,
    }, global, user) catch return null;
    defer d.deinit();
    var loader: Loader = .{ .store = store, .paths = store.pixmapPath() catch "" };
    var theme = toolkit.theme.Theme.fromDefaults(gpa, &d, .{ .ctx = &loader, .load = Loader.load }) catch return null;
    defer theme.deinit();
    theme.icon_size = size;
    return theme.renderIconTile() catch null;
}

const Loader = struct {
    store: *Store,
    paths: []const u8,

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const l: *const Loader = @ptrCast(@alignCast(ctx));
        const found = (toolkit.tools.common.findFile(gpa, l.store.env, l.store.home(), l.paths, file) catch return null) orelse return null;
        defer gpa.free(found);
        const z = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(z);
        return raster.loadImage(alloc, z, .{}) catch null;
    }
};

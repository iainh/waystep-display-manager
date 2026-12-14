//! WayStep's defaults domains, read the way WayStep reads them (the
//! user's file over the global one), for the background, the fonts and
//! the icon tile. A trimmed copy of the control centre's store.zig.

const std = @import("std");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const proplist = toolkit.proplist;
const PropList = proplist.PropList;
const common = toolkit.tools.common;

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    pkgdatadir: []const u8,
    pkgconfdir: []const u8,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Store {
        const data = findDataDir(gpa, env);
        return .{ .gpa = gpa, .io = io, .env = env, .pkgdatadir = data, .pkgconfdir = findConfDir(gpa, env, data) };
    }

    /// WayStep's data directory: $WAYSTEP_PKGDATADIR, the one this was
    /// built for when it exists, else the first $XDG_DATA_DIRS/waystep.
    fn findDataDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) []const u8 {
        if (env.get("WAYSTEP_PKGDATADIR")) |d| return d;
        if (common.exists(gpa, build_options.pkgdatadir)) return build_options.pkgdatadir;
        const list = env.get("XDG_DATA_DIRS") orelse "";
        var it = std.mem.tokenizeScalar(u8, if (list.len > 0) list else "/usr/local/share:/usr/share", ':');
        while (it.next()) |d| {
            const p = std.fs.path.join(gpa, &.{ d, "waystep" }) catch continue;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        return build_options.pkgdatadir;
    }

    /// WayStep's global defaults: $WAYSTEP_PKGCONFDIR, the one this was
    /// built for when it exists, else PREFIX/etc/waystep beside the data
    /// directory, else /etc/waystep.
    fn findConfDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, datadir: []const u8) []const u8 {
        if (env.get("WAYSTEP_PKGCONFDIR")) |d| return d;
        if (common.exists(gpa, build_options.pkgconfdir)) return build_options.pkgconfdir;
        const suffix = "/share/waystep";
        if (std.mem.endsWith(u8, datadir, suffix)) {
            const p = std.mem.concat(gpa, u8, &.{ datadir[0 .. datadir.len - suffix.len], "/etc/waystep" }) catch return build_options.pkgconfdir;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        if (common.exists(gpa, "/etc/waystep")) return "/etc/waystep";
        return build_options.pkgconfdir;
    }

    pub fn home(s: *const Store) []const u8 {
        return toolkit.gnustep_paths.homeDir(s.env);
    }

    /// The domain's value of `key`: the user's, else the global one.
    /// The caller releases it.
    pub fn read(s: *Store, domain: []const u8, key: []const u8) ?*PropList {
        const user = toolkit.xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return null;
        defer s.gpa.free(user);
        const global = toolkit.xdg_paths.globalDefaultsPath(s.gpa, s.env, s.pkgconfdir, domain) catch return null;
        defer s.gpa.free(global);
        for ([_][]const u8{ user, global }) |path| {
            const d = proplist.parseFile(s.gpa, s.io, .cwd(), path, null) catch continue;
            defer d.release();
            if (!d.isDictionary()) continue;
            if (d.getStr(key)) |v| return v.retain();
        }
        return null;
    }

    /// A WindowMaker boolean as WayStep reads it (YES, Y, TRUE or 1 is
    /// on), else `default`.
    pub fn readBool(s: *Store, key: []const u8, default: bool) bool {
        const v = s.read("WindowMaker", key) orelse return default;
        defer v.release();
        const str = v.getString() orelse return default;
        if (str.len == 0) return default;
        return switch (std.ascii.toLower(str[0])) {
            'y', 't', '1' => true,
            'n', 'f', '0' => false,
            else => default,
        };
    }

    /// PixmapPath as WayStep searches it. The caller frees it.
    pub fn pixmapPath(s: *Store) ![]u8 {
        const pp = s.read("WindowMaker", "PixmapPath");
        defer if (pp) |p| p.release();
        var out: std.Io.Writer.Discarding = .init(&.{});
        const ctx: common.Ctx = .{
            .gpa = s.gpa,
            .io = s.io,
            .env = s.env,
            .prog = "",
            .out = &out.writer,
            .err = &out.writer,
            .pkgconfdir = s.pkgconfdir,
            .version = "",
        };
        return common.pixmapSearchPath(&ctx, pp);
    }
};

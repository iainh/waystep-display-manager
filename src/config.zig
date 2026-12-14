//! waystep-dm.conf: `key = value` lines, `#` comments, read by the daemon
//! and the greeter. Unknown keys are ignored with a warning, so a newer
//! file does not stop an older daemon.
//!
//!     vt = 1
//!     greeter_user = waystep-greeter
//!     compositor = waystep --locked --no-xwayland
//!     default_session = waystep
//!     show_users = yes
//!     autologin_user =

const std = @import("std");
const build_options = @import("build_options");

const log = std.log.scoped(.config);

pub const Config = struct {
    /// The virtual terminal the login screen and sessions run on.
    vt: u8 = 1,
    /// Who the login screen runs as.
    greeter_user: []const u8 = "waystep-greeter",
    /// The compositor the login screen runs in; the greeter is added
    /// with `-s`. It must start locked (`--locked`), so nothing shows
    /// before the greeter draws.
    compositor: []const u8 = "waystep --locked --no-xwayland",
    /// The greeter program.
    greeter: []const u8 = build_options.bindir ++ "/waystep-greeter",
    /// The session chosen until a user picks another.
    default_session: []const u8 = "waystep",
    /// Who is logged in to `default_session` without a password on the
    /// first start after boot; empty for nobody.
    autologin_user: []const u8 = "",
    /// Show a list of users to pick from; else only a name field.
    show_users: bool = true,
    /// Users listed: UIDs in this range with a login shell.
    min_uid: u32 = 1000,
    max_uid: u32 = 59999,
    /// PATH for sessions before the login shell sets its own.
    path: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin:/bin:/sbin",

    /// The whole file, which the strings point into.
    text: []const u8 = "",

    pub fn deinit(cfg: *Config, gpa: std.mem.Allocator) void {
        gpa.free(cfg.text);
        cfg.* = undefined;
    }
};

/// The installed file.
pub const default_path = build_options.sysconfdir ++ "/waystep-dm.conf";

/// Reads `path`; a missing file gives the defaults.
pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Config {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    return parse(text);
}

/// Parses `text`, which the result keeps.
pub fn parse(text: []const u8) Config {
    var cfg: Config = .{ .text = text };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            log.warn("line {d}: no '='", .{n});
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        set(&cfg, key, value) catch log.warn("line {d}: bad value for {s}", .{ n, key });
    }
    return cfg;
}

fn set(cfg: *Config, key: []const u8, value: []const u8) !void {
    const eql = std.mem.eql;
    if (eql(u8, key, "vt")) {
        const vt = try std.fmt.parseInt(u8, value, 10);
        if (vt < 1 or vt > 63) return error.Range;
        cfg.vt = vt;
    } else if (eql(u8, key, "min_uid")) {
        cfg.min_uid = try std.fmt.parseInt(u32, value, 10);
    } else if (eql(u8, key, "max_uid")) {
        cfg.max_uid = try std.fmt.parseInt(u32, value, 10);
    } else if (eql(u8, key, "show_users")) {
        cfg.show_users = try boolean(value);
    } else {
        if (value.len == 0) return error.Empty;
        inline for (.{ "greeter_user", "compositor", "greeter", "default_session", "autologin_user", "path" }) |f| {
            if (eql(u8, key, f)) {
                @field(cfg, f) = value;
                return;
            }
        }
        log.warn("unknown key {s}", .{key});
    }
}

fn boolean(v: []const u8) !bool {
    if (v.len == 0) return error.Empty;
    return switch (std.ascii.toLower(v[0])) {
        'y', 't', '1' => true,
        'n', 'f', '0' => false,
        else => error.NotBoolean,
    };
}

test "settings are read, and bad or unknown lines leave the defaults" {
    const cfg = parse(
        \\# a comment
        \\vt = 7
        \\  compositor =  waystep --locked -d  
        \\show_users = no
        \\min_uid = many
        \\vt = 99
        \\nonsense
        \\colour = blue
        \\autologin_user = iain
    );
    try std.testing.expectEqualStrings("iain", cfg.autologin_user);
    try std.testing.expectEqual(@as(u8, 7), cfg.vt);
    try std.testing.expectEqualStrings("waystep --locked -d", cfg.compositor);
    try std.testing.expect(!cfg.show_users);
    try std.testing.expectEqual(@as(u32, 1000), cfg.min_uid);
    try std.testing.expectEqualStrings("waystep-greeter", cfg.greeter_user);
}

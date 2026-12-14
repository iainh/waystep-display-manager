//! The Wayland sessions a user can log in to: the desktop entries in the
//! `wayland-sessions` directories. The greeter lists them; the daemon
//! looks the chosen one up again by its id, so the command it runs never
//! comes from the greeter.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Session = struct {
    /// The file's name less `.desktop`.
    id: []const u8,
    name: []const u8,
    /// The command, field codes removed.
    exec: []const u8,
    /// DesktopNames, `:`-separated as XDG_CURRENT_DESKTOP takes them.
    desktop_names: []const u8,
};

/// Where session files are looked for, first first: the prefix this was
/// installed in, then the usual places.
pub const dirs = [_][]const u8{
    build_options.pkgdatadir ++ "/../wayland-sessions",
    "/usr/local/share/wayland-sessions",
    "/usr/share/wayland-sessions",
};

/// Whether `id` can name a session file: no path separators or dots
/// leading, nothing a shell or a path would read specially.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or id[0] == '.' or id[0] == '-') return false;
    for (id) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '+', '@' => {},
        else => return false,
    };
    return true;
}

/// Every session that can run, sorted by name; the first file of an id
/// wins. Allocated in `arena`.
pub fn list(arena: Allocator, io: Io, path: []const u8) ![]Session {
    var out: std.ArrayList(Session) = .empty;
    for (dirs) |d| {
        var dir = Io.Dir.cwd().openDir(io, d, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |de| {
            if (!std.mem.endsWith(u8, de.name, ".desktop")) continue;
            const id = de.name[0 .. de.name.len - ".desktop".len];
            if (!validId(id)) continue;
            for (out.items) |s| {
                if (std.mem.eql(u8, s.id, id)) break;
            } else {
                if (try load(arena, io, d, id, path)) |s| try out.append(arena, s);
            }
        }
    }
    std.mem.sort(Session, out.items, {}, struct {
        fn less(_: void, a: Session, b: Session) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);
    return out.items;
}

/// The session `id`, if it can run.
pub fn find(arena: Allocator, io: Io, id: []const u8, path: []const u8) ?Session {
    if (!validId(id)) return null;
    for (dirs) |d| {
        if (load(arena, io, d, id, path) catch null) |s| return s;
    }
    return null;
}

fn load(arena: Allocator, io: Io, dir: []const u8, id: []const u8, path: []const u8) !?Session {
    const file = try std.fmt.allocPrint(arena, "{s}/{s}.desktop", .{ dir, id });
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 * 1024)) catch return null;
    const e = (parse(arena, text) catch return null) orelse return null;
    if (e.try_exec) |t| if (!installed(arena, t, path)) return null;
    return .{ .id = try arena.dupe(u8, id), .name = e.name, .exec = e.exec, .desktop_names = e.desktop_names };
}

/// Whether TryExec's program is there: a path, or a name on `path`.
fn installed(arena: Allocator, prog: []const u8, path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, prog, '/') != null) return executable(arena, prog);
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| {
        const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ d, prog }) catch return false;
        if (executable(arena, p)) return true;
    }
    return false;
}

fn executable(arena: Allocator, p: []const u8) bool {
    const z = arena.dupeSentinel(u8, p, 0) catch return false;
    return c.access(z.ptr, c.X_OK) == 0;
}

const Entry = struct {
    name: []const u8,
    exec: []const u8,
    desktop_names: []const u8,
    try_exec: ?[]const u8,
};

/// The [Desktop Entry] group of `text`: null when it is hidden, not an
/// application, or has no Name or Exec.
fn parse(arena: Allocator, text: []const u8) !?Entry {
    var name: ?[]const u8 = null;
    var exec: ?[]const u8 = null;
    var names: []const u8 = "";
    var try_exec: ?[]const u8 = null;
    var in_group = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const eql = std.mem.eql;
        if (eql(u8, key, "Name")) {
            name = value;
        } else if (eql(u8, key, "Exec")) {
            exec = value;
        } else if (eql(u8, key, "TryExec")) {
            try_exec = value;
        } else if (eql(u8, key, "DesktopNames")) {
            names = value;
        } else if (eql(u8, key, "Hidden") or eql(u8, key, "NoDisplay")) {
            if (eql(u8, value, "true")) return null;
        } else if (eql(u8, key, "Type")) {
            if (!eql(u8, value, "Application")) return null;
        }
    }
    const n = name orelse return null;
    const e = try stripFieldCodes(arena, exec orelse return null);
    if (e.len == 0 or std.mem.indexOfScalar(u8, e, 0) != null) return null;
    const dn = try arena.dupe(u8, std.mem.trimEnd(u8, names, ";"));
    std.mem.replaceScalar(u8, dn, ';', ':');
    return .{ .name = try arena.dupe(u8, n), .exec = e, .desktop_names = dn, .try_exec = try_exec };
}

/// Exec without its field codes (%f, %U and the like), and %% as %.
fn stripFieldCodes(arena: Allocator, exec: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < exec.len) : (i += 1) {
        if (exec[i] == '%' and i + 1 < exec.len) {
            i += 1;
            if (exec[i] == '%') try out.append(arena, '%');
            continue;
        }
        try out.append(arena, exec[i]);
    }
    return std.mem.trim(u8, out.items, " ");
}

test "a session entry gives its name, command and desktop names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = (try parse(a,
        \\[Desktop Entry]
        \\Name=WayStep
        \\Exec=waystep --debug %U 100%%
        \\DesktopNames=waystep;wlroots;
        \\[Desktop Action Other]
        \\Name=Not this
    )).?;
    try std.testing.expectEqualStrings("WayStep", e.name);
    try std.testing.expectEqualStrings("waystep --debug  100%", e.exec);
    try std.testing.expectEqualStrings("waystep:wlroots", e.desktop_names);
    try std.testing.expect(try parse(a, "[Desktop Entry]\nName=X\nExec=x\nHidden=true\n") == null);
    try std.testing.expect(try parse(a, "[Desktop Entry]\nName=X\n") == null);
}

test "session ids cannot escape the sessions directory" {
    try std.testing.expect(validId("waystep"));
    try std.testing.expect(validId("gnome-wayland"));
    for ([_][]const u8{ "", "../etc/passwd", "a/b", ".hidden", "-x", "a b", "a;b" }) |bad|
        try std.testing.expect(!validId(bad));
}

//! waystep-greeter: waystep-dm's login screen. It runs as its own user in
//! a WayStep started with `--locked`, takes the lock with
//! ext-session-lock-v1 so it alone shows and takes input, and talks to
//! the daemon through the socket in $WAYSTEP_DM_SOCKET.
//!
//! It fades in from black; a wrong password shakes the panel; a right
//! one fades the panel out and the user's own desktop background in, and
//! the daemon then hands the screen to the user's session, which starts
//! on that same background.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const build_options = @import("build_options");
const proto = @import("proto.zig");
const config = @import("config.zig");
const sessions = @import("sessions.zig");
const Password = toolkit.lock.password.Password;
const display_mod = toolkit.lock.display;
const Display = display_mod.Display;
const Panel = @import("greeter/panel.zig").Panel;
const Store = toolkit.store.Store;
const background = toolkit.lock.background;
const users = @import("greeter/users.zig");
const look = @import("greeter/look.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.greeter);

/// The answer is cleared after this many seconds without typing.
const clear_after = 30;

const Anim = enum { none, fade_in, shake, fade_out };
const durations = std.enums.EnumArray(Anim, u64).init(.{ .none = 0, .fade_in = 450, .shake = 420, .fade_out = 700 });

const App = struct {
    display: *Display,
    panel: Panel,
    pw: Password,
    back: background.Background,
    daemon_fd: c_int,
    wake_fd: c_int,
    anim_fd: c_int,
    clear_fd: c_int,
    home: []const u8,

    anim: Anim = .none,
    anim_start: u64 = 0,
    /// The preview came with a picture.
    has_preview: bool = false,

    // ---- talking to the daemon ----

    fn send(app: *App, kind: proto.Kind, payload: []const u8) void {
        if (!proto.send(app.daemon_fd, kind, payload)) app.display.stop();
    }

    /// Starts authenticating the chosen user.
    fn login(app: *App) void {
        const name = app.panel.userName();
        app.panel.setPrompt(null, false);
        app.clearAnswer();
        if (name.len == 0) return;
        app.send(.login, name);
    }

    fn select(app: *App, i: usize) void {
        const p = &app.panel;
        if (i == p.selected and p.prompt != null) return;
        p.selected = i;
        p.setStatus("", false);
        if (p.other()) {
            p.focus = .name;
            p.setPrompt(null, false);
            app.clearAnswer();
            app.send(.cancel, "");
        } else app.login();
    }

    fn submit(app: *App) void {
        const p = &app.panel;
        if (p.prompt == null or p.busy) return;
        app.send(.answer, app.pw.bytes());
        app.clearAnswer();
        p.setPrompt(null, false);
        p.busy = true;
        p.setStatus("Checking\u{2026}", false);
    }

    fn clearAnswer(app: *App) void {
        app.pw.clear();
        app.panel.sync(&app.pw);
        app.armClear(false);
    }

    fn armClear(app: *App, on: bool) void {
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (on) spec.it_value.tv_sec = clear_after;
        _ = c.timerfd_settime(app.clear_fd, 0, &spec, null);
    }

    /// The user is in: remember them and ask for the session's preview.
    fn succeeded(app: *App) void {
        const p = &app.panel;
        p.busy = true;
        p.setStatus("Starting\u{2026}", false);
        const s = if (p.session < p.session_list.len) p.session_list[p.session].id else "";
        saveLast(app.home, p.userName(), s);
        var areas: [proto.max_areas]proto.Area = undefined;
        var n: usize = 0;
        for (app.display.outputs.items) |o| {
            if (!o.configured or n == areas.len) continue;
            areas[n] = .{ .x = o.x, .y = o.y, .w = o.width, .h = o.height };
            n += 1;
        }
        var buf: [proto.max_len]u8 = undefined;
        const msg = proto.encodeStart(&buf, s, areas[0..n]) orelse return;
        app.send(.start, msg);
    }

    fn onDaemon(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const p = &app.panel;
        var buf: [proto.max_len]u8 = undefined;
        const m = switch (proto.recv(app.daemon_fd, &buf)) {
            .message => |m| m,
            .again => return,
            .closed => {
                log.err("the daemon went away", .{});
                return app.display.stop();
            },
        };
        defer if (m.fd >= 0) {
            _ = c.close(m.fd);
        };
        switch (m.kind) {
            .prompt_secret, .prompt_visible => {
                p.busy = false;
                p.setPrompt(m.payload, m.kind == .prompt_visible);
                if (p.status_error == false) p.setStatus("", false);
                app.clearAnswer();
            },
            .info => p.setStatus(m.payload, false),
            .err, .notice => p.setStatus(m.payload, true),
            .success => app.succeeded(),
            .failure => {
                p.busy = false;
                p.setStatus(m.payload, true);
                app.animate(.shake);
                // A fresh attempt for the same user.
                if (!p.other() or p.userName().len > 0) app.login();
            },
            .preview => {
                app.has_preview = false;
                if (m.fd >= 0 and m.payload.len == 8) {
                    const w = std.mem.readInt(u32, m.payload[0..4], .little);
                    const h = std.mem.readInt(u32, m.payload[4..8], .little);
                    var areas: [proto.max_areas]proto.Area = undefined;
                    var n: usize = 0;
                    for (app.display.outputs.items) |o| {
                        if (!o.configured or n == areas.len) continue;
                        areas[n] = .{ .x = o.x, .y = o.y, .w = o.width, .h = o.height };
                        n += 1;
                    }
                    const b = proto.bounds(areas[0..n]);
                    if (w <= proto.max_preview_side and h <= proto.max_preview_side)
                        app.has_preview = app.display.showPreview(m.fd, @intCast(w), @intCast(h), .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h });
                }
                p.setStatus("", false);
                app.animate(.fade_out);
            },
            else => {},
        }
        app.display.redraw();
    }

    // ---- animation ----

    fn animate(app: *App, a: Anim) void {
        app.anim = a;
        app.anim_start = now();
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_nsec = 1_000_000;
        spec.it_interval.tv_nsec = 16_000_000;
        _ = c.timerfd_settime(app.anim_fd, 0, &spec, null);
        if (!app.display.canFade() and a != .shake) {
            // Nothing to fade with: straight to the end.
            app.anim_start -= durations.get(a) * std.time.ns_per_ms;
        }
    }

    fn onAnim(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.anim_fd, &n, 8);
        const d = app.display;
        const total = durations.get(app.anim) * std.time.ns_per_ms;
        const t: f32 = if (total == 0) 1 else @min(1, @as(f32, @floatFromInt(now() - app.anim_start)) / @as(f32, @floatFromInt(total)));
        const e = t * t * (3 - 2 * t);
        switch (app.anim) {
            .none => {},
            .fade_in => {
                d.setAlpha(.background, e);
                d.setAlpha(.panel, e);
            },
            .shake => {
                d.panel_offset = @intFromFloat(@round(@sin(t * 6 * std.math.pi) * 14 * (1 - t)));
                d.redraw();
            },
            .fade_out => {
                // The panel goes first, then the desktop comes up.
                const pt = @min(1, t * 1.6);
                d.setAlpha(.panel, 1 - pt * pt * (3 - 2 * pt));
                if (app.has_preview) d.setAlpha(.preview, e) else d.setAlpha(.background, 1 - e);
            },
        }
        if (t < 1) return;
        const done = app.anim;
        app.anim = .none;
        d.panel_offset = 0;
        const off = std.mem.zeroes(c.struct_itimerspec);
        _ = c.timerfd_settime(app.anim_fd, 0, &off, null);
        if (done == .fade_out) app.send(.ready, "");
    }

    // ---- input ----

    fn key(app: *App, sym: u32, mods: ui.Mods, utf8: []const u8) void {
        const p = &app.panel;
        if (p.busy or app.anim == .fade_out) return;
        const pw = &app.pw;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            if (p.other()) p.focus = if (p.focus == .name) .answer else .name;
            return app.display.redraw();
        }
        if (p.focus == .name) return app.uiPass(.{ .key = .{ .key = ui.Key.fromKeysym(sym, utf8), .mods = mods } });
        switch (sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => return app.submit(),
            c.XKB_KEY_Escape => pw.clear(),
            c.XKB_KEY_BackSpace => if (mods.ctrl) pw.clear() else pw.backspace(),
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => pw.deleteForward(),
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left, c.XKB_KEY_Right, c.XKB_KEY_KP_Right => {
                const right = sym == c.XKB_KEY_Right or sym == c.XKB_KEY_KP_Right;
                if (pw.len == 0 and p.show_users) {
                    // With nothing typed, the arrows choose the user.
                    const count = p.users.len + 1;
                    return app.select(if (right) (p.selected + 1) % count else (p.selected + count - 1) % count);
                }
                if (right) pw.right() else pw.left();
            },
            c.XKB_KEY_Home, c.XKB_KEY_KP_Home => pw.home(),
            c.XKB_KEY_End, c.XKB_KEY_KP_End => pw.end(),
            else => {
                if (p.prompt == null) return;
                if (mods.ctrl) {
                    if (sym == c.XKB_KEY_u or sym == c.XKB_KEY_U) pw.clear() else return;
                } else {
                    if (utf8.len == 0 or utf8[0] < 0x20 or utf8[0] == 0x7f) return;
                    pw.insert(utf8);
                    if (p.status_error) p.setStatus("", false);
                }
            },
        }
        p.sync(pw);
        app.armClear(pw.len > 0);
        app.display.redraw();
    }

    /// Runs one event pass of the panel and acts on what it returns.
    fn uiPass(app: *App, ev: ui.Event) void {
        const p = &app.panel;
        const u = &p.ui;
        u.begin(ev, null);
        const action = p.pass() catch .none;
        u.end();
        app.display.setCursor(u.cursor);
        switch (action) {
            .none => {},
            .submit => app.submit(),
            .submit_name => app.login(),
            .select => |i| app.select(i),
            .place_cursor => |i| {
                app.pw.setCursorChar(i);
                p.sync(&app.pw);
            },
            .power => |pwr| app.send(.power, &.{@intFromEnum(pwr)}),
            .session_changed => {},
        }
        if (u.changed or ev != .motion or action != .none) app.display.redraw();
        u.changed = false;
    }

    // ---- Display.Handler ----

    fn size(ctx: *anyopaque) [2]i32 {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.panel.size();
    }

    fn paint(ctx: *anyopaque, pt: *ui.Paint) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.panel.ui;
        u.begin(.none, pt.surface());
        _ = app.panel.pass() catch {};
        u.end();
        u.changed = false;
        pt.flush(null);
        if (u.overlay(pt.surface())) |r| pt.flush(r);
    }

    fn input(ctx: *anyopaque, ev: display_mod.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.panel.ui;
        const e: ui.Event = switch (ev) {
            .enter, .motion => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            .leave => blk: {
                u.pointer = .{ .x = -1, .y = -1 };
                break :blk .motion;
            },
            .press => |pr| if (app.panel.busy or app.anim == .fade_out) return else .{ .press = .{ .button = pr.button, .time = pr.time } },
            .release => |b| .{ .release = b },
            .key => |k| return app.key(k.sym, k.mods, k.utf8),
            .modifiers => {
                const caps = app.display.capsLock();
                const layout = app.display.layoutName();
                const same = if (layout) |l| (if (app.panel.layout) |o| std.mem.eql(u8, l, o) else false) else app.panel.layout == null;
                if (caps != app.panel.caps_lock or !same) {
                    app.panel.caps_lock = caps;
                    app.panel.layout = layout;
                    app.display.redraw();
                }
                return;
            },
        };
        app.uiPass(e);
    }

    fn outputs(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.display.redraw();
        app.requestBackground();
    }

    fn requestBackground(app: *App) void {
        var areas: std.ArrayList(background.Area) = .empty;
        defer areas.deinit(gpa);
        for (app.display.outputs.items) |o| {
            if (!o.configured or o.width <= 0 or o.height <= 0) continue;
            areas.append(gpa, .{ .id = o.name, .x = o.x, .y = o.y, .w = o.width, .h = o.height }) catch return;
        }
        app.back.request(areas.items);
    }

    fn onWake(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.wake_fd, &n, 8);
        var results = app.back.take() orelse return;
        defer results.deinit(gpa);
        for (results.items) |r| {
            const o = for (app.display.outputs.items) |o| {
                if (o.name == r.id) break o;
            } else {
                r.image.deinit(gpa);
                continue;
            };
            if (o.blurred) |old| old.deinit(gpa);
            o.blurred = r.image;
            app.display.showBackground(o);
        }
    }

    fn onClear(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.clear_fd, &n, 8);
        app.clearAnswer();
        app.display.redraw();
    }
};

fn now() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

// ---- the last login ----

/// `HOME/last-login`: the last user's name and session, a line each.
fn lastPath(buf: []u8, home: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/last-login", .{home}, 0) catch null;
}

fn saveLast(home: []const u8, user: []const u8, session: []const u8) void {
    var pbuf: [4096]u8 = undefined;
    const path = lastPath(&pbuf, home) orelse return;
    var tmp_buf: [4096]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.new", .{path}, 0) catch return;
    const fd = c.open(tmp.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    var line: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "{s}\n{s}\n", .{ user, session }) catch "";
    const ok = c.write(fd, text.ptr, text.len) == @as(isize, @intCast(text.len));
    _ = c.close(fd);
    if (ok) _ = c.rename(tmp.ptr, path.ptr) else _ = c.unlink(tmp.ptr);
}

const Last = struct { user: []const u8 = "", session: []const u8 = "" };

fn readLast(io: std.Io, home: []const u8) Last {
    var pbuf: [4096]u8 = undefined;
    const path = lastPath(&pbuf, home) orelse return .{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024)) catch return .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    return .{ .user = it.next() orelse "", .session = it.next() orelse "" };
}

/// The computer's name, for the panel's title.
fn hostName() []const u8 {
    var buf: [256]u8 = undefined;
    if (c.gethostname(&buf, buf.len) != 0) return "WayStep";
    const name = std.mem.sliceTo(&buf, 0);
    return gpa.dupe(u8, if (name.len > 0) name else "WayStep") catch "WayStep";
}

fn connectDaemon(path: []const u8) !c_int {
    var addr = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    if (path.len >= addr.sun_path.len) return error.NameTooLong;
    @memcpy(addr.sun_path[0..path.len], path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
        _ = c.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            std.debug.print("waystep-greeter {s}\n", .{build_options.version});
            return 0;
        }
        std.debug.print("Usage: waystep-greeter\n\nwaystep-dm's login screen; waystep-dm starts it.\n", .{});
        return if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) 0 else 1;
    }
    if (c.getuid() == 0 or c.geteuid() == 0) {
        std.debug.print("waystep-greeter: refusing to run as root\n", .{});
        return 1;
    }
    return run(init) catch |e| {
        log.err("{t}", .{e});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const env = init.environ_map;
    const sock_path = env.get("WAYSTEP_DM_SOCKET") orelse return error.NoDaemonSocket;
    const daemon_fd = try connectDaemon(sock_path);
    const cfg = try config.load(gpa, init.io, env.get("WAYSTEP_DM_CONFIG") orelse config.default_path);

    toolkit.proplist.setCaseSensitive(false);
    var store = Store.init(gpa, init.io, env, .{ .prog = "waystep-greeter", .version = build_options.version, .pkgdatadir = build_options.pkgdatadir, .pkgconfdir = build_options.pkgconfdir });
    const home = store.home();
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    const user_list = if (cfg.show_users) users.list(arena.allocator(), cfg.min_uid, cfg.max_uid) else &.{};
    const session_list = sessions.list(arena.allocator(), init.io, cfg.path) catch &.{};
    const last = readLast(init.io, home);

    const app = try gpa.create(App);
    app.* = .{
        .display = undefined,
        .panel = try Panel.init(lib, look.fontConfig(&store), hostName(), user_list, cfg.show_users, session_list, try look.load(&store, 64)),
        .pw = try Password.init(),
        .back = undefined,
        .daemon_fd = daemon_fd,
        .wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK),
        .anim_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .clear_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .home = home,
    };
    defer app.pw.deinit();
    const p = &app.panel;
    // The last user and session, else the configured session.
    for (user_list, 0..) |u, i| if (std.mem.eql(u8, u.name, last.user)) {
        p.selected = i;
    };
    if (p.other() and last.user.len > 0) p.name.setText(gpa, last.user) catch {};
    const want = if (last.session.len > 0) last.session else cfg.default_session;
    for (session_list, 0..) |s, i| if (std.mem.eql(u8, s.id, want)) {
        p.session = i;
    };
    app.back.init(&store, app.wake_fd);

    app.display = try Display.connect(.{ .ctx = app, .size = App.size, .paint = App.paint, .input = App.input, .outputs = App.outputs });
    app.display.colour = app.back.colour;
    // Everything starts faded out, over the compositor's black.
    if (app.display.canFade()) {
        app.display.alpha = .{ 0, 0, 0 };
    }
    try app.display.lockSession();
    app.animate(.fade_in);
    app.requestBackground();
    if (!p.other()) app.login();

    const watches = [_]Display.Watch{
        .{ .fd = &app.daemon_fd, .ready = App.onDaemon },
        .{ .fd = &app.wake_fd, .ready = App.onWake },
        .{ .fd = &app.anim_fd, .ready = App.onAnim },
        .{ .fd = &app.clear_fd, .ready = App.onClear },
    };
    return switch (app.display.run(&watches)) {
        .stopped => 1,
        .finished => blk: {
            log.err("the compositor ended the lock", .{});
            break :blk 1;
        },
        .disconnected => 2,
    };
}

test {
    _ = @import("proto.zig");
    _ = @import("greeter/users.zig");
    _ = @import("greeter/panel.zig");
}

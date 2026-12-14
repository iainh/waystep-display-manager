//! Session workers: child processes of the daemon, still root, that each
//! hold one PAM handle from start to end, as greetd's and GDM's do.
//!
//! A greeter worker opens a greeter-class session for the greeter user
//! and runs the login screen's compositor in it. A login worker
//! authenticates one user, asking the greeter (through the daemon) for
//! each answer PAM wants, renders the user's desktop background as that
//! user for the greeter to fade to, then opens a user session and runs
//! the chosen desktop through the user's login shell.
//!
//! Each worker stays until its session's program exits, then closes the
//! session and exits itself; the daemon then shows the login screen
//! again.

const std = @import("std");
const c = @import("c");
const proto = @import("../proto.zig");
const preview = @import("preview.zig");

const log = std.log.scoped(.session);

/// What a session worker runs, and as what kind of session.
pub const Run = struct {
    vt: u8,
    class: [:0]const u8,
    /// XDG_SESSION_DESKTOP, and XDG_CURRENT_DESKTOP.
    desktop: []const u8 = "",
    desktop_names: []const u8 = "",
    /// The shell command line to run.
    command: []const u8,
    /// Run `command` with the user's login shell, which reads their
    /// profile, rather than /bin/sh.
    login_shell: bool,
    path: []const u8,
    /// Told `started` once the program runs; closed in the program.
    notify_fd: c_int = -1,
    /// Given to the program as WAYSTEP_DM_SOCKET: where the greeter
    /// reaches the daemon.
    socket_path: []const u8 = "",
};

// ---- the greeter's session ----

/// The greeter worker: opens the greeter user's session and runs the
/// compositor with the greeter in it until it exits or the daemon sends
/// SIGTERM. Returns the exit status.
pub fn greeter(user: [:0]const u8, run: Run) u8 {
    var conv: Conversation = .{ .sock = -1 };
    const h = start("waystep-greeter", user, &conv, run.vt) orelse return 1;
    var status: c_int = c.pam_acct_mgmt(h, 0);
    if (status != c.PAM_SUCCESS) {
        log.err("the greeter user {s} may not log in: {s}", .{ user, std.mem.span(c.pam_strerror(h, status)) });
        _ = c.pam_end(h, status);
        return 1;
    }
    status = runSession(h, run);
    _ = c.pam_end(h, status);
    return if (status == c.PAM_SUCCESS) 0 else 1;
}

// ---- a user's login ----

/// The login worker for `user`: talks to the greeter through `sock` until
/// the user is authenticated and asks for a session, then runs it. An
/// automatic login uses the waystep-dm-autologin PAM service and answers
/// no prompts. Returns the exit status.
pub fn login(io: std.Io, sock: c_int, user: [:0]const u8, vt: u8, path: []const u8, automatic: bool) u8 {
    var conv: Conversation = .{ .sock = if (automatic) -1 else sock };
    const h = start(if (automatic) "waystep-dm-autologin" else "waystep-dm", user, &conv, vt) orelse {
        _ = proto.send(sock, .failure, "Cannot check passwords.");
        return 1;
    };
    var status = c.pam_authenticate(h, 0);
    if (status == c.PAM_SUCCESS) {
        status = c.pam_acct_mgmt(h, 0);
        if (status == c.PAM_NEW_AUTHTOK_REQD) {
            _ = proto.send(sock, .info, "Your password has expired. Choose a new one.");
            status = c.pam_chauthtok(h, c.PAM_CHANGE_EXPIRED_AUTHTOK);
        }
    }
    if (status != c.PAM_SUCCESS) {
        if (!conv.cancelled) _ = proto.send(sock, .failure, failureText(h, status));
        _ = c.pam_end(h, status);
        return 1;
    }
    // A PAM module may have changed who logs in.
    const pw = pamUser(h) orelse {
        _ = proto.send(sock, .failure, "Unknown user.");
        _ = c.pam_end(h, c.PAM_USER_UNKNOWN);
        return 1;
    };
    if (!proto.send(sock, .success, "")) {
        _ = c.pam_end(h, c.PAM_ABORT);
        return 1;
    }

    // Wait for the greeter to choose a session.
    var buf: [proto.max_len]u8 = undefined;
    while (true) {
        const m = switch (proto.recv(sock, &buf)) {
            .message => |m| m,
            else => break,
        };
        if (m.fd >= 0) _ = c.close(m.fd);
        switch (m.kind) {
            .start => {
                var areas: [proto.max_areas]proto.Area = undefined;
                const s = proto.decodeStart(m.payload, &areas) orelse continue;
                sendPreview(io, sock, pw, s.areas);
            },
            .go => {
                const g = proto.decodeGo(m.payload) orelse break;
                status = runSession(h, .{
                    .vt = g.vt,
                    .class = "user",
                    .desktop = g.session,
                    .desktop_names = g.desktop_names,
                    .command = g.exec,
                    .login_shell = true,
                    .path = path,
                    .notify_fd = sock,
                });
                _ = c.pam_end(h, status);
                return if (status == c.PAM_SUCCESS) 0 else 1;
            },
            else => break,
        }
    }
    _ = c.pam_end(h, c.PAM_ABORT);
    return 1;
}

fn failureText(h: *c.pam_handle_t, status: c_int) []const u8 {
    return switch (status) {
        c.PAM_AUTH_ERR, c.PAM_USER_UNKNOWN, c.PAM_MAXTRIES => "Wrong password.",
        c.PAM_ACCT_EXPIRED => "This account has expired.",
        c.PAM_PERM_DENIED => "This account may not log in now.",
        c.PAM_CONV_ERR => "Login was cancelled.",
        else => std.mem.span(c.pam_strerror(h, status)),
    };
}

fn pamUser(h: *c.pam_handle_t) ?*c.struct_passwd {
    var item: ?*const anyopaque = null;
    if (c.pam_get_item(h, c.PAM_USER, &item) != c.PAM_SUCCESS) return null;
    const name: [*:0]const u8 = @ptrCast(item orelse return null);
    return c.getpwnam(name);
}

/// Renders the user's desktop background as the user, in a child that
/// writes it to `sock` itself; a child that fails or takes over eight
/// seconds leaves the greeter a preview without a picture.
fn sendPreview(io: std.Io, sock: c_int, pw: *c.struct_passwd, areas: []const proto.Area) void {
    const pid = c.fork();
    if (pid == 0) {
        resetSignals();
        _ = c.alarm(8);
        if (!becomeUser(pw)) c._exit(1);
        c._exit(if (preview.render(io, sock, pw, areas)) 0 else 1);
    }
    var st: c_int = 0;
    if (pid > 0) {
        while (c.waitpid(pid, &st, 0) < 0 and std.c._errno().* == c.EINTR) {}
    }
    if (pid < 0 or !(c.WIFEXITED(st) and c.WEXITSTATUS(st) == 0)) _ = proto.send(sock, .preview, "");
}

// ---- PAM ----

/// Asks the greeter for PAM's answers through the daemon. Without a
/// socket (the greeter's own session) nothing can be answered.
const Conversation = struct {
    sock: c_int,
    cancelled: bool = false,

    fn converse(num_msg: c_int, msg: [*c][*c]const c.struct_pam_message, resp: [*c][*c]c.struct_pam_response, data: ?*anyopaque) callconv(.c) c_int {
        const conv: *Conversation = @ptrCast(@alignCast(data));
        if (num_msg <= 0 or num_msg > c.PAM_MAX_NUM_MSG) return c.PAM_CONV_ERR;
        const n: usize = @intCast(num_msg);
        const replies: [*c]c.struct_pam_response = @ptrCast(@alignCast(c.calloc(n, @sizeOf(c.struct_pam_response)) orelse return c.PAM_BUF_ERR));
        for (0..n) |i| {
            const m = msg[i];
            const text: []const u8 = if (m.*.msg != null) std.mem.span(m.*.msg) else "";
            const shown = text[0..@min(text.len, proto.max_len - 1)];
            const ok = switch (m.*.msg_style) {
                c.PAM_PROMPT_ECHO_OFF, c.PAM_PROMPT_ECHO_ON => blk: {
                    const kind: proto.Kind = if (m.*.msg_style == c.PAM_PROMPT_ECHO_OFF) .prompt_secret else .prompt_visible;
                    replies[i].resp = conv.ask(kind, shown) orelse break :blk false;
                    break :blk true;
                },
                c.PAM_TEXT_INFO => conv.sock < 0 or proto.send(conv.sock, .info, shown),
                c.PAM_ERROR_MSG => conv.sock < 0 or proto.send(conv.sock, .err, shown),
                else => false,
            };
            if (!ok) {
                freeReplies(replies, n);
                return c.PAM_CONV_ERR;
            }
        }
        resp.* = replies;
        return c.PAM_SUCCESS;
    }

    /// Sends a prompt and waits for its answer, which it copies for PAM
    /// (PAM clears and frees it). Null when the greeter cancels or goes.
    fn ask(conv: *Conversation, kind: proto.Kind, prompt: []const u8) ?[*:0]u8 {
        if (conv.sock < 0 or !proto.send(conv.sock, kind, prompt)) return null;
        var buf: [proto.max_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        while (true) {
            const m = switch (proto.recv(conv.sock, &buf)) {
                .message => |m| m,
                else => {
                    conv.cancelled = true;
                    return null;
                },
            };
            if (m.fd >= 0) _ = c.close(m.fd);
            switch (m.kind) {
                .answer => {
                    if (std.mem.indexOfScalar(u8, m.payload, 0) != null) return null;
                    const p: [*]u8 = @ptrCast(c.malloc(m.payload.len + 1) orelse return null);
                    @memcpy(p[0..m.payload.len], m.payload);
                    p[m.payload.len] = 0;
                    return @ptrCast(p);
                },
                .cancel => {
                    conv.cancelled = true;
                    return null;
                },
                else => {},
            }
        }
    }

    fn freeReplies(replies: [*c]c.struct_pam_response, n: usize) void {
        for (0..n) |i| if (replies[i].resp) |r| {
            const s = std.mem.span(r);
            std.crypto.secureZero(u8, s);
            c.free(r);
        };
        c.free(replies);
    }
};

fn start(service: [:0]const u8, user: [:0]const u8, conv: *Conversation, vt: u8) ?*c.pam_handle_t {
    const pam_conv: c.struct_pam_conv = .{ .conv = Conversation.converse, .appdata_ptr = conv };
    var h: ?*c.pam_handle_t = null;
    const status = c.pam_start(service, user, &pam_conv, &h);
    if (status != c.PAM_SUCCESS or h == null) {
        log.err("pam_start {s} failed", .{service});
        return null;
    }
    var tty: [16]u8 = undefined;
    const t = std.fmt.bufPrintSentinel(&tty, "/dev/tty{d}", .{vt}, 0) catch unreachable;
    _ = c.pam_set_item(h, c.PAM_TTY, t.ptr);
    return h;
}

/// Opens the session, runs its program until it exits, then closes the
/// session. SIGTERM ends the program first.
fn runSession(h: *c.pam_handle_t, run: Run) c_int {
    const pw = pamUser(h) orelse return c.PAM_USER_UNKNOWN;
    var buf: [256]u8 = undefined;
    const vars = [_]struct { []const u8, []const u8 }{
        .{ "XDG_SESSION_TYPE", "wayland" },
        .{ "XDG_SESSION_CLASS", run.class },
        .{ "XDG_SEAT", "seat0" },
        .{ "XDG_VTNR", std.fmt.bufPrint(&buf, "{d}", .{run.vt}) catch unreachable },
        .{ "XDG_SESSION_DESKTOP", run.desktop },
    };
    for (vars) |v| {
        if (v[1].len == 0) continue;
        var kv: [512]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&kv, "{s}={s}", .{ v[0], v[1] }, 0) catch continue;
        _ = c.pam_putenv(h, z.ptr);
    }
    var status = c.pam_setcred(h, c.PAM_ESTABLISH_CRED);
    if (status != c.PAM_SUCCESS) return status;
    status = c.pam_open_session(h, 0);
    if (status != c.PAM_SUCCESS) {
        log.err("cannot open a session for {s}: {s}", .{ pw.*.pw_name, std.mem.span(c.pam_strerror(h, status)) });
        _ = c.pam_setcred(h, c.PAM_DELETE_CRED);
        return status;
    }

    // SIGTERM and the child's end arrive through sigwaitinfo.
    var mask: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    _ = c.sigaddset(&mask, c.SIGTERM);
    _ = c.sigaddset(&mask, c.SIGCHLD);
    _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);

    const env = environment(h, pw, run) catch null;
    const pid = c.fork();
    if (pid == 0) {
        resetSignals();
        exec(pw, run, env orelse c._exit(1));
    }
    if (pid > 0) {
        if (run.notify_fd >= 0) _ = proto.send(run.notify_fd, .started, "");
        var killed = false;
        while (true) {
            var info: c.siginfo_t = undefined;
            const sig = c.sigwaitinfo(&mask, &info);
            if (sig == c.SIGTERM and !killed) {
                // The session's program leads its own process group.
                _ = c.kill(-pid, c.SIGTERM);
                killed = true;
            }
            var st: c_int = 0;
            const r = c.waitpid(pid, &st, c.WNOHANG);
            if (r == pid) break;
        }
    } else log.err("cannot fork the session", .{});

    status = c.pam_close_session(h, 0);
    _ = c.pam_setcred(h, c.PAM_DELETE_CRED);
    return status;
}

/// The session's environment: PAM's (XDG_RUNTIME_DIR, XDG_SESSION_ID,
/// the system's profile), then who the user is and what the session is.
fn environment(h: *c.pam_handle_t, pw: *c.struct_passwd, run: Run) ![:null]?[*:0]const u8 {
    const gpa = std.heap.c_allocator;
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    const has = struct {
        fn f(l: []const ?[*:0]const u8, name: []const u8) bool {
            for (l) |e| {
                const s = std.mem.span(e.?);
                if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) return true;
            }
            return false;
        }
    }.f;
    const add = struct {
        fn f(l: *std.ArrayList(?[*:0]const u8), name: []const u8, value: []const u8) !void {
            if (has(l.items, name)) return;
            try l.append(gpa, (try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ name, value }, 0)).ptr);
        }
    }.f;
    // Ours first, so PAM's cannot change who the user is.
    try add(&list, "HOME", std.mem.span(pw.pw_dir));
    try add(&list, "USER", std.mem.span(pw.pw_name));
    try add(&list, "LOGNAME", std.mem.span(pw.pw_name));
    try add(&list, "SHELL", std.mem.span(pw.pw_shell));
    if (run.desktop_names.len > 0) try add(&list, "XDG_CURRENT_DESKTOP", run.desktop_names);
    if (run.socket_path.len > 0) try add(&list, "WAYSTEP_DM_SOCKET", run.socket_path);
    if (c.pam_getenvlist(h)) |pam_env| {
        var i: usize = 0;
        while (pam_env[i]) |e| : (i += 1) {
            const s = std.mem.span(e);
            const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
            if (!has(list.items, s[0..eq])) try list.append(gpa, e);
        }
    }
    try add(&list, "PATH", run.path);
    try add(&list, "XDG_SESSION_TYPE", "wayland");
    return list.toOwnedSliceSentinel(gpa, null);
}

/// In the session's child: its own session on the VT, the user's
/// identity, then the program. Never returns.
fn exec(pw: *c.struct_passwd, run: Run, env: [:null]?[*:0]const u8) noreturn {
    _ = c.setsid();
    var tty: [16]u8 = undefined;
    const t = std.fmt.bufPrintSentinel(&tty, "/dev/tty{d}", .{run.vt}, 0) catch unreachable;
    const fd = c.open(t.ptr, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
    if (fd >= 0) {
        _ = c.ioctl(fd, c.TIOCSCTTY, @as(c_int, 0));
        _ = c.dup2(fd, 0);
    }
    if (!becomeUser(pw)) c._exit(1);
    // The session gets nothing from the daemon.
    if (run.notify_fd >= 0) _ = c.close(run.notify_fd);
    const sh: [*:0]const u8 = if (run.login_shell and pw.pw_shell != null and pw.pw_shell[0] == '/') pw.pw_shell else "/bin/sh";
    // A login shell is named with a leading '-', as login(1) names it.
    var arg0: [256]u8 = undefined;
    const base = std.fs.path.basename(std.mem.span(sh));
    const name = (if (run.login_shell)
        std.fmt.bufPrintSentinel(&arg0, "-{s}", .{base}, 0)
    else
        std.fmt.bufPrintSentinel(&arg0, "{s}", .{base}, 0)) catch c._exit(1);
    const cmd = std.fmt.allocPrintSentinel(std.heap.c_allocator, "exec {s}", .{run.command}, 0) catch c._exit(1);
    const argv = [_:null]?[*:0]const u8{ name.ptr, "-c", cmd.ptr };
    _ = c.execve(sh, @ptrCast(&argv), @ptrCast(env.ptr));
    log.err("cannot run {s}: errno {d}", .{ sh, std.c._errno().* });
    c._exit(127);
}

/// Takes on `pw`'s user and groups for good, and goes to their home.
pub fn becomeUser(pw: *c.struct_passwd) bool {
    if (c.initgroups(pw.pw_name, pw.pw_gid) != 0) return false;
    if (c.setgid(pw.pw_gid) != 0) return false;
    if (c.setuid(pw.pw_uid) != 0) return false;
    // Root cannot be regained.
    if (pw.pw_uid != 0 and c.setuid(0) == 0) return false;
    if (c.chdir(pw.pw_dir) != 0) _ = c.chdir("/");
    return true;
}

/// A child starts with no signals blocked and none ignored.
pub fn resetSignals() void {
    var none: c.sigset_t = undefined;
    _ = c.sigemptyset(&none);
    _ = c.sigprocmask(c.SIG_SETMASK, &none, null);
    for ([_]c_int{ c.SIGPIPE, c.SIGTERM, c.SIGCHLD, c.SIGINT, c.SIGHUP, c.SIGALRM }) |s|
        c.wdm_signal_default(s);
}

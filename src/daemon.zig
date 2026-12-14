//! waystep-dm: WayStep's display manager. It runs as root, shows the
//! login screen (waystep-greeter in a locked WayStep) on one virtual
//! terminal as an unprivileged user, and starts the session a user logs
//! in to on the same terminal.
//!
//! The daemon itself never runs PAM: each login has a worker process (see
//! daemon/session.zig) that holds the PAM handle and later the session.
//! The daemon passes messages between the greeter and the worker, checks
//! what the greeter asks for, and owns the order of the switch:
//!
//!   1. The worker says the user is authenticated.
//!   2. The greeter names a session and its outputs; the worker draws the
//!      user's desktop background as that user, and the greeter fades to
//!      it.
//!   3. The greeter says it is ready; the daemon stops the greeter's
//!      compositor, which leaves its last frame on screen, and waits for
//!      its session to close.
//!   4. The worker opens the user's session and starts the desktop, which
//!      draws the same background and fades its windows in.
//!
//! An automatic login (`autologin_user`) skips the greeter: once the
//! worker has authenticated the user, without asking anything, the daemon
//! goes straight to step 4. It happens on the first start after boot
//! only, so logging out shows the login screen.
//!
//! At boot the daemon takes the screen over from Plymouth: Plymouth stops
//! drawing and lets go of the display, keeping its last frame, until the
//! login screen connects or the session starts; then it quits without
//! clearing the screen.
//!
//! When a session ends, or the greeter or its compositor fails, the login
//! screen starts again, more slowly each time it fails quickly.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const proto = @import("proto.zig");
const config = @import("config.zig");
const sessions = @import("sessions.zig");
const session = @import("daemon/session.zig");

const log = std.log.scoped(.waystep_dm);
const gpa = std.heap.c_allocator;

/// Where the greeter connects. Only the greeter's user may connect.
const run_dir = "/run/waystep-dm";
const socket_path = run_dir ++ "/greeter.sock";
/// Made by the first automatic login. /run is empty at boot, so a daemon
/// that restarts does not log anyone in again.
const autologin_marker = run_dir ++ "/autologin";

const Phase = enum {
    /// Nobody is logging in.
    idle,
    /// A worker is checking a user.
    authenticating,
    authenticated,
    /// The worker is drawing the user's background for the greeter.
    previewing,
    /// The greeter faded to the preview; its compositor is stopping.
    switching,
    /// The worker was told to start the session.
    starting,
    /// The user's session runs.
    running,
};

const Daemon = struct {
    io: std.Io,
    cfg: config.Config,
    greeter_uid: c.uid_t,
    greeter_gid: c.gid_t,

    signal_fd: c_int,
    listen_fd: c_int,
    /// Starts the greeter again after a delay.
    restart_fd: c_int,

    /// The greeter worker (its compositor's session), and the greeter's
    /// connection.
    greeter_pid: c.pid_t = -1,
    greeter_since: i64 = 0,
    quick_failures: u32 = 0,
    conn: c_int = -1,

    login_pid: c.pid_t = -1,
    login_sock: c_int = -1,
    phase: Phase = .idle,
    /// The login is the automatic one, which no greeter shows.
    automatic: bool = false,
    /// Plymouth's splash is on screen, waiting to quit.
    splash: bool = false,
    /// The session chosen, looked up again here.
    chosen: ?sessions.Session = null,
    chosen_arena: std.heap.ArenaAllocator,

    /// Shown by the next greeter, such as why the last session ended.
    notice: ?[]const u8 = null,
    stopping: bool = false,

    fn run(d: *Daemon) void {
        d.takeSplash();
        if (!d.startAutologin()) d.startGreeter();
        while (!d.stopping or d.greeter_pid > 0 or d.login_pid > 0) {
            var fds = [_]c.struct_pollfd{
                .{ .fd = d.signal_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = d.listen_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = d.conn, .events = c.POLLIN, .revents = 0 },
                .{ .fd = d.login_sock, .events = c.POLLIN, .revents = 0 },
                .{ .fd = d.restart_fd, .events = c.POLLIN, .revents = 0 },
            };
            if (c.poll(&fds, fds.len, -1) < 0) {
                if (errno() == c.EINTR) continue;
                log.err("poll failed: errno {d}", .{errno()});
                return;
            }
            const ready = c.POLLIN | c.POLLHUP | c.POLLERR;
            if (fds[0].revents & ready != 0) d.onSignal();
            if (fds[1].revents & ready != 0) d.onConnect();
            if (fds[2].revents & ready != 0 and d.conn == fds[2].fd) d.onGreeter();
            if (fds[3].revents & ready != 0 and d.login_sock == fds[3].fd) d.onWorker();
            if (fds[4].revents & ready != 0) {
                var n: u64 = 0;
                _ = c.read(d.restart_fd, &n, 8);
                d.startGreeter();
            }
        }
    }

    // ---- Plymouth and the automatic login ----

    /// Takes the display from a running Plymouth, which keeps its last
    /// frame on screen until `releaseSplash`.
    fn takeSplash(d: *Daemon) void {
        if (!plymouth("--ping", null)) return;
        if (plymouth("deactivate", null)) {
            d.splash = true;
        } else {
            log.warn("Plymouth did not let go of the display; stopping it", .{});
            _ = plymouth("quit", null);
        }
    }

    /// Quits Plymouth, leaving its frame until the compositor draws.
    fn releaseSplash(d: *Daemon) void {
        if (!d.splash) return;
        d.splash = false;
        _ = plymouth("quit", "--retain-splash");
    }

    /// Logs `autologin_user` in without asking for a password, on the
    /// first start after boot only; false when it does not.
    fn startAutologin(d: *Daemon) bool {
        const name = d.cfg.autologin_user;
        if (name.len == 0) return false;
        const fd = c.open(autologin_marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return false;
        _ = c.close(fd);
        const user = gpa.dupeSentinel(u8, name, 0) catch return false;
        defer gpa.free(user);
        const pw = if (validUser(name)) c.getpwnam(user.ptr) else null;
        if (pw == null) {
            log.err("cannot log {s} in automatically: there is no such user", .{name});
            return false;
        }
        if (pw.?.*.pw_uid == 0) {
            log.err("root is never logged in automatically", .{});
            return false;
        }
        _ = d.chosen_arena.reset(.free_all);
        d.chosen = sessions.find(d.chosen_arena.allocator(), d.io, d.cfg.default_session, d.cfg.path) orelse {
            log.err("cannot log {s} in automatically: the session {s} is not installed", .{ name, d.cfg.default_session });
            return false;
        };
        activateVt(d.cfg.vt);
        d.startLogin(name, true);
        if (d.login_pid < 0) return false;
        log.info("logging {s} in automatically", .{name});
        return true;
    }

    // ---- the greeter ----

    fn startGreeter(d: *Daemon) void {
        if (d.stopping or d.greeter_pid > 0) return;
        activateVt(d.cfg.vt);
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(gpa);
        // compositor -s 'exec GREETER', the greeter's path quoted for sh.
        cmd.appendSlice(gpa, d.cfg.compositor) catch return;
        cmd.appendSlice(gpa, " -s 'exec ") catch return;
        for (d.cfg.greeter) |ch| {
            if (ch == '\'') cmd.appendSlice(gpa, "'\\''") catch return else cmd.append(gpa, ch) catch return;
        }
        cmd.append(gpa, '\'') catch return;
        const user = gpa.dupeSentinel(u8, d.cfg.greeter_user, 0) catch return;
        defer gpa.free(user);
        const pid = spawn(-1) orelse return;
        if (pid == 0) std.process.exit(session.greeter(user, .{
            .vt = d.cfg.vt,
            .class = "greeter",
            .command = cmd.items,
            .login_shell = false,
            .path = d.cfg.path,
            .socket_path = socket_path,
        }));
        d.greeter_pid = pid;
        d.greeter_since = now();
        log.info("login screen started", .{});
    }

    /// Stops the greeter's compositor; `onChild` hears when its session
    /// has closed.
    fn stopGreeter(d: *Daemon) void {
        if (d.greeter_pid > 0) _ = c.kill(d.greeter_pid, c.SIGTERM);
    }

    /// The greeter's session ended without a switch: start it again, after
    /// a delay that doubles each time it lasted under ten seconds.
    fn greeterFailed(d: *Daemon) void {
        d.releaseSplash();
        if (now() - d.greeter_since < 10) d.quick_failures += 1 else d.quick_failures = 0;
        if (d.quick_failures == 0) return d.startGreeter();
        const delay: i64 = @min(@as(i64, 1) << @intCast(@min(d.quick_failures, 6)), 60);
        log.warn("the login screen ended; starting it again in {d} s", .{delay});
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = delay;
        _ = c.timerfd_settime(d.restart_fd, 0, &spec, null);
    }

    fn onConnect(d: *Daemon) void {
        const fd = std.c.accept4(d.listen_fd, null, null, c.SOCK_CLOEXEC);
        if (fd < 0) return;
        var cred: c.struct_ucred = undefined;
        var len: c.socklen_t = @sizeOf(c.struct_ucred);
        const ok = c.getsockopt(fd, c.SOL_SOCKET, c.SO_PEERCRED, &cred, &len) == 0 and cred.uid == d.greeter_uid;
        // Only while a login screen runs: a process the greeter's user
        // left behind cannot reach a user's session.
        if (!ok or d.conn >= 0 or !d.greeterShowing()) {
            if (!ok) log.warn("refused a connection from uid {d}", .{cred.uid});
            _ = c.close(fd);
            return;
        }
        d.conn = fd;
        d.releaseSplash();
        if (d.notice) |n| _ = proto.send(fd, .notice, n);
        d.notice = null;
    }

    fn onGreeter(d: *Daemon) void {
        var buf: [proto.max_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const m = switch (proto.recv(d.conn, &buf)) {
            .message => |m| m,
            .again => return,
            .closed => return d.greeterGone(),
        };
        if (m.fd >= 0) _ = c.close(m.fd);
        switch (m.kind) {
            .login => if (d.phase == .idle or d.phase == .authenticating or d.phase == .authenticated) {
                d.endLogin();
                if (!validUser(m.payload)) {
                    _ = proto.send(d.conn, .failure, "Wrong password.");
                    return;
                }
                d.startLogin(m.payload, false);
            },
            .answer => if (d.phase == .authenticating) {
                _ = proto.send(d.login_sock, .answer, m.payload);
            },
            .cancel => if (d.phase == .authenticating or d.phase == .authenticated) d.endLogin(),
            .start => if (d.phase == .authenticated) {
                var areas: [proto.max_areas]proto.Area = undefined;
                const s = proto.decodeStart(m.payload, &areas) orelse return;
                _ = d.chosen_arena.reset(.free_all);
                d.chosen = sessions.find(d.chosen_arena.allocator(), d.io, s.session, d.cfg.path) orelse {
                    _ = proto.send(d.conn, .err, "That session is not installed.");
                    return;
                };
                d.phase = .previewing;
                _ = proto.send(d.login_sock, .start, m.payload);
            },
            .ready => if (d.phase == .previewing) {
                d.phase = .switching;
                log.info("switching to {s}'s session", .{d.chosen.?.id});
                d.stopGreeter();
            },
            .power => if (m.payload.len == 1 and d.greeterShowing()) {
                power(@enumFromInt(m.payload[0]));
            },
            else => {},
        }
    }

    /// Whether the login screen is up: its session runs and no user's
    /// session is starting or running.
    fn greeterShowing(d: *const Daemon) bool {
        return d.greeter_pid > 0 and switch (d.phase) {
            .switching, .starting, .running => false,
            else => true,
        };
    }

    /// The greeter closed its connection. Unless it is handing over to a
    /// session, it failed: its compositor is stopped and started again.
    fn greeterGone(d: *Daemon) void {
        _ = c.close(d.conn);
        d.conn = -1;
        if (d.phase == .switching) return;
        d.endLogin();
        d.stopGreeter();
    }

    // ---- the login worker ----

    fn startLogin(d: *Daemon, name: []const u8, automatic: bool) void {
        var sv: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0, &sv) != 0) return;
        const user = gpa.dupeSentinel(u8, name, 0) catch return;
        defer gpa.free(user);
        const pid = spawn(sv[1]) orelse {
            _ = c.close(sv[0]);
            _ = c.close(sv[1]);
            return;
        };
        if (pid == 0) std.process.exit(session.login(d.io, 3, user, d.cfg.vt, d.cfg.path, automatic));
        _ = c.close(sv[1]);
        d.automatic = automatic;
        d.login_pid = pid;
        d.login_sock = sv[0];
        d.phase = .authenticating;
    }

    /// Abandons a login that has no session yet.
    fn endLogin(d: *Daemon) void {
        switch (d.phase) {
            .switching, .starting, .running => return,
            else => {},
        }
        if (d.login_pid > 0) _ = c.kill(d.login_pid, c.SIGKILL);
        d.closeWorker();
        d.phase = .idle;
    }

    fn closeWorker(d: *Daemon) void {
        if (d.login_sock >= 0) _ = c.close(d.login_sock);
        d.login_sock = -1;
    }

    fn onWorker(d: *Daemon) void {
        var buf: [proto.max_len]u8 = undefined;
        const m = switch (proto.recv(d.login_sock, &buf)) {
            .message => |m| m,
            .again => return,
            .closed => return d.closeWorker(),
        };
        defer if (m.fd >= 0) {
            _ = c.close(m.fd);
        };
        switch (m.kind) {
            .prompt_secret, .prompt_visible, .info, .err => if (d.phase == .authenticating) {
                _ = proto.send(d.conn, m.kind, m.payload);
            },
            .success => if (d.phase == .authenticating) {
                d.phase = .authenticated;
                if (d.automatic) d.go() else _ = proto.send(d.conn, .success, "");
            },
            .failure => if (d.phase == .authenticating) {
                d.phase = .idle;
                if (d.automatic) {
                    log.err("the automatic login failed: {s}", .{m.payload});
                    d.notice = "Automatic login failed.";
                }
                _ = proto.send(d.conn, .failure, m.payload);
            },
            .preview => if (d.phase == .previewing) {
                _ = proto.sendFd(d.conn, .preview, m.payload, m.fd);
            },
            .started => if (d.phase == .starting) {
                d.phase = .running;
                d.quick_failures = 0;
                d.releaseSplash();
            },
            else => {},
        }
    }

    // ---- children and signals ----

    fn onSignal(d: *Daemon) void {
        var info: c.struct_signalfd_siginfo = undefined;
        while (c.read(d.signal_fd, &info, @sizeOf(c.struct_signalfd_siginfo)) == @sizeOf(c.struct_signalfd_siginfo)) {
            if (info.ssi_signo == c.SIGCHLD) {
                d.reap();
            } else if (!d.stopping) {
                log.info("stopping", .{});
                d.stopping = true;
                d.releaseSplash();
                if (d.greeter_pid > 0) _ = c.kill(d.greeter_pid, c.SIGTERM);
                if (d.login_pid > 0) _ = c.kill(d.login_pid, c.SIGTERM);
            }
        }
    }

    fn reap(d: *Daemon) void {
        while (true) {
            var st: c_int = 0;
            const pid = c.waitpid(-1, &st, c.WNOHANG);
            if (pid <= 0) return;
            if (pid == d.greeter_pid) {
                d.greeter_pid = -1;
                if (d.conn >= 0) {
                    _ = c.close(d.conn);
                    d.conn = -1;
                }
                if (d.phase == .switching and d.login_pid > 0) {
                    d.go();
                } else {
                    d.endLogin();
                    d.greeterFailed();
                }
            } else if (pid == d.login_pid) {
                d.login_pid = -1;
                d.closeWorker();
                const was = d.phase;
                d.phase = .idle;
                switch (was) {
                    .running => log.info("the session ended", .{}),
                    .switching, .starting => {
                        log.err("the session could not start", .{});
                        d.notice = "The session could not start.";
                    },
                    .authenticating, .authenticated, .previewing => {
                        // It went without saying why.
                        if (d.conn >= 0) _ = proto.send(d.conn, .failure, "Login failed.");
                    },
                    .idle => {},
                }
                if (d.greeter_pid < 0) d.startGreeter();
            }
        }
    }

    /// The greeter's session has closed, or an automatic login is
    /// authenticated: the worker opens the user's session.
    fn go(d: *Daemon) void {
        const s = d.chosen.?;
        var buf: [proto.max_len]u8 = undefined;
        const msg = proto.encodeGo(&buf, .{ .vt = d.cfg.vt, .session = s.id, .exec = s.exec, .desktop_names = s.desktop_names }) orelse {
            _ = c.kill(d.login_pid, c.SIGKILL);
            return;
        };
        d.phase = .starting;
        if (!proto.send(d.login_sock, .go, msg)) _ = c.kill(d.login_pid, c.SIGKILL);
    }
};

/// Forks a child of the daemon that keeps only `keep` (as descriptor 3)
/// and standard input and output; null when it cannot. Returns 0 in the
/// child.
fn spawn(keep: c_int) ?c.pid_t {
    const pid = c.fork();
    if (pid < 0) {
        log.err("cannot fork: errno {d}", .{errno()});
        return null;
    }
    if (pid == 0) {
        session.resetSignals();
        if (keep >= 0) {
            if (keep != 3 and c.dup2(keep, 3) != 3) c._exit(1);
            _ = c.close_range(4, std.math.maxInt(c_uint), 0);
        } else _ = c.close_range(3, std.math.maxInt(c_uint), 0);
    }
    return pid;
}

fn validUser(name: []const u8) bool {
    if (name.len == 0 or name.len > 256 or name[0] == '-') return false;
    for (name) |ch| if (ch < 0x20 or ch == 0x7f or ch == '/' or ch == ':') return false;
    return true;
}

fn power(p: proto.Power) void {
    const verb: [*:0]const u8 = switch (p) {
        .poweroff => "poweroff",
        .reboot => "reboot",
        .@"suspend" => "suspend",
        _ => return,
    };
    log.info("{s}", .{verb});
    const pid = spawn(-1) orelse return;
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "systemctl", verb };
        _ = c.execvp("systemctl", @ptrCast(&argv));
        c._exit(127);
    }
}

/// Runs `plymouth VERB [FLAG]` and waits for it; whether it succeeded.
/// False when Plymouth is not installed.
fn plymouth(verb: [*:0]const u8, flag: ?[*:0]const u8) bool {
    const pid = spawn(-1) orelse return false;
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "plymouth", verb, flag };
        _ = c.execvp("plymouth", @ptrCast(&argv));
        c._exit(127);
    }
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0) if (errno() != c.EINTR) return false;
    return c.WIFEXITED(st) and c.WEXITSTATUS(st) == 0;
}

/// Shows virtual terminal `vt`.
fn activateVt(vt: u8) void {
    var buf: [16]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/dev/tty{d}", .{vt}, 0) catch unreachable;
    const fd = c.open(path.ptr, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
    if (fd < 0) return log.warn("cannot open {s}", .{path});
    defer _ = c.close(fd);
    _ = c.ioctl(fd, c.VT_ACTIVATE, @as(c_int, vt));
    _ = c.ioctl(fd, c.VT_WAITACTIVE, @as(c_int, vt));
}

fn now() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return ts.tv_sec;
}

fn errno() c_int {
    return std.c._errno().*;
}

/// The greeter's socket, which only the greeter's user and root reach.
fn listen(gid: c.gid_t) !c_int {
    _ = c.mkdir(run_dir, 0o711);
    var st: c.struct_stat = undefined;
    if (c.lstat(run_dir, &st) != 0 or st.st_uid != 0 or st.st_mode & c.S_IFMT != c.S_IFDIR) return error.BadRunDir;
    _ = c.chmod(run_dir, 0o711);
    _ = c.unlink(socket_path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    var addr = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    const old = c.umask(0o177);
    defer _ = c.umask(old);
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return error.BindFailed;
    if (c.chown(socket_path, 0, gid) != 0 or c.chmod(socket_path, 0o660) != 0) return error.BindFailed;
    if (c.listen(fd, 2) != 0) return error.ListenFailed;
    return fd;
}

fn usage(code: u8) u8 {
    std.debug.print(
        \\Usage: waystep-dm [-c FILE]
        \\
        \\WayStep's display manager. Runs as root, usually from
        \\waystep-dm.service.
        \\
        \\  -c, --config FILE  Read FILE instead of {s}.
        \\  -v, --version      Print the version.
        \\  -h, --help         Print this help.
        \\
    , .{config.default_path});
    return code;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var path: []const u8 = config.default_path;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const eql = std.mem.eql;
        if ((eql(u8, a, "-c") or eql(u8, a, "--config")) and i + 1 < args.len) {
            i += 1;
            path = args[i];
        } else if (eql(u8, a, "-v") or eql(u8, a, "--version")) {
            std.debug.print("waystep-dm {s}\n", .{build_options.version});
            return 0;
        } else if (eql(u8, a, "-h") or eql(u8, a, "--help")) {
            return usage(0);
        } else return usage(1);
    }
    if (c.getuid() != 0 or c.geteuid() != 0) {
        std.debug.print("waystep-dm: must run as root\n", .{});
        return 1;
    }
    return start(init.io, path) catch |e| {
        log.err("cannot start: {t}", .{e});
        return 1;
    };
}

fn start(io: std.Io, path: []const u8) !u8 {
    const cfg = try config.load(gpa, io, path);
    const user = try gpa.dupeSentinel(u8, cfg.greeter_user, 0);
    const pw = c.getpwnam(user.ptr) orelse {
        log.err("there is no user {s} to run the login screen as; create it (see README.md)", .{user});
        return error.NoGreeterUser;
    };
    if (pw.*.pw_uid == 0) return error.GreeterIsRoot;
    if (std.mem.indexOf(u8, cfg.compositor, "--locked") == null)
        log.warn("the compositor does not start --locked: the screen may show before the login screen", .{});

    var mask: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    for ([_]c_int{ c.SIGCHLD, c.SIGTERM, c.SIGINT, c.SIGHUP }) |s| _ = c.sigaddset(&mask, s);
    _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);
    c.wdm_signal_ignore(c.SIGPIPE);

    var d: Daemon = .{
        .io = io,
        .cfg = cfg,
        .greeter_uid = pw.*.pw_uid,
        .greeter_gid = pw.*.pw_gid,
        .signal_fd = c.signalfd(-1, &mask, c.SFD_CLOEXEC | c.SFD_NONBLOCK),
        .listen_fd = try listen(pw.*.pw_gid),
        .restart_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .chosen_arena = .init(gpa),
    };
    d.run();
    _ = c.unlink(socket_path);
    return 0;
}

test {
    _ = @import("proto.zig");
    _ = @import("config.zig");
    _ = @import("sessions.zig");
    _ = @import("password.zig");
}

test "user names that PAM or a path could misread are refused" {
    try std.testing.expect(validUser("iheggie"));
    try std.testing.expect(validUser("jean-luc.picard"));
    for ([_][]const u8{ "", "-root", "a/b", "a\nb", "a:b" }) |bad| try std.testing.expect(!validUser(bad));
}

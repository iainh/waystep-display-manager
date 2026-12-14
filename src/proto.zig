//! The messages between waystep-dm and its greeter, and between the
//! daemon and its session workers. Each is one datagram on a
//! SOCK_SEQPACKET socket: a kind byte, then its payload, `max_len` bytes
//! at most. Text is UTF-8 without a terminating zero. A preview carries
//! a file descriptor.
//!
//! A login runs like this:
//!
//!     greeter            daemon               worker (PAM)
//!     login NAME   ->    starts a worker
//!                        prompt_secret  <-    "Password: "
//!     prompt_secret <-
//!     answer       ->    answer         ->
//!                        success        <-    authenticated
//!     success      <-
//!     start ID AREAS ->  renders the user's background
//!     preview FD   <-
//!     (fades to it)
//!     ready        ->    go VT ID EXEC  ->    switches VT, opens the
//!                        started        <-    session, runs it
//!                        (stops the greeter)

const std = @import("std");
const c = @import("c");

pub const max_len = 4096;

pub const Kind = enum(u8) {
    // ---- greeter -> daemon ----
    /// A user name: begin authenticating it, abandoning any other.
    login = 1,
    /// The answer to the last prompt.
    answer = 2,
    /// Abandon the authentication.
    cancel = 3,
    /// Authenticated: start the session (`encodeStart`). The daemon
    /// answers with a preview.
    start = 4,
    /// The greeter shows the preview: switch to the session.
    ready = 5,
    /// One byte, a `Power`.
    power = 6,

    // ---- daemon or worker -> greeter ----
    /// PAM asks for something that is not shown as typed, such as a
    /// password; the text is its prompt.
    prompt_secret = 32,
    /// PAM asks for something shown as typed, such as a user name.
    prompt_visible = 33,
    /// A message from PAM to show.
    info = 34,
    err = 35,
    /// Authenticated, and the account may log in.
    success = 36,
    /// Authentication failed or the session could not start; the text
    /// says why. Begin again with `login`.
    failure = 37,
    /// The user's desktop background: u32 width and height, and an
    /// XRGB8888 file of that size (none when there is no preview).
    preview = 38,
    /// Shown when the greeter connects, such as why the last session
    /// ended.
    notice = 39,

    // ---- daemon <-> worker ----
    /// Start the session (`encodeGo`).
    go = 64,
    /// The session is open and its program running.
    started = 65,
    _,
};

pub const Power = enum(u8) { poweroff = 1, reboot = 2, @"suspend" = 3, _ };

pub const Message = struct {
    kind: Kind,
    payload: []u8,
    /// A file descriptor that came with it, else -1. The receiver owns
    /// it.
    fd: c_int = -1,
};

pub const Received = union(enum) {
    message: Message,
    /// The other end closed the socket, or sent something malformed.
    closed,
    /// Nothing to read yet (a non-blocking socket).
    again,
};

/// Sends one message. False when the other end is gone.
pub fn send(fd: c_int, kind: Kind, payload: []const u8) bool {
    return sendFd(fd, kind, payload, -1);
}

/// Sends one message with `pass` (when not -1) as its file descriptor.
pub fn sendFd(fd: c_int, kind: Kind, payload: []const u8, pass: c_int) bool {
    if (payload.len + 1 > max_len) return false;
    var head = [1]u8{@intFromEnum(kind)};
    var iov = [2]c.struct_iovec{
        .{ .iov_base = &head, .iov_len = 1 },
        .{ .iov_base = @constCast(payload.ptr), .iov_len = payload.len },
    };
    var control: Control = .{ .fd = pass };
    var msg = std.mem.zeroes(c.struct_msghdr);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 2;
    if (pass >= 0) {
        msg.msg_control = &control;
        msg.msg_controllen = @sizeOf(Control);
    }
    while (true) {
        const n = c.sendmsg(fd, &msg, c.MSG_NOSIGNAL);
        if (n >= 0) return @as(usize, @intCast(n)) == payload.len + 1;
        if (errno() != c.EINTR) return false;
    }
}

/// Receives one message into `buf`. A message that was cut short, or
/// came with anything but one file descriptor, closes the connection.
pub fn recv(fd: c_int, buf: *[max_len]u8) Received {
    var iov = [1]c.struct_iovec{.{ .iov_base = buf, .iov_len = buf.len }};
    var control: Control = .{ .fd = -1 };
    var msg = std.mem.zeroes(c.struct_msghdr);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = &control;
    msg.msg_controllen = @sizeOf(Control);
    const n = while (true) {
        const r = c.recvmsg(fd, &msg, c.MSG_CMSG_CLOEXEC);
        if (r >= 0) break r;
        const e = errno();
        if (e == c.EINTR) continue;
        if (e == c.EAGAIN or e == c.EWOULDBLOCK) return .again;
        return .closed;
    };
    var passed: c_int = -1;
    if (msg.msg_controllen >= Control.size and control.level == c.SOL_SOCKET and control.type == c.SCM_RIGHTS) {
        passed = control.fd;
    }
    if (n == 0 or msg.msg_flags & (c.MSG_TRUNC | c.MSG_CTRUNC) != 0 or (passed < 0 and msg.msg_controllen > 0)) {
        if (passed >= 0) _ = c.close(passed);
        return .closed;
    }
    const len: usize = @intCast(n);
    return .{ .message = .{ .kind = @enumFromInt(buf[0]), .payload = buf[1..len], .fd = passed } };
}

/// One SCM_RIGHTS control message holding one descriptor: struct cmsghdr
/// then the int, padded as CMSG_SPACE(sizeof(int)).
const Control = extern struct {
    len: usize = size,
    level: c_int = c.SOL_SOCKET,
    type: c_int = c.SCM_RIGHTS,
    fd: c_int,
    pad: c_int = 0,

    /// CMSG_LEN(sizeof(int)).
    const size = @offsetOf(Control, "fd") + @sizeOf(c_int);
};

fn errno() c_int {
    return std.c._errno().*;
}

// ---- payloads ----

/// An output's place in the layout, in logical pixels.
pub const Area = struct { x: i32, y: i32, w: i32, h: i32 };

/// The most outputs a start message describes.
pub const max_areas = 16;
/// The largest preview, each way, in logical pixels.
pub const max_preview_side = 16384;

/// `start`: the session's id, a zero, then the number of areas and each
/// area's x, y, width and height (i32, little-endian).
pub fn encodeStart(buf: []u8, session: []const u8, areas: []const Area) ?[]u8 {
    const n: usize = @min(areas.len, max_areas);
    const need = session.len + 2 + n * 16;
    if (need > buf.len or std.mem.indexOfScalar(u8, session, 0) != null) return null;
    @memcpy(buf[0..session.len], session);
    buf[session.len] = 0;
    buf[session.len + 1] = @intCast(n);
    var off = session.len + 2;
    for (areas[0..n]) |a| {
        inline for (.{ a.x, a.y, a.w, a.h }) |v| {
            std.mem.writeInt(i32, buf[off..][0..4], v, .little);
            off += 4;
        }
    }
    return buf[0..off];
}

pub const Start = struct { session: []const u8, areas: []const Area };

/// Reads a `start` payload; null when it is malformed or an area is
/// empty or larger than a preview may be.
pub fn decodeStart(payload: []const u8, areas: *[max_areas]Area) ?Start {
    const z = std.mem.indexOfScalar(u8, payload, 0) orelse return null;
    if (z + 1 >= payload.len) return null;
    const n = payload[z + 1];
    if (n > max_areas or payload.len != z + 2 + @as(usize, n) * 16) return null;
    var off = z + 2;
    for (areas[0..n]) |*a| {
        var v: [4]i32 = undefined;
        for (&v) |*x| {
            x.* = std.mem.readInt(i32, payload[off..][0..4], .little);
            off += 4;
        }
        a.* = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
        if (a.w <= 0 or a.h <= 0 or a.w > max_preview_side or a.h > max_preview_side) return null;
        if (@abs(a.x) > max_preview_side or @abs(a.y) > max_preview_side) return null;
    }
    return .{ .session = payload[0..z], .areas = areas[0..n] };
}

/// The rectangle around `areas`.
pub fn bounds(areas: []const Area) Area {
    var x0: i32 = std.math.maxInt(i32);
    var y0: i32 = std.math.maxInt(i32);
    var x1: i32 = std.math.minInt(i32);
    var y1: i32 = std.math.minInt(i32);
    for (areas) |a| {
        x0 = @min(x0, a.x);
        y0 = @min(y0, a.y);
        x1 = @max(x1, a.x + a.w);
        y1 = @max(y1, a.y + a.h);
    }
    if (areas.len == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// `go`: the VT, then the session's id, its command and its desktop
/// names, each ended by a zero.
pub const Go = struct { vt: u8, session: []const u8, exec: []const u8, desktop_names: []const u8 };

pub fn encodeGo(buf: []u8, g: Go) ?[]u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeByte(g.vt) catch return null;
    for ([_][]const u8{ g.session, g.exec, g.desktop_names }) |s| {
        if (std.mem.indexOfScalar(u8, s, 0) != null) return null;
        w.writeAll(s) catch return null;
        w.writeByte(0) catch return null;
    }
    return w.buffered();
}

pub fn decodeGo(payload: []const u8) ?Go {
    if (payload.len < 4 or payload[payload.len - 1] != 0) return null;
    var it = std.mem.splitScalar(u8, payload[1 .. payload.len - 1], 0);
    const session = it.next() orelse return null;
    const exec = it.next() orelse return null;
    const names = it.next() orelse return null;
    if (it.next() != null) return null;
    return .{ .vt = payload[0], .session = session, .exec = exec, .desktop_names = names };
}

test "a start message carries the session and the outputs, and rejects bad sizes" {
    var buf: [max_len]u8 = undefined;
    const areas = [_]Area{ .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .{ .x = 1920, .y = -200, .w = 1280, .h = 1024 } };
    const msg = encodeStart(&buf, "waystep", &areas).?;
    var out: [max_areas]Area = undefined;
    const s = decodeStart(msg, &out).?;
    try std.testing.expectEqualStrings("waystep", s.session);
    try std.testing.expectEqualSlices(Area, &areas, s.areas);
    try std.testing.expectEqual(Area{ .x = 0, .y = -200, .w = 3200, .h = 1280 }, bounds(s.areas));
    // One byte short: malformed.
    try std.testing.expect(decodeStart(msg[0 .. msg.len - 1], &out) == null);
    // An output wider than any preview.
    std.mem.writeInt(i32, buf[msg.len - 8 ..][0..4], max_preview_side + 1, .little);
    try std.testing.expect(decodeStart(msg, &out) == null);
}

test "a go message round-trips and a missing field is refused" {
    var buf: [max_len]u8 = undefined;
    const msg = encodeGo(&buf, .{ .vt = 2, .session = "waystep", .exec = "waystep -s foo", .desktop_names = "waystep" }).?;
    const g = decodeGo(msg).?;
    try std.testing.expectEqual(@as(u8, 2), g.vt);
    try std.testing.expectEqualStrings("waystep -s foo", g.exec);
    try std.testing.expectEqualStrings("waystep", g.desktop_names);
    try std.testing.expect(decodeGo(msg[0 .. msg.len - 9]) == null);
}

test "messages and a file descriptor cross a seqpacket socket" {
    var sv: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0, &sv));
    defer _ = c.close(sv[0]);
    var p: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&p));
    defer _ = c.close(p[0]);
    try std.testing.expect(sendFd(sv[0], .preview, "abcd", p[1]));
    _ = c.close(p[1]);
    try std.testing.expect(send(sv[0], .failure, ""));
    var buf: [max_len]u8 = undefined;
    const first = recv(sv[1], &buf).message;
    try std.testing.expectEqual(Kind.preview, first.kind);
    try std.testing.expectEqualStrings("abcd", first.payload);
    try std.testing.expect(first.fd >= 0);
    // The descriptor is the pipe's write end.
    try std.testing.expectEqual(@as(isize, 1), c.write(first.fd, "x", 1));
    _ = c.close(first.fd);
    const second = recv(sv[1], &buf).message;
    try std.testing.expectEqual(Kind.failure, second.kind);
    try std.testing.expectEqual(@as(usize, 0), second.payload.len);
    _ = c.close(sv[1]);
    try std.testing.expect(!send(sv[0], .login, "x"));
}

//! The password being typed: a fixed buffer in its own page, locked into
//! memory so it is never swapped out, edited in place so no copy is left
//! behind, and cleared with `secureZero` whenever it is no longer needed.
//! The text field on screen never holds it; it shows one placeholder per
//! character (see `chars` and `cursorChar`).

const std = @import("std");
const c = @import("c");

const log = std.log.scoped(.password);

/// The longest password accepted, in bytes. The page holds it and the
/// terminating zero PAM is given.
pub const capacity = 1024;

pub const Password = struct {
    /// The most characters there can be: one byte each.
    pub const max_chars = capacity;

    /// One page, mmapped and mlocked; `len` bytes are the password, the
    /// rest are zero.
    buf: []align(std.heap.page_size_min) u8,
    len: usize = 0,
    /// The cursor, a byte offset on a character boundary.
    cursor: usize = 0,

    pub fn init() !Password {
        const size = std.heap.pageSize();
        const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_PRIVATE | c.MAP_ANONYMOUS, -1, 0);
        if (p == c.MAP_FAILED) return error.OutOfMemory;
        const buf: []align(std.heap.page_size_min) u8 = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(p)))[0..size];
        if (c.mlock(buf.ptr, buf.len) != 0) log.warn("cannot lock the password's memory; it may be swapped out", .{});
        // Not in a core dump either.
        _ = c.madvise(buf.ptr, buf.len, c.MADV_DONTDUMP);
        return .{ .buf = buf };
    }

    pub fn deinit(pw: *Password) void {
        std.crypto.secureZero(u8, pw.buf);
        _ = c.munlock(pw.buf.ptr, pw.buf.len);
        _ = c.munmap(pw.buf.ptr, pw.buf.len);
    }

    pub fn bytes(pw: *const Password) []const u8 {
        return pw.buf[0..pw.len];
    }

    /// The password and its terminating zero, as PAM is given it.
    pub fn withZero(pw: *const Password) []const u8 {
        return pw.buf[0 .. pw.len + 1];
    }

    pub fn clear(pw: *Password) void {
        std.crypto.secureZero(u8, pw.buf[0..@min(capacity + 1, pw.buf.len)]);
        pw.len = 0;
        pw.cursor = 0;
    }

    /// Inserts typed UTF-8 at the cursor; text that would not fit is
    /// dropped whole.
    pub fn insert(pw: *Password, text: []const u8) void {
        if (text.len == 0 or pw.len + text.len > capacity) return;
        std.mem.copyBackwards(u8, pw.buf[pw.cursor + text.len .. pw.len + text.len], pw.buf[pw.cursor..pw.len]);
        @memcpy(pw.buf[pw.cursor..][0..text.len], text);
        pw.len += text.len;
        pw.cursor += text.len;
    }

    /// Removes the character before the cursor.
    pub fn backspace(pw: *Password) void {
        if (pw.cursor == 0) return;
        const start = prevBoundary(pw.bytes(), pw.cursor);
        pw.remove(start, pw.cursor);
        pw.cursor = start;
    }

    /// Removes the character after the cursor.
    pub fn deleteForward(pw: *Password) void {
        if (pw.cursor == pw.len) return;
        pw.remove(pw.cursor, nextBoundary(pw.bytes(), pw.cursor));
    }

    fn remove(pw: *Password, start: usize, stop: usize) void {
        const n = stop - start;
        std.mem.copyForwards(u8, pw.buf[start .. pw.len - n], pw.buf[stop..pw.len]);
        std.crypto.secureZero(u8, pw.buf[pw.len - n .. pw.len]);
        pw.len -= n;
    }

    pub fn left(pw: *Password) void {
        if (pw.cursor > 0) pw.cursor = prevBoundary(pw.bytes(), pw.cursor);
    }

    pub fn right(pw: *Password) void {
        if (pw.cursor < pw.len) pw.cursor = nextBoundary(pw.bytes(), pw.cursor);
    }

    pub fn home(pw: *Password) void {
        pw.cursor = 0;
    }

    pub fn end(pw: *Password) void {
        pw.cursor = pw.len;
    }

    /// The number of characters.
    pub fn chars(pw: *const Password) usize {
        return countChars(pw.bytes());
    }

    /// The cursor as a character index.
    pub fn cursorChar(pw: *const Password) usize {
        return countChars(pw.buf[0..pw.cursor]);
    }

    /// Puts the cursor before character `index` (after the last one when
    /// there are fewer).
    pub fn setCursorChar(pw: *Password, index: usize) void {
        var pos: usize = 0;
        var n: usize = 0;
        while (n < index and pos < pw.len) : (n += 1) pos = nextBoundary(pw.bytes(), pos);
        pw.cursor = pos;
    }
};

fn isContinuation(b: u8) bool {
    return b & 0xc0 == 0x80;
}

fn countChars(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (!isContinuation(b)) n += 1;
    }
    return n;
}

fn nextBoundary(s: []const u8, pos: usize) usize {
    var p = pos + 1;
    while (p < s.len and isContinuation(s[p])) p += 1;
    return p;
}

fn prevBoundary(s: []const u8, pos: usize) usize {
    var p = pos - 1;
    while (p > 0 and isContinuation(s[p])) p -= 1;
    return p;
}

test "editing at the cursor keeps multi-byte characters whole" {
    var pw = try Password.init();
    defer pw.deinit();
    // "aé€b": 1 + 2 + 3 + 1 bytes.
    pw.insert("a");
    pw.insert("é");
    pw.insert("€");
    pw.insert("b");
    try std.testing.expectEqual(@as(usize, 4), pw.chars());
    try std.testing.expectEqual(@as(usize, 7), pw.len);
    // Back over "b" and "€", then BackSpace removes "é" whole.
    pw.left();
    pw.left();
    try std.testing.expectEqual(@as(usize, 2), pw.cursorChar());
    pw.backspace();
    try std.testing.expectEqualStrings("a€b", pw.bytes());
    try std.testing.expectEqual(@as(usize, 1), pw.cursorChar());
    // Delete removes "€" whole, and typing goes in at the cursor.
    pw.deleteForward();
    try std.testing.expectEqualStrings("ab", pw.bytes());
    pw.insert("ü");
    try std.testing.expectEqualStrings("aüb", pw.bytes());
    // A click before character 2 puts the cursor between "ü" and "b".
    pw.setCursorChar(2);
    try std.testing.expectEqual(@as(usize, 3), pw.cursor);
    // The bytes freed by deleting are zero.
    try std.testing.expect(std.mem.allEqual(u8, pw.buf[pw.len..16], 0));
}

test "clearing zeroes the buffer and text past the capacity is dropped" {
    var pw = try Password.init();
    defer pw.deinit();
    const long: [capacity]u8 = @splat('x');
    pw.insert(&long);
    try std.testing.expectEqual(@as(usize, capacity), pw.len);
    pw.insert("y");
    try std.testing.expectEqual(@as(usize, capacity), pw.len);
    try std.testing.expectEqual(@as(u8, 0), pw.withZero()[capacity]);
    pw.clear();
    try std.testing.expectEqual(@as(usize, 0), pw.len);
    try std.testing.expect(std.mem.allEqual(u8, pw.buf[0 .. capacity + 1], 0));
}

//! The login panel every output shows, drawn with WayStep's toolkit in
//! its Haiku-style look under a title bar in WayStep's window theme, which
//! names the computer. The panel cannot be moved: the title bar takes no
//! drags. Inside are the users as pictures in
//! WayStep's icon tiles (as applications sit in the Dock), what PAM asks
//! for with a field and a Log In button, one status line, and below a
//! groove the session to start and the power buttons.
//!
//! The answer field is a secure `ui.TextField` holding one placeholder
//! per character typed, never the password itself; the keys edit a
//! `Password` and the field is set to match.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const raster = toolkit.raster;
const proto = @import("../proto.zig");
const Password = toolkit.lock.password.Password;
const sessions = @import("../sessions.zig");
const User = @import("users.zig").User;
const Look = @import("look.zig").Look;
const Theme = toolkit.theme.Theme;

const gpa = std.heap.c_allocator;
const Rect = ui.Rect;
const Id = ui.Id;

const pad = 20;
const min_width = 440;
/// A user's cell: the tile, then the name below it.
const tile_size = 64;
const cell_w = 100;
const max_cols = 6;

const name_id = Id.of("name", 0);
const answer_id = Id.of("answer", 0);
const login_id = Id.of("login", 0);
const session_id = Id.of("session", 0);
const power_ids = [_]Id{ Id.of("power", 0), Id.of("power", 1), Id.of("power", 2) };
const power_labels = [_][]const u8{ "Sleep", "Restart", "Shut Down" };
const power_actions = [_]proto.Power{ .@"suspend", .reboot, .poweroff };

pub const Focus = enum { name, answer };

pub const Panel = struct {
    ui: ui.Context,
    host: []const u8,
    users: []const User,
    /// Pick from the users; else a name is typed.
    show_users: bool,
    /// The user chosen: an index into `users`, or `users.len` for one
    /// whose name is typed ("Other").
    selected: usize = 0,
    session_list: []const sessions.Session,
    session_names: []const []const u8,
    session: usize = 0,
    tile: ?*raster.Image,
    initial_font: *ui.Font,
    /// The window theme the title bar is drawn in, its font, and its
    /// texture rendered at the panel's width.
    theme: Theme,
    title_font: *ui.Font,
    title_back: ?*raster.Image = null,

    name: ui.TextField,
    answer: ui.TextField,
    focus: Focus = .answer,
    /// What PAM asks for, while it waits for an answer.
    prompt: ?[]const u8 = null,
    prompt_buf: [256]u8 = undefined,
    /// The answer is shown as typed.
    visible: bool = false,
    /// A check or the session's start is under way.
    busy: bool = false,
    status: []const u8 = "",
    status_buf: [256]u8 = undefined,
    status_error: bool = false,
    caps_lock: bool = false,
    layout: ?[]const u8 = null,

    pub fn init(lib: *toolkit.font.Library, config: ui.FontConfig, host: []const u8, user_list: []const User, show_users: bool, session_list: []const sessions.Session, look: Look) !Panel {
        var u = try ui.Context.init(gpa, lib, config);
        errdefer u.deinit();
        const initial = try u.theme.fonts.boldOfSize(30);
        const title_font = u.theme.fonts.createFont(look.theme.window_title_font) catch try u.theme.fonts.boldOfSize(config.default_font_size);
        const names = try gpa.alloc([]const u8, session_list.len);
        for (session_list, names) |s, *n| n.* = s.name;
        var answer = ui.TextField.init(u.theme.fonts.normal, .{ .x = 0, .y = 0, .w = 100, .h = u.theme.metrics.field_height });
        answer.secure = true;
        return .{
            .ui = u,
            .host = host,
            .users = user_list,
            .show_users = show_users and user_list.len > 0,
            .selected = if (show_users and user_list.len > 0) 0 else user_list.len,
            .session_list = session_list,
            .session_names = names,
            .tile = look.tile,
            .initial_font = initial,
            .theme = look.theme,
            .title_font = title_font,
            .name = ui.TextField.init(u.theme.fonts.normal, .{ .x = 0, .y = 0, .w = 100, .h = u.theme.metrics.field_height }),
            .answer = answer,
            .focus = if (show_users and user_list.len > 0) .answer else .name,
        };
    }

    /// Whether the user is typed rather than picked.
    pub fn other(p: *const Panel) bool {
        return p.selected >= p.users.len;
    }

    /// The chosen user's login name: the picked one's or the typed one.
    pub fn userName(p: *const Panel) []const u8 {
        if (!p.other()) return p.users[p.selected].name;
        return std.mem.trim(u8, p.name.text.items, " ");
    }

    pub fn setPrompt(p: *Panel, text: ?[]const u8, visible: bool) void {
        p.prompt = if (text) |t| blk: {
            // "Password: " is shown as "Password".
            const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, t, " \t\n"), ":");
            const n = @min(trimmed.len, p.prompt_buf.len);
            @memcpy(p.prompt_buf[0..n], trimmed[0..n]);
            break :blk p.prompt_buf[0..n];
        } else null;
        p.visible = visible;
        p.answer.secure = !visible;
        if (text != null) {
            p.focus = .answer;
            // Else the name's field, which the toolkit still has as the
            // focused one, takes it back on the next pass.
            p.ui.focus = null;
        }
    }

    pub fn setStatus(p: *Panel, text: []const u8, is_error: bool) void {
        const n = @min(text.len, p.status_buf.len);
        @memcpy(p.status_buf[0..n], text[0..n]);
        p.status = p.status_buf[0..n];
        p.status_error = is_error;
    }

    /// Sets the field to show `pw`: placeholders for a secret, else the
    /// text, cursor included.
    pub fn sync(p: *Panel, pw: *const Password) void {
        if (p.visible) {
            p.answer.setText(gpa, pw.bytes()) catch {};
        } else {
            var buf: [Password.max_chars]u8 = undefined;
            const n = @min(pw.chars(), buf.len);
            @memset(buf[0..n], 'x');
            p.answer.setText(gpa, buf[0..n]) catch {};
        }
        p.answer.setCursor(if (p.visible) pw.cursor else pw.cursorChar());
    }

    fn tileCount(p: *const Panel) usize {
        return if (p.show_users) p.users.len + 1 else 0;
    }

    fn cols(p: *const Panel) usize {
        return @max(1, @min(p.tileCount(), max_cols));
    }

    fn cellH(p: *const Panel) i32 {
        return tile_size + 6 + p.ui.theme.metrics.small_height + 6;
    }

    /// The panel's size in logical pixels, from the fonts.
    pub fn size(p: *const Panel) [2]i32 {
        const m = p.ui.theme.metrics;
        const n = p.tileCount();
        const rows: i32 = @intCast(if (n == 0) 0 else std.math.divCeil(usize, n, p.cols()) catch 1);
        var w: i32 = min_width;
        w = @max(w, @as(i32, @intCast(p.cols())) * cell_w + 2 * pad);
        w = @max(w, ui.textWidth(p.title_font, p.host) + 2 * pad);
        var h: i32 = p.titleHeight() + pad;
        if (n > 0) h += rows * p.cellH() + 10;
        if (p.other()) h += m.line_height + m.field_height + 10;
        h += m.line_height + m.button_height + 6 + p.statusHeight(w) + 12 + 2 + 12 + m.button_height + pad;
        return .{ w, h };
    }

    pub const Action = union(enum) {
        none,
        /// Log In, or Return in the answer field.
        submit,
        /// Return in the name field.
        submit_name,
        select: usize,
        place_cursor: usize,
        power: proto.Power,
        session_changed,
    };

    /// One pass of the widgets: handles the pass's event (the caller
    /// handles keys for the answer field) and paints when painting.
    pub fn pass(p: *Panel) !Action {
        const u = &p.ui;
        const m = u.theme.metrics;
        const pal = &u.theme.palette;
        var action: Action = .none;
        const sz = p.size();
        const w = sz[0];
        const h = sz[1];
        const th = p.titleHeight();
        u.fill(.{ .w = w, .h = h }, pal.gray);
        if (u.painting()) {
            const cv = u.canvas();
            cv.fill(.{ .x = 1, .y = th, .w = w - 2, .h = 1 }, pal.white);
            cv.fill(.{ .x = 1, .y = th, .w = 1, .h = h - th - 1 }, pal.white);
            p.paintTitle(w);
            // The frame's border, as WayStep draws round a window.
            const border = if (p.theme.frame_border_width > 0) rgb(p.theme.frame_focused_border_color) else pal.outline;
            cv.outline(.{ .w = w, .h = h }, border);
            cv.fill(.{ .x = 0, .y = th - 1, .w = w, .h = 1 }, border);
        }
        var y: i32 = th + pad;

        // The users.
        const n = p.tileCount();
        if (n > 0) {
            const ncols = p.cols();
            for (0..n) |i| {
                // Each row is centred, also a last one that is not full.
                const in_row = @min(ncols, n - i / ncols * ncols);
                const x0 = @divTrunc(w - @as(i32, @intCast(in_row * cell_w)), 2);
                const cell: Rect = .{
                    .x = x0 + @as(i32, @intCast(i % ncols)) * cell_w,
                    .y = y + @as(i32, @intCast(i / ncols)) * p.cellH(),
                    .w = cell_w,
                    .h = p.cellH(),
                };
                if (pressIn(u, cell) and !p.busy) action = .{ .select = i };
                if (u.painting()) p.paintCell(i, cell);
            }
            const rows: i32 = @intCast(std.math.divCeil(usize, n, ncols) catch 1);
            y += rows * p.cellH() + 10;
        }

        // A typed name.
        const fw = w - 2 * pad;
        if (p.other()) {
            u.label(.{ .x = pad - 4, .y = y, .w = fw, .h = m.line_height }, "Name", .{});
            y += m.line_height;
            if (p.focus == .name) u.focus = name_id;
            const r: Rect = .{ .x = pad, .y = y, .w = fw, .h = m.field_height };
            if (p.busy) {
                if (u.painting()) ui.look.textField(u.canvas(), pal, &p.name, .{});
            } else if (try u.textField(name_id, &p.name, r, .{ .placeholder = "User name" }) == .submitted) action = .submit_name;
            if (u.focus == name_id) p.focus = .name;
            y += m.field_height + 10;
        }

        // What PAM asks for, and the answer.
        const label = p.prompt orelse "Password";
        u.label(.{ .x = pad - 4, .y = y, .w = fw, .h = m.line_height }, label, .{ .color = if (p.prompt == null) pal.disabled else null });
        y += m.line_height;
        const bw = u.buttonWidth("Log In", 90);
        const bh = m.button_height;
        const fh = m.field_height;
        const field: Rect = .{ .x = pad, .y = y + @divTrunc(bh - fh, 2), .w = fw - bw - 8, .h = fh };
        p.answer.rect = field;
        if (p.prompt != null and !p.busy and pressIn(u, field)) {
            p.focus = .answer;
            u.focus = null;
            action = .{ .place_cursor = p.answer.pointToCursor(u.pointer.x - field.x) };
        }
        if (field.contains(u.pointer) and p.prompt != null) u.cursor = .text;
        if (u.painting()) {
            const cv = u.canvas();
            if (p.prompt != null) {
                ui.look.textField(cv, pal, &p.answer, .{ .focused = p.focus == .answer and !p.busy });
            } else {
                // Nothing to type yet: the field rests.
                const corners = ui.look.Corners.save(cv, field.x, field.y, field.w, field.h);
                cv.outline(field, pal.shade);
                corners.round(cv, pal.shade);
            }
        }
        const can_submit = p.prompt != null and !p.busy;
        const login: Rect = .{ .x = w - pad - bw, .y = y, .w = bw, .h = bh };
        if (u.button(login_id, login, "Log In", .{ .enabled = can_submit })) action = .submit;
        // Return presses it from the answer's field.
        if (u.painting() and can_submit and p.focus == .answer) ui.look.button(u.canvas(), &u.theme, login, .{ .pressed = u.pushed(login_id, login), .default = true }, "Log In");
        y += bh + 6;

        var buf: [160]u8 = undefined;
        const st = p.statusText(&buf);
        const red: ui.Color = .{ .r = 0xb0, .g = 0x10, .b = 0x10 };
        const st_h = p.statusHeight(w);
        u.label(.{ .x = pad - 4, .y = y, .w = fw + 8, .h = st_h }, st, .{ .wrap = true, .color = if (p.status_error) red else pal.black });
        y += st_h + 12;

        // The groove, then the session and the power buttons.
        if (u.painting()) {
            const cv = u.canvas();
            cv.fill(.{ .x = pad, .y = y, .w = fw, .h = 1 }, pal.shade);
            cv.fill(.{ .x = pad, .y = y + 1, .w = fw, .h = 1 }, pal.white);
        }
        y += 2 + 12;
        var x = w - pad;
        var i: usize = power_labels.len;
        while (i > 0) {
            i -= 1;
            const pw = u.buttonWidth(power_labels[i], 0);
            x -= pw;
            if (u.button(power_ids[i], .{ .x = x, .y = y, .w = pw, .h = bh }, power_labels[i], .{ .enabled = !p.busy })) action = .{ .power = power_actions[i] };
            x -= 6;
        }
        if (p.session_names.len > 0) {
            const sw = @min(u.popUpWidth(p.session_names, 120), x - 8 - pad);
            const r: Rect = .{ .x = pad, .y = y + @divTrunc(bh - fh, 2), .w = sw, .h = fh };
            // The menu keeps clear of the panel's border.
            u.window_height = h - 6;
            if (try u.popUp(session_id, r, &p.session, .{ .items = p.session_names, .enabled = !p.busy })) action = .session_changed;
        }
        return action;
    }

    /// The title bar's height, as a window's with the theme's title font.
    fn titleHeight(p: *const Panel) i32 {
        return p.theme.titleHeight(@intCast(p.title_font.height)) + 1;
    }

    /// The title bar: the focused window's title texture, raised, with
    /// the computer's name placed as the theme justifies titles.
    fn paintTitle(p: *Panel, w: i32) void {
        const u = &p.ui;
        const th = p.titleHeight() - 1;
        const r: Rect = .{ .x = 1, .y = 1, .w = w - 2, .h = th - 1 };
        if (p.title_back) |img| if (img.width != r.w or img.height != r.h) {
            img.release();
            p.title_back = null;
        };
        if (p.title_back == null) {
            const tex = &p.theme.title_textures[@intFromEnum(toolkit.theme.State.focused)];
            p.title_back = tex.render(gpa, @intCast(r.w), @intCast(r.h), .raised) catch null;
        }
        if (p.title_back) |img| u.image(img, r);
        var buf: [256]u8 = undefined;
        const f = p.title_font;
        const title = ui.fit(f, p.host, r.w - 12, &buf);
        const tw = ui.textWidth(f, title);
        const x = switch (p.theme.justify) {
            .left => r.x + 6,
            .right => r.x + r.w - tw - 6,
            .center => r.x + @divTrunc(r.w - tw, 2),
        };
        const fh: i32 = @intCast(f.height);
        const col = rgb(p.theme.title_colors[@intFromEnum(toolkit.theme.State.focused)]);
        u.text(f, x, r.y + @divTrunc(r.h - fh, 2), col, title);
    }

    /// The status line's height in a panel `w` wide: one line, also when
    /// it is empty, or as many as its text wraps to.
    fn statusHeight(p: *const Panel, w: i32) i32 {
        var buf: [160]u8 = undefined;
        return @max(p.ui.theme.metrics.line_height, p.ui.wrapHeight(null, w - 2 * pad + 8, p.statusText(&buf)));
    }

    fn statusText(p: *const Panel, buf: []u8) []const u8 {
        // Caps Lock is the likeliest reason, so it shows too.
        if (p.caps_lock and std.mem.eql(u8, p.status, "Wrong password.")) return "Wrong password. Caps Lock is on.";
        if (p.status.len > 0) return p.status;
        if (p.busy) return "";
        if (p.caps_lock) return "Caps Lock is on.";
        if (p.layout) |l| return std.fmt.bufPrint(buf, "Keyboard layout: {s}", .{l}) catch "";
        if (p.session_list.len == 0) return "No sessions are installed.";
        return "";
    }

    /// User `i`'s cell: the tile with the picture, else the first letter
    /// of the name, and the name below, on the selection colour when
    /// chosen.
    fn paintCell(p: *Panel, i: usize, cell: Rect) void {
        const u = &p.ui;
        const pal = &u.theme.palette;
        const cv = u.canvas();
        const chosen = i == p.selected;
        if (chosen) {
            const band: Rect = .{ .x = cell.x + 4, .y = cell.y, .w = cell.w - 8, .h = cell.h };
            cv.fill(band, pal.selection);
            cv.outline(band, pal.selection_edge);
        }
        const t: Rect = .{ .x = cell.x + @divTrunc(cell.w - tile_size, 2), .y = cell.y + 4, .w = tile_size, .h = tile_size };
        if (p.tile) |img| u.image(img, t) else u.relief(t, .raised);
        const is_other = i >= p.users.len;
        const user: ?User = if (is_other) null else p.users[i];
        if (user) |usr| if (usr.avatar) |img| {
            // Fitted inside the tile's bevel, keeping its shape.
            const inner = tile_size - 10;
            const big = @max(img.width, img.height);
            const aw: i32 = @intCast(@max(1, img.width * inner / big));
            const ah: i32 = @intCast(@max(1, img.height * inner / big));
            u.image(img, .{ .x = t.x + @divTrunc(tile_size - aw, 2), .y = t.y + @divTrunc(tile_size - ah, 2), .w = aw, .h = ah });
        };
        const has_picture = if (user) |usr| usr.avatar != null else false;
        if (!has_picture) {
            var letter: [4]u8 = undefined;
            const s = if (user) |usr| firstLetter(usr.full, &letter) else "?";
            const f = p.initial_font;
            const tw = ui.textWidth(f, s);
            u.text(f, t.x + @divTrunc(tile_size - tw, 2), t.y + @divTrunc(tile_size - @as(i32, @intCast(f.height)), 2), if (p.tile != null) pal.white else pal.mark, s);
        }
        var buf: [256]u8 = undefined;
        const label = if (user) |usr| usr.full else "Other\u{2026}";
        const shown = ui.fit(u.theme.small, label, cell.w - 18, &buf);
        const tw = ui.textWidth(u.theme.small, shown);
        u.text(u.theme.small, cell.x + @divTrunc(cell.w - tw, 2), t.y + tile_size + 4, pal.black, shown);
    }
};

fn rgb(col: toolkit.theme.Color) ui.Color {
    const c8 = col.rgb8();
    return .{ .r = c8.red, .g = c8.green, .b = c8.blue };
}

/// Whether this pass's event is a left press in `r`; takes it.
fn pressIn(u: *ui.Context, r: Rect) bool {
    switch (u.event) {
        .press => |pr| if (pr.button == c.BTN_LEFT and r.contains(u.pointer)) {
            u.event = .none;
            return true;
        },
        else => {},
    }
    return false;
}

/// The first character of `s`, upper-cased when it is ASCII.
fn firstLetter(s: []const u8, buf: *[4]u8) []const u8 {
    if (s.len == 0) return "?";
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return "?";
    if (n > s.len) return "?";
    @memcpy(buf[0..n], s[0..n]);
    if (n == 1) buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..n];
}

test "a name's first letter is its first character, capitalised" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("I", firstLetter("iain", &buf));
    try std.testing.expectEqualStrings("É", firstLetter("Émile", &buf));
    try std.testing.expectEqualStrings("?", firstLetter("", &buf));
}

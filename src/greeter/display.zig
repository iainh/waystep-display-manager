//! The Wayland side of the login screen: the session lock that the
//! compositor started with (`waystep --locked`), one lock surface per
//! output, the seat, and the poll loop. Adapted from waystep-lock.
//!
//! Each output stacks three surfaces: the lock surface shows the login
//! screen's background as a small buffer the compositor enlarges
//! (viewporter); above it, the user's desktop background, hidden until
//! the login screen fades to it; and on top the panel, painted with the
//! toolkit at the output's scale and centred. With alpha-modifier each
//! fades on its own; without it they appear and go at once.
//!
//! The login screen never unlocks: when the user's session starts, the
//! daemon stops the compositor with the login screen still showing the
//! user's background, so that is the last frame on the screen.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const proto = @import("../proto.zig");
const Blurred = @import("blur.zig").Blurred;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.display);

pub const Mods = ui.Mods;

pub const Pos = struct { x: i32, y: i32 };

pub const Input = union(enum) {
    /// The pointer came onto a surface, relative to the panel. Not the
    /// user's doing: it happens when a surface appears under the pointer.
    enter: Pos,
    /// The pointer moved, relative to the panel.
    motion: Pos,
    leave,
    press: struct { button: u32, time: u32 },
    release: u32,
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
    /// Caps Lock or the keyboard layout may have changed.
    modifiers,
};

/// What the display asks of the program.
pub const Handler = struct {
    ctx: *anyopaque,
    /// The panel's size in logical pixels.
    size: *const fn (ctx: *anyopaque) [2]i32,
    /// Paints the panel, flushed and with its overlay, into `paint`.
    paint: *const fn (ctx: *anyopaque, paint: *ui.Paint) void,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// Outputs came, went, moved or changed size.
    outputs: *const fn (ctx: *anyopaque) void,
};

/// Which layer `setAlpha` fades.
pub const Layer = enum { background, preview, panel };

const Buffer = struct {
    wl: ?*c.struct_wl_buffer = null,
    data: []u8 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    busy: bool = false,

    fn destroy(b: *Buffer) void {
        if (b.wl) |w| {
            c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
        }
        b.* = .{};
    }

    const listener: c.struct_wl_buffer_listener = .{ .release = onRelease };

    fn onRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(data));
        b.busy = false;
    }
};

/// A free buffer of the size from `bufs`, made when needed; null while
/// the compositor holds all of them.
fn pick(shm: *c.struct_wl_shm, bufs: []Buffer, width: i32, height: i32) ?*Buffer {
    for (bufs) |*b| {
        if (b.busy) continue;
        if (b.wl != null and (b.width != width or b.height != height)) b.destroy();
        if (b.wl == null) {
            const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
            const fd = c.memfd_create("waystep-greeter", c.MFD_CLOEXEC);
            if (fd < 0) return null;
            defer _ = c.close(fd);
            if (c.ftruncate(fd, @intCast(size)) != 0) return null;
            const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
            if (p == c.MAP_FAILED) return null;
            const pool = c.wl_shm_create_pool(shm, fd, @intCast(size));
            defer c.wl_shm_pool_destroy(pool);
            b.wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, c.WL_SHM_FORMAT_XRGB8888);
            _ = c.wl_buffer_add_listener(b.wl, &Buffer.listener, b);
            b.data = @as([*]u8, @ptrCast(p))[0..size];
            b.width = width;
            b.height = height;
        }
        return b;
    }
    return null;
}

/// One surface of an output's stack, with its viewport and fade.
const Part = struct {
    surface: ?*c.struct_wl_surface = null,
    subsurface: ?*c.struct_wl_subsurface = null,
    viewport: ?*c.struct_wp_viewport = null,
    alpha: ?*c.struct_wp_alpha_modifier_surface_v1 = null,

    fn create(d: *Display, parent: ?*c.struct_wl_surface) Part {
        var p: Part = .{};
        p.surface = c.wl_compositor_create_surface(d.compositor.?) orelse return p;
        if (parent) |ps| {
            p.subsurface = c.wl_subcompositor_get_subsurface(d.subcompositor.?, p.surface, ps);
            if (p.subsurface) |sub| c.wl_subsurface_set_desync(sub);
        }
        p.viewport = c.wp_viewporter_get_viewport(d.viewporter.?, p.surface);
        if (d.alpha_manager) |m| p.alpha = c.wp_alpha_modifier_v1_get_surface(m, p.surface);
        return p;
    }

    fn setAlpha(p: *const Part, a: f32) void {
        const al = p.alpha orelse return;
        // In f64: maxInt(u32) as an f32 rounds up past it.
        const v: u32 = @intFromFloat(@round(@as(f64, std.math.clamp(a, 0, 1)) * std.math.maxInt(u32)));
        c.wp_alpha_modifier_surface_v1_set_multiplier(al, v);
    }

    fn destroy(p: *Part) void {
        if (p.alpha) |a| c.wp_alpha_modifier_surface_v1_destroy(a);
        if (p.viewport) |v| c.wp_viewport_destroy(v);
        if (p.subsurface) |s| c.wl_subsurface_destroy(s);
        if (p.surface) |s| c.wl_surface_destroy(s);
        p.* = .{};
    }
};

pub const Output = struct {
    display: *Display,
    /// The wl_output global's name, which identifies the output.
    name: u32,
    wl: *c.struct_wl_output,
    xdg: ?*c.struct_zxdg_output_v1 = null,
    /// The position in the layout, from xdg-output.
    x: i32 = 0,
    y: i32 = 0,

    back: Part = .{},
    preview: Part = .{},
    panel: Part = .{},
    lock_surface: ?*c.struct_ext_session_lock_surface_v1 = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,
    panel_pos: [2]i32 = .{ std.math.minInt(i32), 0 },
    preview_buffer: ?*c.struct_wl_buffer = null,

    /// The size the lock surface was configured to, logical pixels.
    width: i32 = 0,
    height: i32 = 0,
    configured: bool = false,
    /// A background buffer has been committed, so the surface is mapped.
    shown: bool = false,
    /// The preferred scale, in 120ths.
    scale120: u32 = 120,
    /// The panel needs painting, and the background showing again.
    dirty: bool = true,
    back_dirty: bool = true,
    /// The blurred background, once rendered; else the plain colour.
    blurred: ?Blurred = null,
    back_bufs: [2]Buffer = .{ .{}, .{} },
    panel_bufs: [2]Buffer = .{ .{}, .{} },

    pub fn scale(o: *const Output) f32 {
        return @as(f32, @floatFromInt(o.scale120)) / 120;
    }

    pub fn area(o: *const Output) proto.Area {
        return .{ .x = o.x, .y = o.y, .w = o.width, .h = o.height };
    }

    fn destroy(o: *Output) void {
        for (&o.back_bufs) |*b| b.destroy();
        for (&o.panel_bufs) |*b| b.destroy();
        if (o.preview_buffer) |b| c.wl_buffer_destroy(b);
        if (o.lock_surface) |s| c.ext_session_lock_surface_v1_destroy(s);
        if (o.fractional) |f| c.wp_fractional_scale_v1_destroy(f);
        o.panel.destroy();
        o.preview.destroy();
        o.back.destroy();
        if (o.xdg) |x| c.zxdg_output_v1_destroy(x);
        if (c.wl_proxy_get_version(@ptrCast(o.wl)) >= 3) c.wl_output_release(o.wl) else c.wl_output_destroy(o.wl);
        if (o.blurred) |b| b.deinit(gpa);
        gpa.destroy(o);
    }
};

/// The user's background, shared by every output's preview surface.
const Preview = struct {
    pool: *c.struct_wl_shm_pool,
    width: i32,
    height: i32,
    /// The layout it was drawn for.
    bounds: proto.Area,
};

pub const Display = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    subcompositor: ?*c.struct_wl_subcompositor = null,
    shm: ?*c.struct_wl_shm = null,
    seat: ?*c.struct_wl_seat = null,
    lock_manager: ?*c.struct_ext_session_lock_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    xdg_output_manager: ?*c.struct_zxdg_output_manager_v1 = null,
    alpha_manager: ?*c.struct_wp_alpha_modifier_v1 = null,

    session: ?*c.struct_ext_session_lock_v1 = null,
    locked: bool = false,
    /// The compositor refused the lock or ended it.
    finished: bool = false,
    running: bool = true,
    outputs: std.ArrayList(*Output) = .empty,
    /// The background until the blurred one is ready, XRGB8888.
    colour: u32 = 0xff303030,
    /// How opaque each layer is (see `setAlpha`).
    alpha: [3]f32 = .{ 1, 0, 1 },
    /// Moves the panel from the centre, as when it shakes.
    panel_offset: i32 = 0,
    preview: ?Preview = null,
    images: ui.Paint.ImageCache = .{ .gpa = gpa },

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    cursor_serial: u32 = 0,
    cursor_shape: ui.Context.Cursor = .default,
    /// The output the pointer is on, and whether it is over the panel.
    pointer_output: ?*Output = null,
    pointer_on_panel: bool = false,
    /// Where the pointer was last, in the layout, to tell an enter caused
    /// by moving the pointer from one caused by a surface appearing or
    /// going under it.
    pointer_at: ?[2]i32 = null,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    mods: Mods = .{},

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: c_int = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    handler: Handler,

    /// Connects and finds what the login screen needs.
    pub fn connect(handler: Handler) !*Display {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const d = try gpa.create(Display);
        d.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
            .handler = handler,
        };
        _ = c.wl_registry_add_listener(d.registry, &registry_listener, d);
        if (c.wl_display_roundtrip(display) < 0) return error.ConnectionFailed;
        if (d.lock_manager == null) return error.NoSessionLock;
        if (d.compositor == null or d.subcompositor == null or d.shm == null or d.viewporter == null) return error.MissingGlobals;
        // Outputs may come before the xdg-output manager.
        for (d.outputs.items) |o| d.watchOutput(o);
        d.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        d.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        if (c.wl_display_roundtrip(display) < 0) return error.ConnectionFailed;
        return d;
    }

    /// Whether layers can fade.
    pub fn canFade(d: *const Display) bool {
        return d.alpha_manager != null;
    }

    /// Takes the lock and waits until the compositor says it is locked.
    pub fn lockSession(d: *Display) !void {
        d.session = c.ext_session_lock_manager_v1_lock(d.lock_manager.?) orelse return error.OutOfMemory;
        _ = c.ext_session_lock_v1_add_listener(d.session.?, &session_listener, d);
        for (d.outputs.items) |o| d.createSurface(o);
        while (!d.locked and !d.finished) {
            if (c.wl_display_dispatch(d.display) < 0) return error.ConnectionFailed;
        }
        if (d.finished) return error.LockRefused;
    }

    /// Makes `run` return.
    pub fn stop(d: *Display) void {
        d.running = false;
    }

    /// Paints every output's panel again.
    pub fn redraw(d: *Display) void {
        for (d.outputs.items) |o| o.dirty = true;
    }

    /// Shows `o`'s background again, as after it was rendered.
    pub fn showBackground(_: *Display, o: *Output) void {
        o.back_dirty = true;
    }

    /// Fades `layer` to `a`, 0 (gone) to 1, on every output.
    pub fn setAlpha(d: *Display, layer: Layer, a: f32) void {
        d.alpha[@intFromEnum(layer)] = a;
        for (d.outputs.items) |o| d.applyAlpha(o, layer);
    }

    fn applyAlpha(d: *Display, o: *Output, layer: Layer) void {
        const a = d.alpha[@intFromEnum(layer)];
        const part = switch (layer) {
            .background => &o.back,
            .preview => &o.preview,
            .panel => &o.panel,
        };
        const s = part.surface orelse return;
        if (part.alpha != null) {
            part.setAlpha(a);
        } else if (layer == .preview or layer == .panel) {
            // Without fades, a layer is there or not.
            const visible = a > 0.5;
            if (layer == .panel and !visible) {
                c.wl_surface_attach(s, null, 0, 0);
            } else if (layer == .panel) {
                o.dirty = true;
                return;
            } else c.wl_surface_attach(s, if (visible) o.preview_buffer else null, 0, 0);
        }
        c.wl_surface_commit(s);
    }

    /// Shows `fd`, a `w` x `h` XRGB8888 picture of `bounds` (the layout
    /// it was drawn for), in each output's preview layer, faded out
    /// until `setAlpha(.preview, ...)`. False when the picture is not
    /// what it says it is.
    pub fn showPreview(d: *Display, fd: c_int, w: i32, h: i32, bounds: proto.Area) bool {
        if (w <= 0 or h <= 0 or w > proto.max_preview_side or h > proto.max_preview_side or bounds.w <= 0 or bounds.h <= 0) return false;
        const size = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.st_size < size or size > std.math.maxInt(i32)) return false;
        const pool = c.wl_shm_create_pool(d.shm.?, fd, @intCast(size)) orelse return false;
        d.preview = .{ .pool = pool, .width = w, .height = h, .bounds = bounds };
        for (d.outputs.items) |o| d.placePreview(o);
        return true;
    }

    /// Crops the preview to `o`'s part of the layout and shows it.
    fn placePreview(d: *Display, o: *Output) void {
        const p = d.preview orelse return;
        const s = o.preview.surface orelse return;
        if (!o.configured) return;
        if (o.preview_buffer == null) {
            o.preview_buffer = c.wl_shm_pool_create_buffer(p.pool, 0, p.width, p.height, p.width * 4, c.WL_SHM_FORMAT_XRGB8888);
        }
        const fx = @as(f64, @floatFromInt(p.width)) / @as(f64, @floatFromInt(p.bounds.w));
        const fy = @as(f64, @floatFromInt(p.height)) / @as(f64, @floatFromInt(p.bounds.h));
        const sx = @as(f64, @floatFromInt(o.x - p.bounds.x)) * fx;
        const sy = @as(f64, @floatFromInt(o.y - p.bounds.y)) * fy;
        const sw = @as(f64, @floatFromInt(o.width)) * fx;
        const sh = @as(f64, @floatFromInt(o.height)) * fy;
        // An output outside the layout drawn for gets none.
        if (sx < 0 or sy < 0 or sx + sw > @as(f64, @floatFromInt(p.width)) + 0.01 or sy + sh > @as(f64, @floatFromInt(p.height)) + 0.01) return;
        const v = o.preview.viewport.?;
        c.wp_viewport_set_source(v, c.wl_fixed_from_double(sx), c.wl_fixed_from_double(sy), c.wl_fixed_from_double(sw), c.wl_fixed_from_double(sh));
        c.wp_viewport_set_destination(v, o.width, o.height);
        const a = d.alpha[@intFromEnum(Layer.preview)];
        if (o.preview.alpha != null) {
            o.preview.setAlpha(a);
            c.wl_surface_attach(s, o.preview_buffer, 0, 0);
        } else c.wl_surface_attach(s, if (a > 0.5) o.preview_buffer else null, 0, 0);
        c.wl_surface_damage_buffer(s, 0, 0, p.width, p.height);
        c.wl_surface_commit(s);
    }

    /// Whether Caps Lock is on.
    pub fn capsLock(d: *const Display) bool {
        const st = d.xkb_state orelse return false;
        return c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_LOCKED) > 0;
    }

    /// The keyboard layout in use, when there is more than one.
    pub fn layoutName(d: *const Display) ?[]const u8 {
        const km = d.keymap orelse return null;
        const st = d.xkb_state orelse return null;
        const n = c.xkb_keymap_num_layouts(km);
        if (n < 2) return null;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (c.xkb_state_layout_index_is_active(st, i, c.XKB_STATE_LAYOUT_EFFECTIVE) > 0) {
                const name = c.xkb_keymap_layout_get_name(km, i);
                return if (name != null) std.mem.span(name) else null;
            }
        }
        return null;
    }

    /// Shows `shape` as the pointer.
    pub fn setCursor(d: *Display, shape: ui.Context.Cursor) void {
        if (shape == d.cursor_shape) return;
        d.cursor_shape = shape;
        if (d.cursor_device) |dev| c.wp_cursor_shape_device_v1_set_shape(dev, d.cursor_serial, @intFromEnum(shape));
    }

    /// A file descriptor polled with the display's. `fd` is read on every
    /// pass, so the owner may close it and set it to -1. `ready` reads it.
    pub const Watch = struct { fd: *const c_int, ready: *const fn (ctx: *anyopaque) void };

    pub const Ending = enum { stopped, finished, disconnected };

    /// Shows the outputs and handles events until `stop` is called, the
    /// compositor ends the lock, or the connection is lost.
    pub fn run(d: *Display, watches: []const Watch) Ending {
        var fds: [10]c.struct_pollfd = undefined;
        std.debug.assert(watches.len + 2 <= fds.len);
        while (d.running) {
            if (d.finished) return .finished;
            for (d.outputs.items) |o| {
                if (!o.configured) continue;
                if (o.back_dirty) d.drawBackground(o);
                if (o.dirty and o.shown and d.alpha[@intFromEnum(Layer.panel)] > 0) d.paintPanel(o);
            }
            d.images.sweep();
            while (c.wl_display_prepare_read(d.display) != 0) {
                if (c.wl_display_dispatch_pending(d.display) < 0) return .disconnected;
            }
            _ = c.wl_display_flush(d.display);
            fds[0] = .{ .fd = c.wl_display_get_fd(d.display), .events = c.POLLIN, .revents = 0 };
            fds[1] = .{ .fd = d.repeat_fd, .events = c.POLLIN, .revents = 0 };
            for (watches, 2..) |wa, i| fds[i] = .{ .fd = wa.fd.*, .events = c.POLLIN, .revents = 0 };
            const n = c.poll(&fds, @intCast(watches.len + 2), -1);
            if (n < 0) {
                c.wl_display_cancel_read(d.display);
                if (std.c._errno().* == c.EINTR) continue;
                return .disconnected;
            }
            if (fds[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(d.display) != 0) return .disconnected;
            } else c.wl_display_cancel_read(d.display);
            if (fds[0].revents & (c.POLLERR | c.POLLHUP) != 0) return .disconnected;
            if (c.wl_display_dispatch_pending(d.display) < 0) return .disconnected;
            if (fds[1].revents & c.POLLIN != 0) d.repeatFired();
            for (watches, 2..) |wa, i| {
                if (fds[i].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) wa.ready(d.handler.ctx);
            }
        }
        _ = c.wl_display_flush(d.display);
        return .stopped;
    }

    // ---- outputs and their surfaces ----

    fn watchOutput(d: *Display, o: *Output) void {
        const m = d.xdg_output_manager orelse return;
        if (o.xdg != null) return;
        o.xdg = c.zxdg_output_manager_v1_get_xdg_output(m, o.wl);
        if (o.xdg) |x| _ = c.zxdg_output_v1_add_listener(x, &xdg_output_listener, o);
    }

    fn createSurface(d: *Display, o: *Output) void {
        const session = d.session orelse return;
        o.back = Part.create(d, null);
        const s = o.back.surface orelse return;
        _ = c.wl_surface_add_listener(s, &surface_listener, o);
        if (d.fractional_manager) |m| {
            o.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, s);
            if (o.fractional) |f| _ = c.wp_fractional_scale_v1_add_listener(f, &fractional_listener, o);
        }
        // Stacked in the order made: the preview below the panel.
        o.preview = Part.create(d, s);
        o.panel = Part.create(d, s);
        o.back.setAlpha(d.alpha[@intFromEnum(Layer.background)]);
        o.lock_surface = c.ext_session_lock_v1_get_lock_surface(session, s, o.wl);
        if (o.lock_surface) |ls| _ = c.ext_session_lock_surface_v1_add_listener(ls, &lock_surface_listener, o);
    }

    /// Shows the blurred background, else the plain colour, scaled to the
    /// output.
    fn drawBackground(d: *Display, o: *Output) void {
        const s = o.back.surface orelse return;
        const bw: i32 = if (o.blurred) |b| @intCast(b.width) else 1;
        const bh: i32 = if (o.blurred) |b| @intCast(b.height) else 1;
        const buf = pick(d.shm.?, &o.back_bufs, bw, bh) orelse return;
        o.back_dirty = false;
        if (o.blurred) |b| {
            @memcpy(buf.data, std.mem.sliceAsBytes(b.pixels));
        } else std.mem.writeInt(u32, buf.data[0..4], d.colour, .little);
        c.wl_surface_attach(s, buf.wl, 0, 0);
        c.wp_viewport_set_destination(o.back.viewport.?, o.width, o.height);
        c.wl_surface_damage_buffer(s, 0, 0, bw, bh);
        o.back.setAlpha(d.alpha[@intFromEnum(Layer.background)]);
        buf.busy = true;
        c.wl_surface_commit(s);
        o.shown = true;
    }

    /// Paints the panel at the output's scale and centres it.
    fn paintPanel(d: *Display, o: *Output) void {
        const panel = o.panel.surface orelse return;
        const size = d.handler.size(d.handler.ctx);
        const lw: u32 = @intCast(@max(1, size[0]));
        const lh: u32 = @intCast(@max(1, size[1]));
        var p = ui.Paint.init(gpa, lw, lh, o.scale(), &d.images) catch return;
        defer p.deinit();
        const dw: i32 = @intCast(p.deviceWidth());
        const dh: i32 = @intCast(p.deviceHeight());
        const buf = pick(d.shm.?, &o.panel_bufs, dw, dh) orelse return;
        o.dirty = false;
        d.handler.paint(d.handler.ctx, &p);
        p.output(buf.data);
        c.wl_surface_attach(panel, buf.wl, 0, 0);
        if (o.panel.viewport) |v| c.wp_viewport_set_destination(v, @intCast(lw), @intCast(lh));
        c.wl_surface_damage_buffer(panel, 0, 0, dw, dh);
        o.panel.setAlpha(d.alpha[@intFromEnum(Layer.panel)]);
        buf.busy = true;
        c.wl_surface_commit(panel);

        const pos = [2]i32{ @divTrunc(o.width - @as(i32, @intCast(lw)), 2) + d.panel_offset, @divTrunc(o.height - @as(i32, @intCast(lh)), 2) };
        if (pos[0] != o.panel_pos[0] or pos[1] != o.panel_pos[1]) {
            o.panel_pos = pos;
            if (o.panel.subsurface) |sub| c.wl_subsurface_set_position(sub, pos[0], pos[1]);
            // The position takes effect with the lock surface's commit.
            c.wl_surface_commit(o.back.surface.?);
        }
    }

    fn removeOutput(d: *Display, name: u32) void {
        for (d.outputs.items, 0..) |o, i| if (o.name == name) {
            _ = d.outputs.orderedRemove(i);
            if (d.pointer_output == o) d.pointer_output = null;
            o.destroy();
            d.handler.outputs(d.handler.ctx);
            return;
        };
    }

    fn outputOf(d: *Display, surface: ?*c.struct_wl_surface) ?*Output {
        for (d.outputs.items) |o| {
            if (o.back.surface == surface or o.panel.surface == surface or o.preview.surface == surface) return o;
        }
        return null;
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            if (version >= 4) d.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_subcompositor")) {
            d.subcompositor = @ptrCast(bind(reg, name, &c.wl_subcompositor_interface, 1));
        } else if (eql(u8, iface, "wl_shm")) {
            d.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
        } else if (eql(u8, iface, "wl_seat") and d.seat == null) {
            d.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(d.seat.?, &seat_listener, d);
        } else if (eql(u8, iface, "wl_output")) {
            const wo: *c.struct_wl_output = @ptrCast(bind(reg, name, &c.wl_output_interface, @min(version, 4)) orelse return);
            const o = gpa.create(Output) catch return;
            o.* = .{ .display = d, .name = name, .wl = wo };
            d.outputs.append(gpa, o) catch {
                gpa.destroy(o);
                return;
            };
            d.watchOutput(o);
            // A screen plugged in while locked is locked too.
            d.createSurface(o);
        } else if (eql(u8, iface, "ext_session_lock_manager_v1")) {
            d.lock_manager = @ptrCast(bind(reg, name, &c.ext_session_lock_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            d.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            d.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            d.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "zxdg_output_manager_v1")) {
            d.xdg_output_manager = @ptrCast(bind(reg, name, &c.zxdg_output_manager_v1_interface, @min(version, 3)));
        } else if (eql(u8, iface, "wp_alpha_modifier_v1")) {
            d.alpha_manager = @ptrCast(bind(reg, name, &c.wp_alpha_modifier_v1_interface, 1));
        }
    }

    fn onGlobalRemove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.removeOutput(name);
    }

    const session_listener: c.struct_ext_session_lock_v1_listener = .{ .locked = onLocked, .finished = onFinished };

    fn onLocked(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.locked = true;
    }

    fn onFinished(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.finished = true;
    }

    const lock_surface_listener: c.struct_ext_session_lock_surface_v1_listener = .{ .configure = onConfigure };

    fn onConfigure(data: ?*anyopaque, ls: ?*c.struct_ext_session_lock_surface_v1, serial: u32, width: u32, height: u32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        c.ext_session_lock_surface_v1_ack_configure(ls, serial);
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        const changed = w != o.width or h != o.height;
        o.width = w;
        o.height = h;
        o.configured = true;
        o.back_dirty = true;
        o.dirty = true;
        if (changed) {
            o.display.placePreview(o);
            o.display.handler.outputs(o.display.handler.ctx);
        }
    }

    const xdg_output_listener: c.struct_zxdg_output_v1_listener = .{
        .logical_position = onLogicalPosition,
        .logical_size = onLogicalSize,
        .done = onXdgDone,
        .name = onXdgName,
        .description = onXdgDescription,
    };

    fn onLogicalPosition(data: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, x: i32, y: i32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (x == o.x and y == o.y) return;
        o.x = x;
        o.y = y;
        if (o.configured) o.display.handler.outputs(o.display.handler.ctx);
    }

    fn onLogicalSize(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: i32, _: i32) callconv(.c) void {}
    fn onXdgDone(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1) callconv(.c) void {}
    fn onXdgName(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: [*c]const u8) callconv(.c) void {}
    fn onXdgDescription(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: [*c]const u8) callconv(.c) void {}

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = null,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (o.fractional != null) return;
        o.scale120 = @intCast(@max(1, factor) * 120);
        o.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, s: u32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (s == o.scale120) return;
        o.scale120 = s;
        o.dirty = true;
    }

    // ---- input ----

    fn send(d: *Display, ev: Input) void {
        d.handler.input(d.handler.ctx, ev);
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and d.pointer == null) {
            d.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(d.pointer.?, &pointer_listener, d);
            if (d.cursor_shape_manager) |m| d.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, d.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and d.keyboard == null) {
            d.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(d.keyboard.?, &keyboard_listener, d);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A surface coordinate relative to the pointer's output's panel.
    fn panelPoint(d: *const Display, x: c.wl_fixed_t, y: c.wl_fixed_t) [2]i32 {
        const px: i32 = @intFromFloat(@floor(c.wl_fixed_to_double(x)));
        const py: i32 = @intFromFloat(@floor(c.wl_fixed_to_double(y)));
        const o = d.pointer_output orelse return .{ -1, -1 };
        if (d.pointer_on_panel) return .{ px, py };
        return .{ px - o.panel_pos[0], py - o.panel_pos[1] };
    }

    /// Records where the pointer is in the layout; returns whether it
    /// moved since it was last seen.
    fn track(d: *Display, x: c.wl_fixed_t, y: c.wl_fixed_t) bool {
        const o = d.pointer_output orelse return false;
        var at = [2]i32{
            o.x + @as(i32, @intFromFloat(@floor(c.wl_fixed_to_double(x)))),
            o.y + @as(i32, @intFromFloat(@floor(c.wl_fixed_to_double(y)))),
        };
        if (d.pointer_on_panel) {
            at[0] += o.panel_pos[0];
            at[1] += o.panel_pos[1];
        }
        const last = d.pointer_at;
        d.pointer_at = at;
        return if (last) |p| p[0] != at[0] or p[1] != at[1] else false;
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.cursor_serial = serial;
        if (d.cursor_device) |dev| c.wp_cursor_shape_device_v1_set_shape(dev, serial, @intFromEnum(d.cursor_shape));
        d.pointer_output = d.outputOf(surface);
        d.pointer_on_panel = if (d.pointer_output) |o| o.panel.surface == surface else false;
        const moved = d.track(x, y);
        const p = d.panelPoint(x, y);
        d.send(if (moved) .{ .motion = .{ .x = p[0], .y = p[1] } } else .{ .enter = .{ .x = p[0], .y = p[1] } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.pointer_output = null;
        d.send(.leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        _ = d.track(x, y);
        const p = d.panelPoint(x, y);
        d.send(.{ .motion = .{ .x = p[0], .y = p[1] } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            d.send(.{ .press = .{ .button = button, .time = time } });
        } else d.send(.{ .release = button });
    }

    fn onPointerAxis(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32, _: c.wl_fixed_t) callconv(.c) void {}
    fn onPointerFrame(_: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {}
    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {}
    fn onAxisDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(d.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (d.xkb_state) |s| c.xkb_state_unref(s);
        if (d.keymap) |k| c.xkb_keymap_unref(k);
        d.keymap = keymap;
        d.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {}

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.setRepeat(0);
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            d.keyEvent(key);
            const repeats = if (d.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            d.setRepeat(if (repeats) key else 0);
        } else if (key == d.repeat_key) {
            d.setRepeat(0);
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const st = d.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        d.mods = .{ .shift = active(st, c.XKB_MOD_NAME_SHIFT), .ctrl = active(st, c.XKB_MOD_NAME_CTRL), .alt = active(st, c.XKB_MOD_NAME_ALT) };
        d.send(.modifiers);
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.repeat_rate = rate;
        d.repeat_delay = delay;
    }

    /// Sends a key with its text, then wipes the text: it may be part of
    /// the password.
    fn keyEvent(d: *Display, key: u32) void {
        const st = d.xkb_state orelse return;
        const code = key + 8;
        const sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &utf8);
        const n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        d.send(.{ .key = .{ .sym = sym, .mods = d.mods, .utf8 = utf8[0..len] } });
    }

    fn repeatFired(d: *Display) void {
        var expirations: u64 = 0;
        if (c.read(d.repeat_fd, &expirations, 8) != 8) return;
        if (d.repeat_key == 0) return;
        d.keyEvent(d.repeat_key);
    }

    fn setRepeat(d: *Display, key: u32) void {
        d.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and d.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(d.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(d.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, d.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(d.repeat_fd, 0, &spec, null);
    }
};


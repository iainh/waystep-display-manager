//! The login screen's background: the workspace background of the login
//! screen's own WayStep, drawn with WayStep's code (toolkit.wsback)
//! across the whole output layout, then cut into each output's part and
//! blurred, as waystep-lock draws its background.
//!
//! Decoding and scaling a large picture takes about a second, so each
//! render runs on a thread of its own. Until it finishes, the screens show
//! a plain colour: the background's own for a solid one, else dark grey.
//! Only the newest request's result is kept; when it is ready, `wake_fd`
//! is written.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const PropList = toolkit.proplist.PropList;
const Store = @import("store.zig").Store;
const blur = @import("blur.zig");

const gpa = std.heap.c_allocator;

/// How many times the picture is shrunk before it is blurred, and the
/// blur's standard deviation in logical pixels.
const shrink_factor = 4;
const sigma = 20;
/// The plain colour (XRGB8888) shown for a background that is not solid.
const dark_grey: u32 = 0xff303030;

/// An output's place in the layout, in logical pixels, and what names it.
pub const Area = struct { id: u32, x: i32, y: i32, w: i32, h: i32 };
pub const Result = struct { id: u32, image: blur.Blurred };

pub const Background = struct {
    /// The texture shown, if there is one.
    texture: ?*PropList,
    /// The plain colour, XRGB8888.
    colour: u32,
    /// Read on the main thread, then only read by the workers.
    pixmap_path: []const u8,
    env: *const std.process.Environ.Map,
    home: []const u8,
    wake_fd: c_int,
    mutex: c.pthread_mutex_t = undefined,
    serial: u64 = 0,
    results: ?std.ArrayList(Result) = null,

    pub fn init(b: *Background, store: *Store, wake_fd: c_int) void {
        const tex = currentTexture(store);
        b.* = .{
            .texture = tex,
            .colour = plainColour(tex),
            .pixmap_path = store.pixmapPath() catch "",
            .env = store.env,
            .home = store.home(),
            .wake_fd = wake_fd,
        };
        _ = c.pthread_mutex_init(&b.mutex, null);
    }

    /// Renders the background for `areas` on a new thread, superseding
    /// any render still running.
    pub fn request(b: *Background, areas: []const Area) void {
        const tex = b.texture orelse return;
        if (areas.len == 0) return;
        const copy = tex.deepCopy(gpa) catch return;
        const owned = gpa.dupe(Area, areas) catch {
            copy.release();
            return;
        };
        const job = gpa.create(Job) catch {
            copy.release();
            gpa.free(owned);
            return;
        };
        _ = c.pthread_mutex_lock(&b.mutex);
        b.serial += 1;
        job.* = .{ .b = b, .serial = b.serial, .texture = copy, .areas = owned };
        _ = c.pthread_mutex_unlock(&b.mutex);
        const t = std.Thread.spawn(.{}, work, .{job}) catch return job.deinit();
        t.detach();
    }

    /// The newest render's blurred outputs once it has finished, the
    /// first time they are asked for. The caller owns them.
    pub fn take(b: *Background) ?std.ArrayList(Result) {
        _ = c.pthread_mutex_lock(&b.mutex);
        defer _ = c.pthread_mutex_unlock(&b.mutex);
        const r = b.results;
        b.results = null;
        return r;
    }
};

pub fn freeResults(list: *std.ArrayList(Result)) void {
    for (list.items) |r| r.image.deinit(gpa);
    list.deinit(gpa);
}

/// One render; the worker thread owns it.
const Job = struct {
    b: *Background,
    serial: u64,
    /// A deep copy: property lists count references without atomics.
    texture: *PropList,
    areas: []Area,

    fn deinit(j: *Job) void {
        j.texture.release();
        gpa.free(j.areas);
        gpa.destroy(j);
    }

    /// texture.ImageLoader: the file on the PixmapPath, decoded.
    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const j: *const Job = @ptrCast(@alignCast(ctx));
        const b = j.b;
        const found = (toolkit.tools.common.findFile(gpa, b.env, b.home, b.pixmap_path, file) catch return null) orelse return null;
        defer gpa.free(found);
        const path = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(path);
        return raster.loadImage(alloc, path, .{}) catch null;
    }
};

fn work(job: *Job) void {
    defer job.deinit();
    var results: std.ArrayList(Result) = .empty;
    render(job, &results);
    const b = job.b;
    _ = c.pthread_mutex_lock(&b.mutex);
    if (job.serial == b.serial) {
        if (b.results) |*old| freeResults(old);
        b.results = results;
    } else freeResults(&results);
    _ = c.pthread_mutex_unlock(&b.mutex);
    const one: u64 = 1;
    _ = c.write(b.wake_fd, &one, 8);
}

/// The texture across the layout, as WayStep draws it with each output a
/// head, then each output's part blurred.
fn render(job: *Job, out: *std.ArrayList(Result)) void {
    var x0: i32 = std.math.maxInt(i32);
    var y0: i32 = std.math.maxInt(i32);
    var x1: i32 = std.math.minInt(i32);
    var y1: i32 = std.math.minInt(i32);
    for (job.areas) |a| {
        x0 = @min(x0, a.x);
        y0 = @min(y0, a.y);
        x1 = @max(x1, a.x + a.w);
        y1 = @max(y1, a.y + a.h);
    }
    if (x1 <= x0 or y1 <= y0) return;
    const heads = gpa.alloc(toolkit.wsback.Rect, job.areas.len) catch return;
    defer gpa.free(heads);
    for (heads, job.areas) |*h, a| h.* = .{ .x = a.x - x0, .y = a.y - y0, .width = a.w, .height = a.h };
    // Nearest-pixel scaling: the blur hides the difference, and it is
    // several times faster than SmoothWorkspaceBack's filter.
    const img = toolkit.wsback.render(gpa, job.texture, .{
        .width = @intCast(x1 - x0),
        .height = @intCast(y1 - y0),
        .heads = heads,
        .smooth = false,
        .loader = .{ .ctx = job, .load = Job.load },
    }) orelse return;
    defer img.release();
    const ch: usize = img.channels();
    const stride = @as(usize, img.width) * ch;
    for (job.areas) |a| {
        const ox: u32 = @intCast(a.x - x0);
        const oy: u32 = @intCast(a.y - y0);
        if (ox >= img.width or oy >= img.height) continue;
        const w = @min(@as(u32, @intCast(a.w)), img.width - ox);
        const h = @min(@as(u32, @intCast(a.h)), img.height - oy);
        if (w == 0 or h == 0) continue;
        const start = @as(usize, oy) * stride + @as(usize, ox) * ch;
        const blurred = blur.blur(gpa, img.data[start..], stride, ch, w, h, shrink_factor, sigma) catch continue;
        out.append(gpa, .{ .id = a.id, .image = blurred }) catch blurred.deinit(gpa);
    }
}

/// The background WayStep shows: the current workspace's
/// WorkspaceSpecificBack entry when it has one, else WorkspaceBack.
fn currentTexture(store: *Store) ?*PropList {
    if (currentWorkspace(store.env)) |n| if (store.read("WindowMaker", "WorkspaceSpecificBack")) |sp| {
        defer sp.release();
        if (sp.isArray()) if (sp.at(n - 1)) |t| if (t.isArray() and t.count() > 0) return t.retain();
    };
    return store.read("WindowMaker", "WorkspaceBack");
}

/// A solid texture's colour, else dark grey.
fn plainColour(tex: ?*PropList) u32 {
    const t = tex orelse return dark_grey;
    if (!t.isArray()) return dark_grey;
    const kind = (t.at(0) orelse return dark_grey).getString() orelse return dark_grey;
    if (!std.ascii.eqlIgnoreCase(kind, "solid")) return dark_grey;
    const name = (t.at(1) orelse return dark_grey).getString() orelse return dark_grey;
    const col = raster.parseColor(name) orelse return dark_grey;
    return 0xff000000 | @as(u32, col.red) << 16 | @as(u32, col.green) << 8 | col.blue;
}

/// The current workspace, 1-based, from WayStep's control socket
/// ($WAYSTEP_SOCKET, else $XDG_RUNTIME_DIR/waystep-$WAYLAND_DISPLAY.sock),
/// as `waystepctl workspace` prints it: "N NAME". Null when WayStep does
/// not answer within a second.
fn currentWorkspace(env: *const std.process.Environ.Map) ?usize {
    var addr = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const path = if (env.get("WAYSTEP_SOCKET")) |p|
        std.fmt.bufPrint(&addr.sun_path, "{s}", .{p}) catch return null
    else blk: {
        const rt = env.get("XDG_RUNTIME_DIR") orelse return null;
        const wd = env.get("WAYLAND_DISPLAY") orelse return null;
        break :blk std.fmt.bufPrint(&addr.sun_path, "{s}/waystep-{s}.sock", .{ rt, wd }) catch return null;
    };
    if (path.len >= addr.sun_path.len) return null;
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return null;
    const cmd = "workspace\n";
    if (c.write(fd, cmd, cmd.len) != cmd.len) return null;
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        var pfd: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 1000) <= 0) return null;
        const r = c.read(fd, &buf[n], buf.len - n);
        if (r <= 0) break;
        n += @intCast(r);
        if (std.mem.indexOfScalar(u8, buf[0..n], '\n') != null) break;
    }
    const line = buf[0..n];
    const end = std.mem.indexOfAny(u8, line, " \n") orelse return null;
    const ws = std.fmt.parseInt(usize, line[0..end], 10) catch return null;
    return if (ws >= 1) ws else null;
}

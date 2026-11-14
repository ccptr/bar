//! shm pools, double buffers and surfaces.
//!
//! Each surface owns two buffers carved from one shared memfd pool. Drawing reuses the
//! most recently committed buffer when the compositor has released it (its content is
//! current, so nothing needs copying); otherwise it takes the other buffer and first
//! copies forward the region that went stale while it was busy. Only damaged rectangles
//! are sent with `damage_buffer`.
const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const render = @import("render.zig");
const sys = @import("sys.zig");
const anim = @import("anim.zig");

pub const Box = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn empty(b: Box) bool {
        return b.w <= 0 or b.h <= 0;
    }

    pub fn join(a: Box, b: Box) Box {
        if (a.empty()) return b;
        if (b.empty()) return a;
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        const x1 = @max(a.x + a.w, b.x + b.w);
        const y1 = @max(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn clip(a: Box, w: i32, h: i32) Box {
        const x0 = @max(a.x, 0);
        const y0 = @max(a.y, 0);
        const x1 = @min(a.x + a.w, w);
        const y1 = @min(a.y + a.h, h);
        if (x1 <= x0 or y1 <= y0) return .{};
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

pub const Pool = struct {
    fd: sys.fd_t = -1,
    data: [*]u8 = undefined,
    size: usize = 0,
    used: usize = 0,
    wl: ?*c.struct_wl_shm_pool = null,

    pub fn init(shm: *c.struct_wl_shm, size: usize) !Pool {
        const fd: sys.fd_t = @intCast(try sys.check(linux.memfd_create("bar-shm", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING)));
        errdefer sys.close(fd);
        _ = try sys.check(linux.ftruncate(fd, @intCast(size)));
        const addr = try sys.check(linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0));
        const wl = c.wl_shm_create_pool(shm, fd, @intCast(size)) orelse return error.Wayland;
        return .{ .fd = fd, .data = @ptrFromInt(addr), .size = size, .wl = wl };
    }

    pub fn deinit(self: *Pool) void {
        if (self.wl) |p| c.wl_shm_pool_destroy(p);
        if (self.size > 0) _ = linux.munmap(self.data, self.size);
        sys.close(self.fd);
        self.* = .{};
    }

    /// Carve a buffer (load time only).
    pub fn buffer(self: *Pool, w: i32, h: i32, opaque_fmt: bool) !Buffer {
        const stride: u32 = @intCast(w * 4);
        const bytes: usize = @as(usize, stride) * @as(usize, @intCast(h));
        if (self.used + bytes > self.size) return error.PoolFull;
        const off = self.used;
        self.used += std.mem.alignForward(usize, bytes, 64);
        const fmt: u32 = if (opaque_fmt) c.WL_SHM_FORMAT_XRGB8888 else c.WL_SHM_FORMAT_ARGB8888;
        const wlb = c.wl_shm_pool_create_buffer(self.wl, @intCast(off), w, h, @intCast(stride), fmt) orelse return error.Wayland;
        const px: [*]u32 = @ptrCast(@alignCast(self.data + off));
        return .{ .wl = wlb, .cv = try render.Canvas.init(px, w, h, stride, opaque_fmt) };
    }
};

pub const Buffer = struct {
    wl: *c.struct_wl_buffer,
    cv: render.Canvas,
    busy: bool = false,

    fn deinit(self: *Buffer) void {
        c.wl_buffer_destroy(self.wl);
        self.cv.deinit();
    }
};

fn onRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
    const b: *Buffer = @ptrCast(@alignCast(data));
    b.busy = false;
}
const buffer_listener: c.struct_wl_buffer_listener = .{ .release = onRelease };

pub const max_damage = 12;

pub const Surface = struct {
    wl: *c.struct_wl_surface,
    sub: ?*c.struct_wl_subsurface = null,
    viewport: ?*c.struct_wp_viewport = null,
    bufs: [2]Buffer,
    front: u1 = 0,
    stale: [2]Box,
    /// Buffer size (capacity).
    w: i32,
    h: i32,
    /// Visible (viewport) width in buffer pixels; == w for surfaces without a viewport.
    vis_w: i32,
    scale: i32 = 1,
    mapped: bool = false,
    /// Damage accumulated for the next commit (buffer coordinates).
    damage: [max_damage]Box = undefined,
    n_damage: u8 = 0,
    /// The buffer being drawn this flush (acquired), if any.
    cur: ?u1 = null,
    frame_cb: ?*c.struct_wl_callback = null,
    /// Commit pending without a new buffer (frame request / position change).
    needs_commit: bool = false,
    /// A frame callback arrived and the fps cap allows rendering in this flush.
    frame_due: bool = false,
    pacer: anim.Pacer = .init(30),
    /// Owner tag (the Bar).
    user: usize = 0,
    // Stats (for measurements).
    commits: u64 = 0,

    pub fn init(self: *Surface, wl: *c.struct_wl_surface, pool: *Pool, w: i32, h: i32, opaque_fmt: bool) !void {
        self.* = .{
            .wl = wl,
            .bufs = .{ try pool.buffer(w, h, opaque_fmt), try pool.buffer(w, h, opaque_fmt) },
            .stale = .{ .{ .w = w, .h = h }, .{ .w = w, .h = h } },
            .w = w,
            .h = h,
            .vis_w = w,
        };
        for (&self.bufs) |*b| _ = c.wl_buffer_add_listener(b.wl, &buffer_listener, b);
    }

    pub fn deinit(self: *Surface) void {
        if (self.frame_cb) |cb| c.wl_callback_destroy(cb);
        for (&self.bufs) |*b| b.deinit();
        if (self.viewport) |v| c.wp_viewport_destroy(v);
        if (self.sub) |s| c.wl_subsurface_destroy(s);
        c.wl_surface_destroy(self.wl);
    }

    /// Get a canvas to draw into for this flush. Returns null if both buffers are busy
    /// (the caller retries after a release). Idempotent within a flush.
    pub fn acquire(self: *Surface) ?render.Canvas {
        if (self.cur) |i| return self.bufs[i].cv;
        const f = self.front;
        const idx: u1 = if (!self.bufs[f].busy) f else if (!self.bufs[1 - f].busy) 1 - f else return null;
        if (idx != f) {
            // Bring the back buffer up to date with what the front shows.
            const s = self.stale[idx].clip(self.w, self.h);
            if (!s.empty()) self.bufs[idx].cv.copyFrom(self.bufs[f].cv, s.x, s.y, s.w, s.h);
        }
        self.stale[idx] = .{};
        self.cur = idx;
        return self.bufs[idx].cv;
    }

    pub fn addDamage(self: *Surface, b: Box) void {
        const cb = b.clip(self.w, self.h);
        if (cb.empty()) return;
        if (self.n_damage == max_damage) {
            self.damage[max_damage - 1] = self.damage[max_damage - 1].join(cb);
            return;
        }
        self.damage[self.n_damage] = cb;
        self.n_damage += 1;
    }

    pub fn hasWork(self: *const Surface) bool {
        return self.cur != null or self.needs_commit;
    }

    /// Request a frame callback with the next commit.
    pub fn requestFrame(self: *Surface, listener: *const c.struct_wl_callback_listener, data: ?*anyopaque) void {
        if (self.frame_cb != null) return;
        self.frame_cb = c.wl_surface_frame(self.wl);
        _ = c.wl_callback_add_listener(self.frame_cb, listener, data);
        self.needs_commit = true;
    }

    /// Commit: attach the drawn buffer (if any) with its damage.
    pub fn commit(self: *Surface) void {
        if (self.cur) |idx| {
            const b = &self.bufs[idx];
            c.wl_surface_attach(self.wl, b.wl, 0, 0);
            var all: Box = .{};
            for (self.damage[0..self.n_damage]) |d| {
                c.wl_surface_damage_buffer(self.wl, d.x, d.y, d.w, d.h);
                all = all.join(d);
            }
            b.busy = true;
            self.front = idx;
            self.stale[1 - idx] = self.stale[1 - idx].join(all);
            self.mapped = true;
        }
        c.wl_surface_commit(self.wl);
        self.commits += 1;
        self.cur = null;
        self.n_damage = 0;
        self.needs_commit = false;
    }

    /// Unmap (subsurfaces only): attach null.
    pub fn unmap(self: *Surface) void {
        if (!self.mapped) return;
        c.wl_surface_attach(self.wl, null, 0, 0);
        c.wl_surface_commit(self.wl);
        self.mapped = false;
        // Content is gone from the compositor's view: next map must redraw fully.
        self.stale = .{ .{ .w = self.w, .h = self.h }, .{ .w = self.w, .h = self.h } };
    }
};

test "box join and clip" {
    const a: Box = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b: Box = .{ .x = 20, .y = 5, .w = 5, .h = 10 };
    const j = a.join(b);
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .w = 25, .h = 15 }, j);
    try std.testing.expectEqual(b, (Box{}).join(b));
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .w = 22, .h = 12 }, j.clip(22, 12));
    try std.testing.expect((Box{ .x = 30, .y = 0, .w = 5, .h = 5 }).clip(20, 20).empty());
}

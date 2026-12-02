//! The application: Wayland objects, outputs and their bars, layout, the render/commit
//! pass, frame callbacks, pointer input, actions, and (re)loading.
const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const builtin = @import("builtin");

const sys = @import("sys.zig");
const config = @import("config.zig");
const format = @import("format.zig");
const anim = @import("anim.zig");
const color = @import("color.zig");
const render = @import("render.zig");
const surface = @import("surface.zig");
const alloc_mod = @import("alloc.zig");
const M = @import("module.zig");
const sources = @import("sources.zig");

const Surface = surface.Surface;
const Box = surface.Box;
const Module = M.Module;

/// Global for C callbacks (single instance, single thread).
pub var app: *App = undefined;

pub const max_outputs = 8;

pub const Output = struct {
    wl: ?*c.struct_wl_output = null,
    global: u32 = 0,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    scale: i32 = 1,
    done: bool = false,
    bar: ?*Bar = null,

    pub fn name(self: *const Output) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const layout_mod = @import("layout.zig");
pub const Slot = layout_mod.Slot;

pub const Bar = struct {
    output: *Output,
    wl_surface: *c.struct_wl_surface,
    layer: *c.struct_zwlr_layer_surface_v1,
    /// Physical (buffer) size.
    w: i32 = 0,
    h: i32 = 0,
    scale: i32 = 1,
    configured: bool = false,
    ready: bool = false,
    pool: surface.Pool = .{},
    main: Surface = undefined,
    /// One per module in subsurface mode.
    pills: []Surface = &.{},
    slots: []Slot = &.{},
    /// Per-module "redraw on this bar" flag (layout moves, first frame).
    redraw: []bool = &.{},
    /// Main surface background needs a full repaint.
    full: bool = true,

    fn destroyBuffers(self: *Bar, gpa: std.mem.Allocator) void {
        if (!self.ready) return;
        for (self.pills) |*p| p.deinit();
        gpa.free(self.pills);
        self.pills = &.{};
        // The main surface's wl_surface belongs to the layer surface: free buffers only.
        if (self.main.frame_cb) |cb| c.wl_callback_destroy(cb);
        for (&self.main.bufs) |*b| {
            c.wl_buffer_destroy(b.wl);
            b.cv.deinit();
        }
        self.pool.deinit();
        self.ready = false;
    }
};

pub const PointerState = struct {
    bar: ?*Bar = null,
    x: i32 = 0,
    y: i32 = 0,
    hover: ?usize = null,
    serial: u32 = 0,
    /// Wheel notches (axis_value120 units) not yet turned into steps.
    wheel_acc: i32 = 0,
    /// Continuous scrolling (touchpad) distance not yet turned into steps.
    smooth_acc: f64 = 0,
    /// Vertical axis events of the current wl_pointer frame, applied on frame.
    frame_axis: f64 = 0,
    frame_has_axis: bool = false,
    frame_has_value120: bool = false,
};

pub const App = struct {
    counting: alloc_mod.Counting,
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    loaded: config.Loaded,
    config_path: ?[:0]const u8,
    config_path_explicit: bool = false,
    /// The global config a file with `.merge_global = true` is applied onto.
    global_config: ?config.Global = null,
    fonts_ready: bool = false,
    /// Output scale changed: reload at the end of this iteration.
    pending_reload: bool = false,
    /// Release startup-only memory after the next flush.
    trim_pending: bool = false,
    fonts: render.Fonts,
    paint: render.Paint = .{},
    modules: []Module = &.{},
    scale: i32 = 1,
    opaque_bg: bool = true,

    // Wayland
    display: *c.struct_wl_display,
    registry: ?*c.struct_wl_registry = null,
    compositor: ?*c.struct_wl_compositor = null,
    subcompositor: ?*c.struct_wl_subcompositor = null,
    shm: ?*c.struct_wl_shm = null,
    layer_shell: ?*c.struct_zwlr_layer_shell_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    cursor_mgr: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    seat: ?*c.struct_wl_seat = null,
    pointer: ?*c.struct_wl_pointer = null,
    cursor_dev: ?*c.struct_wp_cursor_shape_device_v1 = null,
    outputs: [max_outputs]Output = @splat(.{}),
    ptr: PointerState = .{},

    // Loop
    epoll: sys.Epoll,
    running: bool = true,
    now: u32 = 0,
    need_flush: bool = true,
    /// Set when something allocated legitimately (load, output change); resets the
    /// allocation baseline.
    rebuilt: bool = true,
    alloc_baseline: usize = 0,
    src: sources.Sources = .{},

    // Stats for measurement (logged on exit / SIGUSR1).
    stat_frames: u64 = 0,
    stat_frame_skips: u64 = 0,
    stat_renders: u64 = 0,

    pub fn ctx(self: *App) M.Ctx {
        return .{
            .fonts = &self.fonts,
            .now = self.now,
            .smooth = self.loaded.raw.animation.mode == .smooth,
            .anim = &self.loaded.raw.animation,
            .scale = self.scale,
        };
    }

    // ================================================================ setup

    pub fn init(self: *App, config_path: ?[:0]const u8, explicit: bool, global: ?config.Global) !void {
        app = self;
        self.* = .{
            .counting = undefined,
            .gpa = undefined,
            .arena = undefined,
            .loaded = undefined,
            .config_path = config_path,
            .config_path_explicit = explicit,
            .global_config = global,
            .fonts = undefined,
            .display = undefined,
            .epoll = undefined,
        };
        const backing = if (builtin.link_libc) std.heap.c_allocator else std.heap.page_allocator;
        self.counting = .{ .backing = backing };
        self.gpa = if (alloc_mod.enabled) self.counting.allocator() else backing;
        self.config_path = config_path;
        self.epoll = try sys.Epoll.init();

        sys.mark("main entered");
        _ = c.fcft_init(c.FCFT_LOG_COLORIZE_AUTO, false, c.FCFT_LOG_CLASS_WARNING);
        sys.mark("fcft_init");

        // Config first: a broken config at startup falls back to the defaults.
        self.arena = .init(self.gpa);
        self.loaded = self.loadConfig(self.arena.allocator()) catch blk: {
            sys.warn("using built-in defaults", .{});
            _ = self.arena.reset(.free_all);
            var d: config.Diag = .{};
            break :blk try config.defaults(self.arena.allocator(), &d);
        };

        sys.mark("config loaded");
        self.display = c.wl_display_connect(null) orelse {
            sys.err("cannot connect to the Wayland display", .{});
            return error.NoDisplay;
        };
        self.registry = c.wl_display_get_registry(self.display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, null);
        if (c.wl_display_roundtrip(self.display) < 0) return error.Wayland;
        if (self.compositor == null or self.shm == null or self.layer_shell == null or self.subcompositor == null) {
            sys.err("compositor lacks wl_compositor/wl_shm/wl_subcompositor/zwlr_layer_shell_v1", .{});
            return error.MissingGlobals;
        }
        if (self.viewporter == null and self.loaded.raw.animation.subsurfaces) {
            sys.warn("wp_viewporter missing: using a single surface", .{});
        }
        // Second roundtrip: output names/scales.
        if (c.wl_display_roundtrip(self.display) < 0) return error.Wayland;
        self.scale = self.maxScale();
        sys.mark("wayland globals + outputs");

        try self.buildResources();
        sys.mark("fonts + glyphs + modules");
        try self.src.init(self);
        sys.mark("sources");
        try self.epoll.add(c.wl_display_get_fd(self.display), @intFromEnum(sources.Tag.wayland));
        self.syncBars();
    }

    fn maxScale(self: *App) i32 {
        var s: i32 = 1;
        for (&self.outputs) |*o| if (o.wl != null) {
            s = @max(s, o.scale);
        };
        return s;
    }

    fn loadConfig(self: *App, arena: std.mem.Allocator) !config.Loaded {
        var d: config.Diag = .{};
        const path = self.config_path orelse return config.defaults(arena, &d);
        const src = sys.readFileAlloc(arena, path, 1 << 20) catch {
            if (self.config_path_explicit) {
                sys.err("cannot read config '{s}'", .{path});
                return error.ConfigRead;
            }
            return config.defaults(arena, &d);
        };
        const l = config.load(self.gpa, arena, path, src, self.global_config, &d) catch |e| {
            sys.err("{s}", .{d.msg});
            return e;
        };
        for (l.warnings) |w| sys.warn("{s}", .{w});
        return l;
    }

    /// Fonts, glyph cache, corner masks, modules. Called at load and reload.
    fn buildResources(self: *App) !void {
        const l = &self.loaded;
        self.opaque_bg = color.isOpaque(l.bar_bg);
        var fbuf: [512]u8 = undefined;
        self.fonts = try render.Fonts.init(l.font_regular, l.font_bold, l.font_fallbacks, @intCast(self.scale), &fbuf);
        sys.mark("  fonts opened");
        self.fonts.warm(l.glyphs);
        sys.mark("  glyph cache warmed");
        try self.paint.init();
        const a = self.arena.allocator();
        self.modules = try a.alloc(Module, l.modules.len);
        for (self.modules, l.modules, 0..) |*m, *spec, i| {
            m.* = Module.init(spec, @intCast(i), self.scale);
            try self.paint.addRadius(m.px(m.style().radius));
            if (spec.kind == .workspaces) try self.paint.addRadius(m.px(spec.spec.workspaces.hover_radius));
        }
        // Initial content (sources fill the rest as they connect).
        var cx = self.ctx();
        for (self.modules) |*m| {
            if (m.spec.kind == .clock) M.clock.update(m, &cx);
            if (sys.env("BAR_DEMO") != null and m.spec.kind == .submap) @import("demo.zig").fill(m, &cx);
            m.computeMaxWidth(&self.fonts);
        }
    }

    fn destroyResources(self: *App) void {
        self.paint.deinit();
        self.paint = .{};
        self.fonts.deinit();
    }

    /// SIGUSR2: re-parse and rebuild everything; on error keep the old config.
    pub fn reload(self: *App) void {
        self.rebuilt = true; // a reload attempt may allocate, even when it fails
        var new_arena: std.heap.ArenaAllocator = .init(self.gpa);
        const l = self.loadConfig(new_arena.allocator()) catch {
            sys.err("reload failed; keeping the previous configuration", .{});
            new_arena.deinit();
            return;
        };
        sys.info("reloading configuration", .{});
        self.src.deinit(self);
        for (&self.outputs) |*o| if (o.bar) |b| self.destroyBar(b);
        self.destroyResources();
        self.arena.deinit();
        self.arena = new_arena;
        self.loaded = l;
        self.ptr.hover = null;
        self.scale = self.maxScale();
        self.buildResources() catch |e| {
            sys.err("rebuild failed: {t}", .{e});
            self.running = false;
            return;
        };
        self.src.init(self) catch |e| sys.err("sources: {t}", .{e});
        self.syncBars();
        self.rebuilt = true;
        self.need_flush = true;
        self.trim_pending = true;
    }

    pub fn deinit(self: *App) void {
        self.src.deinit(self);
        for (&self.outputs) |*o| {
            if (o.bar) |b| self.destroyBar(b);
            if (o.wl) |w| c.wl_output_destroy(w);
        }
        if (self.cursor_dev) |d| c.wp_cursor_shape_device_v1_destroy(d);
        if (self.pointer) |p| c.wl_pointer_destroy(p);
        self.destroyResources();
        c.wl_display_disconnect(self.display);
        self.arena.deinit();
        c.fcft_fini();
    }

    // ================================================================ registry

    fn bindGlobal(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, want: u32, have: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, @min(want, have));
    }

    fn onGlobal(_: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const self = app;
        const iface = std.mem.span(iface_c);
        const eq = std.mem.eql;
        if (eq(u8, iface, "wl_compositor")) {
            self.compositor = @ptrCast(bindGlobal(reg, name, &c.wl_compositor_interface, 4, version));
        } else if (eq(u8, iface, "wl_subcompositor")) {
            self.subcompositor = @ptrCast(bindGlobal(reg, name, &c.wl_subcompositor_interface, 1, version));
        } else if (eq(u8, iface, "wl_shm")) {
            self.shm = @ptrCast(bindGlobal(reg, name, &c.wl_shm_interface, 1, version));
        } else if (eq(u8, iface, "zwlr_layer_shell_v1")) {
            self.layer_shell = @ptrCast(bindGlobal(reg, name, &c.zwlr_layer_shell_v1_interface, 4, version));
        } else if (eq(u8, iface, "wp_viewporter")) {
            self.viewporter = @ptrCast(bindGlobal(reg, name, &c.wp_viewporter_interface, 1, version));
        } else if (eq(u8, iface, "wp_cursor_shape_manager_v1")) {
            self.cursor_mgr = @ptrCast(bindGlobal(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1, version));
        } else if (eq(u8, iface, "wl_seat")) {
            if (self.seat == null) {
                self.seat = @ptrCast(bindGlobal(reg, name, &c.wl_seat_interface, 8, version));
                _ = c.wl_seat_add_listener(self.seat, &seat_listener, null);
            }
        } else if (eq(u8, iface, "wl_output")) {
            for (&self.outputs) |*o| if (o.wl == null) {
                o.* = .{ .global = name };
                o.wl = @ptrCast(bindGlobal(reg, name, &c.wl_output_interface, 4, version));
                _ = c.wl_output_add_listener(o.wl, &output_listener, o);
                break;
            };
        }
    }

    fn onGlobalRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
        const self = app;
        for (&self.outputs) |*o| if (o.wl != null and o.global == name) {
            if (o.bar) |b| self.destroyBar(b);
            c.wl_output_destroy(o.wl);
            o.* = .{};
            self.rebuilt = true;
        };
    }

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    // ================================================================ outputs

    fn onOutputGeometry(_: ?*anyopaque, _: ?*c.struct_wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
    fn onOutputMode(_: ?*anyopaque, _: ?*c.struct_wl_output, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}
    fn onOutputDescription(_: ?*anyopaque, _: ?*c.struct_wl_output, _: [*c]const u8) callconv(.c) void {}
    fn onOutputName(data: ?*anyopaque, _: ?*c.struct_wl_output, name_c: [*c]const u8) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        const n = std.mem.span(name_c);
        const len = @min(n.len, o.name_buf.len);
        @memcpy(o.name_buf[0..len], n[0..len]);
        o.name_len = len;
    }
    fn onOutputScale(data: ?*anyopaque, _: ?*c.struct_wl_output, factor: i32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        o.scale = @max(1, factor);
    }
    fn onOutputDone(data: ?*anyopaque, _: ?*c.struct_wl_output) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        o.done = true;
        const self = app;
        if (self.fonts_ready) {
            // A scale change needs fonts at the new scale: rebuild everything.
            if (self.maxScale() != self.scale) {
                sys.info("output scale changed to {d}: rebuilding", .{self.maxScale()});
                self.pending_reload = true;
                return;
            }
            self.syncBars();
        }
    }

    const output_listener: c.struct_wl_output_listener = .{
        .geometry = onOutputGeometry,
        .mode = onOutputMode,
        .done = onOutputDone,
        .scale = onOutputScale,
        .name = onOutputName,
        .description = onOutputDescription,
    };

    fn outputAllowed(self: *App, o: *const Output) bool {
        const list = self.loaded.raw.bar.outputs;
        if (list.len == 0) return true;
        for (list) |n| if (std.mem.eql(u8, n, o.name())) return true;
        return false;
    }

    /// Create bars for outputs that should have one.
    fn syncBars(self: *App) void {
        self.fonts_ready = true;
        for (&self.outputs) |*o| {
            if (o.wl == null or !o.done or o.bar != null) continue;
            if (!self.outputAllowed(o)) continue;
            self.createBar(o) catch |e| sys.err("cannot create bar on {s}: {t}", .{ o.name(), e });
        }
    }

    // ================================================================ bars

    fn createBar(self: *App, o: *Output) !void {
        const cfg = &self.loaded.raw.bar;
        const b = try self.gpa.create(Bar);
        errdefer self.gpa.destroy(b);
        const wl_surf = c.wl_compositor_create_surface(self.compositor) orelse return error.Wayland;
        const layer: u32 = switch (cfg.layer) {
            .background => c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND,
            .bottom => c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
            .top => c.ZWLR_LAYER_SHELL_V1_LAYER_TOP,
            .overlay => c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
        };
        var ns_buf: [64]u8 = undefined;
        const ns = std.fmt.bufPrintSentinel(&ns_buf, "{s}", .{cfg.namespace}, 0) catch "bar";
        const ls = c.zwlr_layer_shell_v1_get_layer_surface(self.layer_shell, wl_surf, o.wl, layer, ns.ptr) orelse return error.Wayland;
        b.* = .{ .output = o, .wl_surface = wl_surf, .layer = ls };
        const edge: u32 = if (cfg.position == .top) c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP else c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM;
        c.zwlr_layer_surface_v1_set_anchor(ls, edge | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
        c.zwlr_layer_surface_v1_set_size(ls, 0, cfg.height);
        c.zwlr_layer_surface_v1_set_exclusive_zone(ls, if (cfg.exclusive) @as(i32, cfg.height) else 0);
        c.zwlr_layer_surface_v1_set_margin(ls, cfg.margin.top, cfg.margin.right, cfg.margin.bottom, cfg.margin.left);
        c.zwlr_layer_surface_v1_set_keyboard_interactivity(ls, 0);
        _ = c.zwlr_layer_surface_v1_add_listener(ls, &layer_listener, b);
        c.wl_surface_commit(wl_surf);
        o.bar = b;
        self.rebuilt = true;
    }

    fn destroyBar(self: *App, b: *Bar) void {
        if (self.ptr.bar == b) {
            self.ptr.bar = null;
            self.ptr.hover = null;
        }
        b.destroyBuffers(self.gpa);
        if (b.slots.len > 0) self.gpa.free(b.slots);
        if (b.redraw.len > 0) self.gpa.free(b.redraw);
        c.zwlr_layer_surface_v1_destroy(b.layer);
        c.wl_surface_destroy(b.wl_surface);
        b.output.bar = null;
        self.gpa.destroy(b);
        self.rebuilt = true;
    }

    fn onConfigure(data: ?*anyopaque, ls: ?*c.struct_zwlr_layer_surface_v1, serial: u32, w: u32, h: u32) callconv(.c) void {
        const b: *Bar = @ptrCast(@alignCast(data));
        const self = app;
        c.zwlr_layer_surface_v1_ack_configure(ls, serial);
        const s = self.scale;
        const pw: i32 = @as(i32, @intCast(w)) * s;
        const ph: i32 = @as(i32, @intCast(if (h == 0) self.loaded.raw.bar.height else h)) * s;
        b.configured = true;
        if (b.ready and pw == b.w and ph == b.h and b.scale == s) {
            // Nothing changed; a commit is still required after ack.
            b.main.needs_commit = true;
            self.need_flush = true;
            return;
        }
        b.destroyBuffers(self.gpa);
        b.w = pw;
        b.h = ph;
        b.scale = s;
        self.buildBar(b) catch |e| {
            sys.err("cannot allocate bar buffers: {t}", .{e});
            return;
        };
        self.rebuilt = true;
        self.need_flush = true;
    }

    fn onClosed(data: ?*anyopaque, _: ?*c.struct_zwlr_layer_surface_v1) callconv(.c) void {
        const b: *Bar = @ptrCast(@alignCast(data));
        app.destroyBar(b);
    }

    const layer_listener: c.struct_zwlr_layer_surface_v1_listener = .{ .configure = onConfigure, .closed = onClosed };

    fn useSubsurfaces(self: *const App) bool {
        return self.loaded.raw.animation.subsurfaces and self.viewporter != null;
    }

    fn buildBar(self: *App, b: *Bar) !void {
        const sub = self.useSubsurfaces();
        const pill_h = self.pillHeightPx();
        var size: usize = 2 * @as(usize, @intCast(b.w * b.h * 4)) + 128;
        if (sub) for (self.modules) |*m| {
            size += 2 * @as(usize, @intCast(@max(m.max_w, 1) * pill_h * 4)) + 256;
        };
        b.pool = try surface.Pool.init(self.shm.?, size);
        try b.main.init(b.wl_surface, &b.pool, b.w, b.h, self.opaque_bg);
        b.main.user = @intFromPtr(b);
        b.main.pacer = .init(self.loaded.raw.animation.fps);
        c.wl_surface_set_buffer_scale(b.wl_surface, b.scale);
        if (self.opaque_bg) self.setOpaque(b.wl_surface, @divTrunc(b.w, b.scale), @divTrunc(b.h, b.scale));

        if (b.slots.len != self.modules.len) {
            if (b.slots.len > 0) self.gpa.free(b.slots);
            if (b.redraw.len > 0) self.gpa.free(b.redraw);
            b.slots = try self.gpa.alloc(Slot, self.modules.len);
            b.redraw = try self.gpa.alloc(bool, self.modules.len);
        }
        @memset(b.slots, .{});
        @memset(b.redraw, true);

        if (sub) {
            b.pills = try self.gpa.alloc(Surface, self.modules.len);
            const empty = c.wl_compositor_create_region(self.compositor);
            defer c.wl_region_destroy(empty);
            for (b.pills, self.modules) |*p, *m| {
                const ws = c.wl_compositor_create_surface(self.compositor) orelse return error.Wayland;
                try p.init(ws, &b.pool, @max(m.max_w, 1), pill_h, self.opaque_bg);
                p.user = @intFromPtr(b);
                p.pacer = .init(self.loaded.raw.animation.fps);
                p.sub = c.wl_subcompositor_get_subsurface(self.subcompositor, ws, b.wl_surface);
                c.wl_subsurface_set_desync(p.sub);
                p.viewport = c.wp_viewporter_get_viewport(self.viewporter, ws);
                // Pointer events go to the main surface (one coordinate space for hit tests).
                c.wl_surface_set_input_region(ws, empty);
                p.vis_w = 0;
            }
        }
        b.full = true;
        b.ready = true;
    }

    fn setOpaque(self: *App, s: *c.struct_wl_surface, w: i32, h: i32) void {
        const r = c.wl_compositor_create_region(self.compositor);
        c.wl_region_add(r, 0, 0, w, h);
        c.wl_surface_set_opaque_region(s, r);
        c.wl_region_destroy(r);
    }

    pub fn pillHeightPx(self: *const App) i32 {
        return @as(i32, self.loaded.raw.pill.height) * self.scale;
    }

    /// Pill row offset inside the bar (physical px).
    fn pillY(self: *const App, b: *const Bar) i32 {
        const cfg = &self.loaded.raw;
        const m: i32 = @as(i32, cfg.pill.margin) * self.scale;
        return if (cfg.bar.position == .top) m else b.h - m - self.pillHeightPx();
    }

    // ================================================================ layout

    fn layout(self: *App, b: *Bar) void {
        const s = self.scale;
        const cfg = &self.loaded.raw;
        const edge: i32 = @as(i32, cfg.bar.edge_padding) * s;
        const gap: i32 = @as(i32, cfg.pill.gap) * s;
        var items: [64]layout_mod.Item = undefined;
        var new: [64]Slot = undefined;
        const n = self.modules.len;
        for (self.modules, 0..) |*m, i| {
            items[i] = .{ .side = m.spec.side, .visible = m.visible, .w = m.widthNow(self.now), .h = m.px(@as(i32, m.style().height)) };
        }
        layout_mod.compute(items[0..n], .{ .bar_w = b.w, .edge = edge, .gap = gap, .row_y = self.pillY(b), .row_h = self.pillHeightPx() }, new[0..n]);

        const sub = self.useSubsurfaces();
        var main_damage: Box = .{};
        for (0..n) |k| {
            const old = b.slots[k];
            const nw = new[k];
            const moved = old.x != nw.x or old.y != nw.y;
            const resized = old.w != nw.w;
            const vis_changed = old.visible != nw.visible;
            if (!moved and !resized and !vis_changed) continue;
            if (sub) {
                const p = &b.pills[k];
                if (!nw.visible) {
                    p.unmap();
                } else {
                    if (moved or vis_changed or !p.mapped) {
                        c.wl_subsurface_set_position(p.sub, @divTrunc(nw.x, s), @divTrunc(nw.y, s));
                        b.main.needs_commit = true;
                    }
                    if (resized or vis_changed or !p.mapped) {
                        const vw = @min(nw.w, p.w);
                        c.wp_viewport_set_source(p.viewport, 0, 0, c.wl_fixed_from_int(vw), c.wl_fixed_from_int(nw.h));
                        c.wp_viewport_set_destination(p.viewport, @divTrunc(vw, s), @divTrunc(nw.h, s));
                        p.vis_w = vw;
                        if (self.opaque_bg) self.setOpaque(p.wl, @divTrunc(vw, s), @divTrunc(nw.h, s));
                        b.redraw[k] = true;
                    }
                }
            } else {
                // Single surface: clear the old rectangle, redraw the module at its new place.
                if (old.visible) main_damage = main_damage.join(.{ .x = old.x, .y = old.y, .w = old.w, .h = old.h });
                if (nw.visible) b.redraw[k] = true;
            }
            b.slots[k] = nw;
        }
        if (!main_damage.empty()) {
            if (b.main.acquire()) |cv| {
                self.paint.rect(cv, main_damage.x, main_damage.y, main_damage.w, main_damage.h, self.loaded.bar_bg);
                b.main.addDamage(main_damage);
                // Anything overlapping the cleared area must be redrawn.
                for (0..n) |k| {
                    const sl = b.slots[k];
                    if (!sl.visible) continue;
                    if (sl.x < main_damage.x + main_damage.w and sl.x + sl.w > main_damage.x) b.redraw[k] = true;
                }
            }
        }
    }

    // ================================================================ render pass

    /// Draw and commit everything that changed. Called once per loop iteration.
    pub fn flush(self: *App) void {
        if (!self.need_flush) return;
        self.need_flush = false;
        const sub = self.useSubsurfaces();
        const bar_bg = self.loaded.bar_bg;

        for (&self.outputs) |*o| {
            const b = o.bar orelse continue;
            if (!b.ready) continue;

            if (b.full) {
                if (b.main.acquire()) |cv| {
                    self.paint.rect(cv, 0, 0, b.w, b.h, bar_bg);
                    const bw: i32 = @as(i32, self.loaded.raw.bar.border.width) * self.scale;
                    if (bw > 0) {
                        const y = if (self.loaded.raw.bar.position == .top) b.h - bw else 0;
                        self.paint.rect(cv, 0, y, b.w, bw, self.loaded.border_color);
                    }
                    b.main.addDamage(.{ .w = b.w, .h = b.h });
                    b.full = false;
                    @memset(b.redraw, true);
                    if (!sub) @memset(b.slots, .{});
                }
            }

            self.layout(b);

            for (self.modules, 0..) |*m, k| {
                const sl = b.slots[k];
                if (!sl.visible) continue;
                const surf = if (sub) &b.pills[k] else &b.main;
                const need = m.content_dirty or b.redraw[k] or (surf.frame_due and m.animating());
                if (!need) continue;
                const cv = surf.acquire() orelse {
                    // Both buffers busy: keep this bar's redraw flag (content_dirty is
                    // cleared below) and retry after the compositor releases one.
                    b.redraw[k] = true;
                    self.need_flush = true;
                    continue;
                };
                if (sub) {
                    m.draw(&self.paint, &self.fonts, cv, 0, 0, sl.w, sl.h, bar_bg, self.now);
                    surf.addDamage(.{ .w = sl.w, .h = sl.h });
                } else {
                    m.draw(&self.paint, &self.fonts, cv, sl.x, sl.y, sl.w, sl.h, bar_bg, self.now);
                    surf.addDamage(.{ .x = sl.x, .y = sl.y, .w = sl.w, .h = sl.h });
                }
                b.redraw[k] = false;
                self.stat_renders += 1;
            }
        }

        // Advance tweens; keep frame callbacks going only while something moves.
        for (self.modules, 0..) |*m, k| {
            m.content_dirty = false;
            if (!m.step(self.now)) continue;
            for (&self.outputs) |*o| {
                const b = o.bar orelse continue;
                if (!b.ready or !b.slots[k].visible) continue;
                const surf = if (sub) &b.pills[k] else &b.main;
                surf.requestFrame(&frame_listener, surf);
            }
        }

        for (&self.outputs) |*o| {
            const b = o.bar orelse continue;
            if (!b.ready) continue;
            if (sub) for (b.pills) |*p| {
                p.frame_due = false;
                if (p.hasWork()) p.commit();
            };
            b.main.frame_due = false;
            if (b.main.hasWork() or b.main.n_damage > 0) b.main.commit();
        }
    }

    fn onFrame(data: ?*anyopaque, cb: ?*c.struct_wl_callback, time: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        const self = app;
        c.wl_callback_destroy(cb);
        s.frame_cb = null;
        if (self.stat_frames == 0 and sys.env("BAR_TIMING") != null) {
            const mono: u32 = @truncate(sys.monotonicMs());
            sys.info("frame time {d} vs CLOCK_MONOTONIC {d} (diff {d} ms)", .{ time, mono, @as(i32, @bitCast(mono -% time)) });
        }
        self.now = time;
        self.stat_frames += 1;
        if (s.pacer.shouldRender(time)) {
            s.frame_due = true;
            self.need_flush = true;
        } else {
            // Too early for the fps cap: ask again without rendering.
            self.stat_frame_skips += 1;
            s.requestFrame(&frame_listener, s);
            s.commit();
        }
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrame };

    /// Called by sources/modules when content changed outside a frame callback.
    pub fn touch(self: *App) void {
        self.need_flush = true;
    }

    /// Update `now` for event-driven changes (not in a frame callback).
    pub fn tick(self: *App) void {
        self.now = @truncate(sys.monotonicMs());
    }

    pub fn logStats(self: *App) void {
        var commits: u64 = 0;
        for (&self.outputs) |*o| if (o.bar) |b| if (b.ready) {
            commits += b.main.commits;
            for (b.pills) |*p| commits += p.commits;
        };
        sys.info("stats: frame callbacks {d} (skipped by fps cap {d}), module renders {d}, commits {d}", .{ self.stat_frames, self.stat_frame_skips, self.stat_renders, commits });
    }

    /// Test hook: toggle hover on the module named by BAR_TEST_HOVER (default "cpu").
    pub fn testHover(self: *App) void {
        const name = sys.env("BAR_TEST_HOVER") orelse "cpu";
        self.tick();
        var cx = self.ctx();
        for (self.modules, 0..) |*m, i| if (std.mem.eql(u8, m.spec.name, name)) {
            m.setHover(&cx, !m.hovered);
            if (m.spec.kind == .disk) self.src.diskHover(self, i, !m.st.disk.hovered);
            self.need_flush = true;
        };
    }

    /// Test hook: run an action slot (3 = scroll up, 4 = scroll down) of BAR_TEST_HOVER.
    pub fn testAction(self: *App, slot: usize) void {
        const name = sys.env("BAR_TEST_HOVER") orelse "cpu";
        for (self.modules) |*m| if (std.mem.eql(u8, m.spec.name, name)) self.runAction(m, m.spec.actions[slot]);
    }

    // ================================================================ input

    fn onSeatCaps(_: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const self = app;
        const has = (caps & c.WL_SEAT_CAPABILITY_POINTER) != 0;
        if (has and self.pointer == null) {
            self.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(self.pointer, &pointer_listener, null);
            if (self.cursor_mgr) |mgr| self.cursor_dev = c.wp_cursor_shape_manager_v1_get_pointer(mgr, self.pointer);
        } else if (!has and self.pointer != null) {
            if (self.cursor_dev) |d| c.wp_cursor_shape_device_v1_destroy(d);
            self.cursor_dev = null;
            c.wl_pointer_release(self.pointer);
            self.pointer = null;
        }
    }
    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}
    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onSeatCaps, .name = onSeatName };

    fn barForSurface(self: *App, s: ?*c.struct_wl_surface) ?*Bar {
        for (&self.outputs) |*o| if (o.bar) |b| if (b.wl_surface == s) return b;
        return null;
    }

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, s: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const self = app;
        self.ptr.bar = self.barForSurface(s);
        self.ptr.serial = serial;
        if (self.cursor_dev) |d| c.wp_cursor_shape_device_v1_set_shape(d, serial, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
        self.pointerMoved(x, y);
    }
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const self = app;
        self.setHover(null, 0);
        self.ptr.bar = null;
        self.ptr.wheel_acc = 0;
        self.ptr.smooth_acc = 0;
    }
    fn onMotion(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        app.pointerMoved(x, y);
    }

    fn pointerMoved(self: *App, x: c.wl_fixed_t, y: c.wl_fixed_t) void {
        self.ptr.x = @divTrunc(x * self.scale, 256);
        self.ptr.y = @divTrunc(y * self.scale, 256);
        const hit = self.hitTest();
        const rel = if (hit) |k| self.ptr.x - self.ptr.bar.?.slots[k].x else 0;
        self.setHover(hit, rel);
    }

    fn hitTest(self: *App) ?usize {
        const b = self.ptr.bar orelse return null;
        return layout_mod.hit(b.slots, self.ptr.x);
    }

    fn setHover(self: *App, hit: ?usize, rel_x: i32) void {
        self.tick();
        var cx = self.ctx();
        if (self.ptr.hover != hit) {
            if (self.ptr.hover) |old| {
                self.modules[old].setHover(&cx, false);
                if (self.modules[old].spec.kind == .workspaces) M.workspaces.hover(&self.modules[old], &cx, null);
                if (self.modules[old].spec.kind == .disk) self.src.diskHover(self, old, false);
            }
            if (hit) |new| {
                self.modules[new].setHover(&cx, true);
                if (self.modules[new].spec.kind == .disk) self.src.diskHover(self, new, true);
            }
            self.ptr.hover = hit;
            self.need_flush = true;
        }
        if (hit) |k| if (self.modules[k].spec.kind == .workspaces) {
            M.workspaces.hover(&self.modules[k], &cx, rel_x);
            self.need_flush = true;
        };
    }

    fn onButton(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32, button: u32, state: u32) callconv(.c) void {
        const self = app;
        if (state != c.WL_POINTER_BUTTON_STATE_PRESSED) return;
        const k = self.hitTest() orelse return;
        const idx: usize = switch (button) {
            0x110 => 0, // BTN_LEFT
            0x111 => 1, // BTN_RIGHT
            0x112 => 2, // BTN_MIDDLE
            else => return,
        };
        const m = &self.modules[k];
        if (idx == 0 and m.spec.kind == .workspaces) {
            if (M.workspaces.click(m, self.ptr.x - self.ptr.bar.?.slots[k].x)) |ws| {
                self.src.hyprFocus(ws);
                return;
            }
        }
        self.runAction(m, m.spec.actions[idx]);
    }

    fn scrollSteps(self: *App, steps: i32) void {
        const k = self.hitTest() orelse return;
        const m = &self.modules[k];
        var n = steps;
        while (n != 0) {
            const a = if (n < 0) m.spec.actions[3] else m.spec.actions[4];
            self.runAction(m, a);
            n += if (n < 0) 1 else -1;
        }
    }

    // Scrolling. The events of one scroll arrive as a group closed by wl_pointer.frame,
    // in no fixed order (Hyprland sends axis before axis_source), so they are collected
    // and applied on frame: a wheel reports notches through axis_value120, anything
    // else (touchpads, or wheels on a compositor without value120) only through the
    // continuous axis value, of which `smooth_step` makes one step (one notch's worth).
    fn onAxis(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
        app.ptr.frame_axis += @as(f64, @floatFromInt(value)) / 256.0;
        app.ptr.frame_has_axis = true;
    }
    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32) callconv(.c) void {
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) app.ptr.smooth_acc = 0;
    }
    fn onValue120(_: ?*anyopaque, _: ?*c.struct_wl_pointer, axis: u32, v120: i32) callconv(.c) void {
        if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
        app.ptr.wheel_acc += v120;
        app.ptr.frame_has_value120 = true;
    }
    fn onFrameP(_: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
        const self = app;
        const p = &self.ptr;
        defer {
            p.frame_axis = 0;
            p.frame_has_axis = false;
            p.frame_has_value120 = false;
        }
        var steps: i32 = 0;
        if (p.frame_has_value120) {
            while (p.wheel_acc >= 120) : (p.wheel_acc -= 120) steps += 1;
            while (p.wheel_acc <= -120) : (p.wheel_acc += 120) steps -= 1;
        } else if (p.frame_has_axis) {
            const smooth_step = 15.0;
            p.smooth_acc += p.frame_axis;
            while (p.smooth_acc >= smooth_step) : (p.smooth_acc -= smooth_step) steps += 1;
            while (p.smooth_acc <= -smooth_step) : (p.smooth_acc += smooth_step) steps -= 1;
        }
        if (steps != 0) self.scrollSteps(steps);
    }
    fn onDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}
    fn onRelDir(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {}

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .motion = onMotion,
        .button = onButton,
        .axis = onAxis,
        .frame = onFrameP,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onDiscrete,
        .axis_value120 = onValue120,
        .axis_relative_direction = onRelDir,
    };

    // ================================================================ actions

    pub fn runAction(self: *App, m: *Module, a: config.ResolvedAction) void {
        self.tick();
        var cx = self.ctx();
        switch (a) {
            .none => {},
            .spawn => |argv| spawn(argv),
            .toggle_format => if (m.spec.kind == .clock) {
                M.clock.toggle(m, &cx);
                self.need_flush = true;
            },
            .workspace => |w| self.src.hyprWorkspace(w),
            .volume_step => |v| self.src.volumeStep(v),
            .toggle_mute => self.src.toggleMute(),
            .brightness_step => |v| self.src.brightnessStep(v),
            .cycle_power_profile => self.src.cycleProfile(),
        }
    }

    /// posix_spawn + setsid with an empty signal mask; reaped via SIGCHLD.
    pub fn spawn(argv: [:null]const ?[*:0]const u8) void {
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return;
        defer _ = c.posix_spawnattr_destroy(&attr);
        var empty: c.sigset_t = undefined;
        _ = c.sigemptyset(&empty);
        _ = c.posix_spawnattr_setsigmask(&attr, &empty);
        _ = c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETSID | c.POSIX_SPAWN_SETSIGMASK);
        var pid: c.pid_t = 0;
        const rc = c.posix_spawnp(&pid, argv[0].?, null, &attr, @ptrCast(@constCast(argv.ptr)), @ptrCast(std.c.environ));
        if (rc != 0) sys.warn("cannot run '{s}': errno {d}", .{ std.mem.span(argv[0].?), rc });
    }
};

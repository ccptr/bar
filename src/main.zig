//! bar: a tiny, event-driven Wayland status bar for Hyprland.
//! One thread, one epoll loop. See PLAN.md / README.md.
const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const sys = @import("sys.zig");
const alloc_mod = @import("alloc.zig");
const App = @import("app.zig").App;
const config = @import("config.zig");
const Tag = @import("sources.zig").Tag;
const memtrim = @import("memtrim.zig");

const usage =
    \\usage: bar [-c CONFIG] [--check] [-h]
    \\  -c CONFIG  config file (default: the first that exists of
    \\             $XDG_CONFIG_HOME/bar/config.zon (else ~/.config/bar/config.zon),
    \\             then bar/config.zon in each of $XDG_CONFIG_DIRS (else /etc/xdg))
    \\  --check    validate the config and exit (0 = valid)
    \\Reload the config with: pkill -USR2 -x bar
    \\
;

fn readable(path: [:0]const u8) bool {
    return sys.errnoOf(linux.faccessat(linux.AT.FDCWD, path.ptr, linux.R_OK, 0)) == .SUCCESS;
}

const Paths = struct {
    /// The file to load: the user config if it exists, else the global one if it
    /// exists, else the user path (a missing file means built-in defaults, and the
    /// user directory is the one watched for a new file).
    config: ?[:0]const u8,
    /// The first global (system-wide) config that exists, for `.merge_global = true`.
    global: ?[:0]const u8,
};

fn defaultConfigPaths(user_buf: []u8, global_buf: []u8) Paths {
    return resolveConfigPaths(user_buf, global_buf, sys.env("XDG_CONFIG_HOME"), sys.env("HOME"), sys.env("XDG_CONFIG_DIRS"), readable);
}

fn resolveConfigPaths(
    user_buf: []u8,
    global_buf: []u8,
    xdg_home: ?[]const u8,
    home: ?[]const u8,
    xdg_dirs: ?[]const u8,
    exists: *const fn ([:0]const u8) bool,
) Paths {
    const user: ?[:0]const u8 = blk: {
        if (xdg_home) |x| if (x.len > 0)
            break :blk std.fmt.bufPrintSentinel(user_buf, "{s}/bar/config.zon", .{x}, 0) catch null;
        const h = home orelse break :blk null;
        break :blk std.fmt.bufPrintSentinel(user_buf, "{s}/.config/bar/config.zon", .{h}, 0) catch null;
    };
    const global: ?[:0]const u8 = blk: {
        const dirs = if (xdg_dirs) |d| (if (d.len > 0) d else "/etc/xdg") else "/etc/xdg";
        var it = std.mem.tokenizeScalar(u8, dirs, ':');
        while (it.next()) |dir| {
            // Relative entries are invalid per the XDG spec.
            if (dir[0] != '/') continue;
            const p = std.fmt.bufPrintSentinel(global_buf, "{s}/bar/config.zon", .{dir}, 0) catch continue;
            if (exists(p)) break :blk p;
        }
        break :blk null;
    };
    if (user) |u| if (exists(u)) return .{ .config = u, .global = global };
    return .{ .config = global orelse user, .global = global };
}

fn readConfig(arena: std.mem.Allocator, path: []const u8) ?[:0]const u8 {
    var buf: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    return sys.readFileAlloc(arena, p, 1 << 20) catch null;
}

test "config path: user, then global dirs, then user fallback" {
    const T = struct {
        var present: []const []const u8 = &.{};
        fn exists(p: [:0]const u8) bool {
            for (present) |q| if (std.mem.eql(u8, p, q)) return true;
            return false;
        }
    };
    const eq = std.testing.expectEqualStrings;
    var ub: [256]u8 = undefined;
    var gb: [256]u8 = undefined;
    const r = struct {
        fn f(u: []u8, g: []u8, x: ?[]const u8, h: ?[]const u8, d: ?[]const u8) Paths {
            return resolveConfigPaths(u, g, x, h, d, T.exists);
        }
    }.f;

    // Nothing exists: the user path (XDG_CONFIG_HOME, else ~/.config), no global.
    T.present = &.{};
    try eq("/x/bar/config.zon", r(&ub, &gb, "/x", "/h", null).config.?);
    try eq("/h/.config/bar/config.zon", r(&ub, &gb, "", "/h", null).config.?);
    try std.testing.expect(r(&ub, &gb, "", "/h", null).global == null);
    try std.testing.expect(r(&ub, &gb, null, null, null).config == null);

    // Global default dir when XDG_CONFIG_DIRS is unset or empty.
    T.present = &.{"/etc/xdg/bar/config.zon"};
    try eq("/etc/xdg/bar/config.zon", r(&ub, &gb, null, "/h", null).config.?);
    try eq("/etc/xdg/bar/config.zon", r(&ub, &gb, null, "/h", "").global.?);

    // XDG_CONFIG_DIRS replaces /etc/xdg; first match wins; relative entries skipped.
    T.present = &.{ "/etc/xdg/bar/config.zon", "/b/bar/config.zon", "/c/bar/config.zon" };
    try eq("/b/bar/config.zon", r(&ub, &gb, null, "/h", "rel::/a:/b:/c").config.?);
    try eq("/h/.config/bar/config.zon", r(&ub, &gb, null, "/h", "/a").config.?);

    // The user config wins over any global one, which is still reported for merging.
    T.present = &.{ "/h/.config/bar/config.zon", "/etc/xdg/bar/config.zon" };
    const both = r(&ub, &gb, null, "/h", null);
    try eq("/h/.config/bar/config.zon", both.config.?);
    try eq("/etc/xdg/bar/config.zon", both.global.?);
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    const t_start = sys.monotonicNs();
    sys.t0_ns = t_start;
    var user_buf: [4096]u8 = undefined;
    var global_buf: [4096]u8 = undefined;
    const paths = defaultConfigPaths(&user_buf, &global_buf);
    var config_path = paths.config;
    const global: ?config.Global = if (paths.global) |g| .{ .path = g, .read = readConfig } else null;
    var explicit = false;
    var check = false;

    var args = init.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-c")) {
            const p = args.next() orelse {
                sys.writeAll(2, usage) catch {};
                return 2;
            };
            config_path = p;
            explicit = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            sys.writeAll(1, usage) catch {};
            return 0;
        } else {
            sys.writeAll(2, usage) catch {};
            return 2;
        }
    }

    if (check) return checkConfig(config_path, global);

    var app: App = undefined;
    app.init(config_path, explicit, global) catch |e| {
        sys.err("startup failed: {t}", .{e});
        return 1;
    };
    defer app.deinit();

    const display = app.display;
    var events: [16]linux.epoll_event = undefined;
    var first_frame_logged = false;

    while (app.running) {
        // Standard libwayland read protocol around the poll.
        while (c.wl_display_prepare_read(display) != 0) {
            if (c.wl_display_dispatch_pending(display) < 0) break;
        }
        app.flush();
        _ = c.wl_display_flush(display);

        if (!first_frame_logged and app.stat_renders > 0) {
            first_frame_logged = true;
            if (sys.env("BAR_TIMING") != null)
                sys.info("first frame committed {d} us after start", .{(sys.monotonicNs() - t_start) / 1000});
            app.trim_pending = true;
        }
        if (app.trim_pending) {
            // Startup is done: release what only loading needed (fonts, caches, heap).
            app.trim_pending = false;
            const st = memtrim.trim();
            if (sys.env("BAR_TIMING") != null) sys.info("trimmed {d} clean file mappings ({d} KiB)", .{ st.mappings, st.kb });
        }

        // Debug: nothing may allocate between (re)loads.
        if (alloc_mod.enabled) {
            if (app.rebuilt) {
                app.alloc_baseline = app.counting.count;
                app.rebuilt = false;
            } else if (app.counting.count != app.alloc_baseline) {
                sys.err("allocation in steady state: {d} -> {d}", .{ app.alloc_baseline, app.counting.count });
                @panic("steady-state allocation");
            }
        }

        const n = app.epoll.wait(&events, -1);
        var wl_readable = false;
        for (events[0..n]) |ev| {
            if (@as(Tag, @enumFromInt(ev.data.u64)) == .wayland) wl_readable = true;
        }
        if (wl_readable) {
            if (c.wl_display_read_events(display) < 0) {
                sys.info("compositor connection closed", .{});
                break;
            }
        } else c.wl_display_cancel_read(display);
        if (c.wl_display_dispatch_pending(display) < 0) {
            sys.info("compositor connection lost", .{});
            break;
        }

        for (events[0..n]) |ev| {
            const tag: Tag = @enumFromInt(ev.data.u64);
            if (tag != .wayland) app.src.handle(&app, tag);
        }
        if (app.pending_reload) {
            app.pending_reload = false;
            app.reload();
        }
    }
    app.logStats();
    return 0;
}

fn checkConfig(path: ?[:0]const u8, global: ?config.Global) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const p = path orelse {
        sys.info("no config path; the built-in defaults are valid", .{});
        return 0;
    };
    const src = sys.readFileAlloc(arena.allocator(), p, 1 << 20) catch {
        sys.err("cannot read {s}", .{p});
        return 1;
    };
    var d: config.Diag = .{};
    const l = config.load(std.heap.c_allocator, arena.allocator(), p, src, global, &d) catch {
        sys.err("{s}", .{d.msg});
        return 1;
    };
    for (l.warnings) |w| sys.warn("{s}", .{w});
    if (l.merged_onto) |g|
        sys.info("{s}: ok ({d} modules, merged onto {s})", .{ p, l.modules.len, g })
    else
        sys.info("{s}: ok ({d} modules)", .{ p, l.modules.len });
    return 0;
}

test {
    _ = @import("color.zig");
    _ = @import("anim.zig");
    _ = @import("format.zig");
    _ = @import("config.zig");
    _ = @import("alloc.zig");
    _ = @import("render.zig");
    _ = @import("surface.zig");
    _ = @import("modules/clock.zig");
    _ = @import("json.zig");
    _ = @import("layout.zig");
    _ = @import("netlink.zig");
    _ = @import("sched.zig");
    _ = @import("modules/stat.zig");
    _ = @import("modules/disk.zig");
    _ = @import("modules/battery.zig");
    _ = @import("modules/network.zig");
    _ = @import("modules/backlight.zig");
    _ = @import("bus.zig");
    _ = @import("memtrim.zig");
    _ = @import("hypr.zig");
}

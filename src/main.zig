//! bar: a tiny, event-driven Wayland status bar for Hyprland.
//! One thread, one epoll loop. See PLAN.md / README.md.
const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const sys = @import("sys.zig");
const alloc_mod = @import("alloc.zig");
const App = @import("app.zig").App;
const Tag = @import("sources.zig").Tag;
const memtrim = @import("memtrim.zig");

const usage =
    \\usage: bar [-c CONFIG] [--check] [-h]
    \\  -c CONFIG  config file (default: $XDG_CONFIG_HOME/bar/config.zon,
    \\             falling back to ~/.config/bar/config.zon)
    \\  --check    validate the config and exit (0 = valid)
    \\Reload the config with: pkill -USR2 -x bar
    \\
;

fn defaultConfigPath(buf: []u8) ?[:0]const u8 {
    if (sys.env("XDG_CONFIG_HOME")) |x| if (x.len > 0) {
        return std.fmt.bufPrintSentinel(buf, "{s}/bar/config.zon", .{x}, 0) catch null;
    };
    const home = sys.env("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/bar/config.zon", .{home}, 0) catch null;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    const t_start = sys.monotonicNs();
    sys.t0_ns = t_start;
    var path_buf: [4096]u8 = undefined;
    var config_path: ?[:0]const u8 = defaultConfigPath(&path_buf);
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

    if (check) return checkConfig(config_path);

    var app: App = undefined;
    app.init(config_path, explicit) catch |e| {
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

fn checkConfig(path: ?[:0]const u8) u8 {
    const config = @import("config.zig");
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
    const l = config.load(std.heap.c_allocator, arena.allocator(), p, src, &d) catch {
        sys.err("{s}", .{d.msg});
        return 1;
    };
    for (l.warnings) |w| sys.warn("{s}", .{w});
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
    _ = @import("modules/battery.zig");
    _ = @import("modules/network.zig");
    _ = @import("modules/backlight.zig");
    _ = @import("bus.zig");
    _ = @import("memtrim.zig");
    _ = @import("hypr.zig");
}

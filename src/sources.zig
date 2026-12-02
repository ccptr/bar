//! Event sources multiplexed on the single epoll loop: signals, the clock timer, the
//! polling scheduler, the flash timer, and (in later phases) Hyprland IPC, netlink,
//! sd-bus and PipeWire.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const M = @import("module.zig");
const App = @import("app.zig").App;
const hypr = @import("hypr.zig");
const netlink = @import("netlink.zig");
const sched_mod = @import("sched.zig");
const anim = @import("anim.zig");
const c = @import("c");
const bus_mod = @import("bus.zig");
const app_mod = @import("app.zig");

/// Scheduler job index used for sd-bus timeouts.
const bus_job = sched_mod.max_jobs - 1;
/// Scheduler job index used to reconnect to PipeWire after it went away.
const pw_retry_job = sched_mod.max_jobs - 2;

pub const Tag = enum(u64) {
    wayland,
    signal,
    clock,
    sched,
    flash,
    hypr,
    rtnl,
    uevent,
    bus,
    pw,
    inotify,
};

/// SIGRTMIN+1 (glibc reserves 32/33; RTMIN = 34).
const test_hover_sig: linux.SIG = @enumFromInt(35);
const test_up_sig: linux.SIG = @enumFromInt(36);
const test_down_sig: linux.SIG = @enumFromInt(37);
const test_ws_sig: linux.SIG = @enumFromInt(38);

const LineCtx = struct { s: *Sources, a: *App };

pub const Sources = struct {
    sigfd: sys.fd_t = -1,
    clock: ?sys.Timer = null,
    sched_timer: ?sys.Timer = null,
    flash: ?sys.Timer = null,
    /// Signals are installed once (they survive reloads).
    signals_ready: bool = false,

    // Hyprland
    hypr_dir_buf: [256]u8 = undefined,
    hypr_dir: ?[]const u8 = null,
    hypr_rd: hypr.Reader = .{},
    hypr_refresh: bool = false,
    hypr_urgent_buf: [32]u8 = undefined,
    hypr_urgent_len: usize = 0,
    /// Request-socket replies (j/workspaces, j/clients).
    reply: [65536]u8 = undefined,
    stat_hypr_events: u64 = 0,
    stat_hypr_queries: u64 = 0,

    // Netlink
    rtnl_fd: sys.fd_t = -1,
    uevent_fd: sys.fd_t = -1,
    net: netlink.NetState = .{},
    net_gen_seen: u32 = 0xffff_ffff,
    wifi: netlink.Wifi = .{},
    nlbuf: [32768]u8 = undefined,

    // Polling scheduler (job index = module index) and the flash timer.
    sched: sched_mod.Sched = .{},
    flash_module: ?usize = null,
    flash_cycle: u32 = 0,
    stat_flips: u64 = 0,

    // Config directory watch (watch = true)
    inotify_fd: sys.fd_t = -1,
    watch_name_buf: [256]u8 = undefined,
    watch_name: []const u8 = "",

    // PipeWire and D-Bus
    pw: ?*c.struct_bar_pw = null,
    bus: bus_mod.Bus = .{},
    bus_ok: bool = false,
    pw_warned: bool = false,

    pub fn init(self: *Sources, a: *App) !void {
        if (!self.signals_ready) {
            var set = linux.sigemptyset();
            for ([_]linux.SIG{ .TERM, .INT, .HUP, .USR1, .USR2, .CHLD, .PIPE }) |sg| linux.sigaddset(&set, sg);
            _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
            // PIPE stays blocked (EPIPE is handled at the call site); the rest go to signalfd.
            var fdset = linux.sigemptyset();
            for ([_]linux.SIG{ .TERM, .INT, .HUP, .USR1, .USR2, .CHLD }) |sg| linux.sigaddset(&fdset, sg);
            if (sys.env("BAR_TEST") != null) {
                // Test hooks (measurements): SIGRTMIN+1 toggles hover on BAR_TEST_HOVER.
                for ([_]linux.SIG{ test_hover_sig, test_up_sig, test_down_sig, test_ws_sig }) |sg| {
                    linux.sigaddset(&set, sg);
                    linux.sigaddset(&fdset, sg);
                }
                _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
            }
            self.sigfd = @intCast(try sys.check(linux.signalfd(-1, &fdset, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)));
            try a.epoll.add(self.sigfd, @intFromEnum(Tag.signal));
            self.signals_ready = true;
        }

        // Hyprland: only if a workspaces/submap module exists.
        var want_hypr = false;
        for (a.modules) |*m| if (m.spec.kind == .workspaces or m.spec.kind == .submap) {
            want_hypr = true;
        };
        if (want_hypr) self.hyprInit(a);
        sys.mark("  hyprland");

        var want_rtnl = false;
        var want_uevent = false;
        for (a.modules) |*m| switch (m.spec.kind) {
            .network => want_rtnl = true,
            .battery, .backlight => want_uevent = true,
            else => {},
        };
        // The scheduler also serves sd-bus timeouts and PipeWire reconnects: always
        // create it (an unarmed timerfd costs nothing).
        {
            const t = try sys.Timer.init(.MONOTONIC);
            self.sched_timer = t;
            try a.epoll.add(t.fd, @intFromEnum(Tag.sched));
        }
        if (want_uevent) self.ueventInit(a);
        if (want_rtnl) self.rtnlInit(a);
        sys.mark("  netlink");
        self.startPollers(a);
        sys.mark("  pollers");
        self.pwInit(a);
        sys.mark("  pipewire");
        self.busInit(a);
        sys.mark("  dbus");
        if (a.loaded.raw.watch) self.watchInit(a);

        // Clock: only if a clock module exists.
        for (a.modules) |*m| if (m.spec.kind == .clock) {
            const t = try sys.Timer.init(.REALTIME);
            self.clock = t;
            try a.epoll.add(t.fd, @intFromEnum(Tag.clock));
            self.armClock();
            break;
        };
    }

    pub fn deinit(self: *Sources, a: *App) void {
        if (self.hypr_rd.fd >= 0) {
            a.epoll.remove(self.hypr_rd.fd);
            self.hypr_rd.close();
        }
        for (a.modules) |*m| switch (m.spec.kind) {
            .cpu => M.cpu.stop(m),
            .memory => M.memory.stop(m),
            .disk => M.disk.stop(m),
            .backlight => M.backlight.stop(m),
            else => {},
        };
        if (self.pw) |p| {
            a.epoll.remove(c.bar_pw_fd(p));
            c.bar_pw_destroy(p);
            self.pw = null;
        }
        if (self.bus_ok) {
            a.epoll.remove(self.bus.fd());
            self.bus.deinit();
            self.bus_ok = false;
        }
        inline for (.{ "rtnl_fd", "uevent_fd", "inotify_fd" }) |name| {
            if (@field(self, name) >= 0) {
                a.epoll.remove(@field(self, name));
                sys.close(@field(self, name));
                @field(self, name) = -1;
            }
        }
        if (self.wifi.fd >= 0) self.wifi.deinit();
        self.net = .{};
        self.net_gen_seen = 0xffff_ffff;
        self.sched = .{};
        self.flash_module = null;
        inline for (.{ "clock", "sched_timer", "flash" }) |name| {
            if (@field(self, name)) |*t| {
                a.epoll.remove(t.fd);
                t.deinit();
                @field(self, name) = null;
            }
        }
    }

    fn armClock(self: *Sources) void {
        const t = self.clock orelse return;
        t.armAbs(M.clock.nextMinuteNs(sys.realtimeSec()), true);
    }

    pub fn handle(self: *Sources, a: *App, tag: Tag) void {
        switch (tag) {
            .signal => self.onSignal(a),
            .clock => {
                _ = self.clock.?.consume() catch {}; // Canceled on clock change: just re-arm.
                self.armClock();
                a.tick();
                var cx = a.ctx();
                for (a.modules) |*m| if (m.spec.kind == .clock) M.clock.update(m, &cx);
                a.touch();
            },
            .hypr => self.hyprRead(a),
            .rtnl => self.rtnlRead(a),
            .uevent => self.ueventRead(a),
            .sched => self.onSched(a),
            .flash => self.onFlash(a),
            .pw => self.pwRead(a),
            .bus => self.busRead(a),
            .inotify => self.watchRead(a),
            else => {},
        }
    }

    // ---------------------------------------------------------------- netlink

    fn rtnlInit(self: *Sources, a: *App) void {
        self.rtnl_fd = netlink.open(0, netlink.RTMGRP_LINK | netlink.RTMGRP_IPV4_IFADDR | netlink.RTMGRP_IPV6_IFADDR | netlink.RTMGRP_IPV4_ROUTE) catch {
            sys.warn("rtnetlink unavailable: network modules hidden", .{});
            return;
        };
        self.wifi.init() catch sys.warn("nl80211 unavailable: no SSID/signal", .{});
        // Initial state: three sequential dumps, synchronously, before the first frame.
        for ([_]u16{ netlink.RTM_GETLINK, netlink.RTM_GETADDR, netlink.RTM_GETROUTE }, 1..) |typ, seq| {
            netlink.dump(self.rtnl_fd, typ, @intCast(seq)) catch continue;
            self.rtnlDrain(true);
        }
        a.epoll.add(self.rtnl_fd, @intFromEnum(Tag.rtnl)) catch {};
        self.netChanged(a);
    }

    /// Read and apply everything queued. With `until_done`, wait for NLMSG_DONE.
    fn rtnlDrain(self: *Sources, until_done: bool) void {
        while (true) {
            const rc = linux.recvfrom(self.rtnl_fd, &self.nlbuf, self.nlbuf.len, 0, null, null);
            switch (sys.errnoOf(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => {
                    if (!until_done) return;
                    var pfd = [1]linux.pollfd{.{ .fd = self.rtnl_fd, .events = linux.POLL.IN, .revents = 0 }};
                    if (linux.poll(&pfd, 1, 500) == 0) return;
                    continue;
                },
                else => return,
            }
            var it: netlink.MsgIter = .{ .buf = self.nlbuf[0..rc] };
            var done = false;
            while (it.next()) |msg| {
                if (msg.hdr.type == netlink.NLMSG_DONE or msg.hdr.type == netlink.NLMSG_ERROR) done = true;
                self.net.apply(msg.hdr.type, msg.payload, netlink.sysfsWireless);
            }
            if (until_done and done) return;
        }
    }

    fn rtnlRead(self: *Sources, a: *App) void {
        self.rtnlDrain(false);
        self.netChanged(a);
    }

    fn netChanged(self: *Sources, a: *App) void {
        if (self.net.gen == self.net_gen_seen) return;
        self.net_gen_seen = self.net.gen;
        a.tick();
        var cx = a.ctx();
        const now = sys.monotonicMs();
        for (a.modules, 0..) |*m, i| if (m.spec.kind == .network) {
            const on_wifi = M.network.update(m, &cx, &self.net, &self.wifi);
            const iv = m.spec.spec.network.interval;
            if (on_wifi and iv > 0) {
                if (self.sched.interval[i] == 0) self.sched.every(i, @as(u64, iv) * 1000, now);
            } else self.sched.stop(i);
        };
        self.armSched();
        a.touch();
    }

    fn ueventInit(self: *Sources, a: *App) void {
        self.uevent_fd = netlink.open(15, 1) catch { // NETLINK_KOBJECT_UEVENT, kernel group
            sys.warn("uevent socket unavailable: battery/backlight update only on their timers", .{});
            return;
        };
        a.epoll.add(self.uevent_fd, @intFromEnum(Tag.uevent)) catch {};
    }

    fn ueventRead(self: *Sources, a: *App) void {
        a.tick();
        var cx = a.ctx();
        const now = sys.monotonicMs();
        while (true) {
            const rc = linux.recvfrom(self.uevent_fd, &self.nlbuf, self.nlbuf.len, 0, null, null);
            switch (sys.errnoOf(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => break,
            }
            const u = netlink.parseUevent(self.nlbuf[0..rc]) orelse continue;
            if (std.mem.eql(u8, u.subsystem, "power_supply")) {
                for (a.modules, 0..) |*m, i| if (m.spec.kind == .battery) {
                    switch (M.battery.onUevent(m, &u)) {
                        .none => {},
                        .changed => self.batteryApply(a, m, i, &cx),
                        .changed_reread_soon => {
                            self.batteryApply(a, m, i, &cx);
                            self.sched.soon(i, 2000, now);
                        },
                    }
                };
            } else if (std.mem.eql(u8, u.subsystem, "backlight")) {
                self.onBacklightUevent(a, &u);
            }
        }
        self.armSched();
        a.touch();
    }

    fn onBacklightUevent(self: *Sources, a: *App, u: *const netlink.Uevent) void {
        _ = self;
        var cx = a.ctx();
        for (a.modules) |*m| if (m.spec.kind == .backlight and M.backlight.matches(m, u.devpath)) M.backlight.refresh(m, &cx);
    }

    // ---------------------------------------------------------------- config watch

    /// One inotify watch on the config directory (editors replace files by rename, so
    /// the file itself is not watched). Off by default.
    fn watchInit(self: *Sources, a: *App) void {
        const path = a.config_path orelse return;
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
        var dbuf: [4096]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dbuf, "{s}", .{path[0..slash]}, 0) catch return;
        const name = path[slash + 1 ..];
        if (name.len > self.watch_name_buf.len) return;
        @memcpy(self.watch_name_buf[0..name.len], name);
        self.watch_name = self.watch_name_buf[0..name.len];
        const fd: sys.fd_t = @intCast(sys.check(linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC)) catch return);
        if (sys.errnoOf(linux.inotify_add_watch(fd, dir.ptr, linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE)) != .SUCCESS) {
            sys.close(fd);
            sys.warn("cannot watch {s}", .{dir});
            return;
        }
        self.inotify_fd = fd;
        a.epoll.add(fd, @intFromEnum(Tag.inotify)) catch {};
    }

    fn watchRead(self: *Sources, a: *App) void {
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = sys.read(self.inotify_fd, &buf) catch return;
            if (n == 0) return;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                const name_bytes = buf[off + @sizeOf(linux.inotify_event) ..][0..ev.len];
                if (std.mem.eql(u8, std.mem.sliceTo(name_bytes, 0), self.watch_name)) a.pending_reload = true;
                off += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
    }

    // ---------------------------------------------------------------- PipeWire

    fn pwInit(self: *Sources, a: *App) void {
        for (a.modules) |*m| if (m.spec.kind == .volume) {
            self.pw = c.bar_pw_new(onPw, self) orelse {
                if (!self.pw_warned) sys.warn("PipeWire unavailable: volume hidden (retrying every 10 s)", .{});
                self.pw_warned = true;
                self.sched.every(pw_retry_job, 10_000, sys.monotonicMs());
                self.armSched();
                return;
            };
            self.sched.stop(pw_retry_job);
            if (self.pw_warned) sys.info("PipeWire connected", .{});
            self.pw_warned = false;
            a.epoll.add(c.bar_pw_fd(self.pw), @intFromEnum(Tag.pw)) catch {};
            // Wait (at most 40 ms) for the registry -> metadata -> sink Props round trips,
            // so the first frame already shows the volume.
            const deadline = sys.monotonicMs() + 40;
            while (c.bar_pw_ready(self.pw) == 0) {
                const now = sys.monotonicMs();
                if (now >= deadline) break;
                var pfd = [1]linux.pollfd{.{ .fd = c.bar_pw_fd(self.pw), .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&pfd, 1, @intCast(deadline - now)) == 0) break;
                _ = c.bar_pw_dispatch(self.pw);
            }
            return;
        };
    }

    fn onPw(data: ?*anyopaque, available: c_int, pct: c_int, muted: c_int) callconv(.c) void {
        _ = data;
        const a = app_mod.app;
        a.tick();
        var cx = a.ctx();
        for (a.modules) |*m| if (m.spec.kind == .volume) M.volume.set(m, &cx, available != 0, pct, muted != 0);
        a.touch();
    }

    fn pwRead(self: *Sources, a: *App) void {
        const p = self.pw orelse return;
        if (c.bar_pw_dispatch(p) < 0) {
            sys.warn("PipeWire connection lost: volume hidden (retrying every 10 s)", .{});
            self.pw_warned = true;
            a.epoll.remove(c.bar_pw_fd(p));
            c.bar_pw_destroy(p);
            self.pw = null;
            var cx = a.ctx();
            for (a.modules) |*m| if (m.spec.kind == .volume) m.setAvailable(&cx, false);
            self.sched.every(pw_retry_job, 10_000, sys.monotonicMs());
            self.armSched();
            a.touch();
        }
    }

    // ---------------------------------------------------------------- D-Bus

    fn busInit(self: *Sources, a: *App) void {
        var want_pp = false;
        var want_bl = false;
        for (a.modules) |*m| switch (m.spec.kind) {
            .power_profile => want_pp = true,
            .backlight => want_bl = true,
            else => {},
        };
        if (want_bl) {
            a.tick();
            var cx = a.ctx();
            for (a.modules) |*m| if (m.spec.kind == .backlight) M.backlight.start(m, &cx);
        }
        if (!want_pp and !want_bl) return;
        self.bus.init() catch {
            sys.warn("system D-Bus unavailable: power profile hidden, brightness read-only", .{});
            return;
        };
        self.bus_ok = true;
        self.bus.on_profile = onProfile;
        self.bus.ctx = self;
        a.epoll.add(self.bus.fd(), @intFromEnum(Tag.bus)) catch {};
        if (want_pp) self.bus.watchProfiles();
        // Answer the initial Get before the first frame (a few ms).
        var i: usize = 0;
        while (i < 10 and want_pp and !self.bus.profile_ok) : (i += 1) {
            var pfd = [1]linux.pollfd{.{ .fd = self.bus.fd(), .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&pfd, 1, 20) == 0) break;
            self.bus.process();
        }
        self.busUpdate(a);
    }

    fn onProfile(ctx: ?*anyopaque, p: ?bus_mod.Profile) void {
        _ = ctx;
        const a = app_mod.app;
        a.tick();
        var cx = a.ctx();
        for (a.modules) |*m| if (m.spec.kind == .power_profile) M.power_profile.set(m, &cx, p);
        a.touch();
    }

    fn busRead(self: *Sources, a: *App) void {
        if (!self.bus_ok) return;
        self.bus.process();
        self.busUpdate(a);
    }

    /// Keep epoll interest and the timeout job in sync with sd-bus.
    fn busUpdate(self: *Sources, a: *App) void {
        if (!self.bus_ok) return;
        a.epoll.modify(self.bus.fd(), @intFromEnum(Tag.bus), self.bus.events()) catch {};
        if (self.bus.timeoutMs()) |t| {
            const now = sys.monotonicMs();
            self.sched.stop(bus_job);
            self.sched.soon(bus_job, if (t > now) t - now else 0, now);
        } else self.sched.stop(bus_job);
        self.armSched();
    }

    // ---------------------------------------------------------------- polling

    fn startPollers(self: *Sources, a: *App) void {
        a.tick();
        var cx = a.ctx();
        const now = sys.monotonicMs();
        for (a.modules, 0..) |*m, i| switch (m.spec.kind) {
            .cpu => {
                M.cpu.start(m, &cx);
                self.sched.every(i, @as(u64, m.spec.spec.cpu.interval) * 1000, now);
            },
            .memory => {
                M.memory.start(m, &cx);
                self.sched.every(i, @as(u64, m.spec.spec.memory.interval) * 1000, now);
            },
            .disk => {
                M.disk.start(m, &cx);
                if (m.st.disk.fd >= 0) self.sched.every(i, @as(u64, m.spec.spec.disk.interval) * 1000, now);
            },
            .battery => {
                M.battery.start(m, &cx);
                if (m.available and !m.st.battery.fake) self.sched.every(i, @as(u64, m.spec.spec.battery.interval) * 1000, now);
                self.flashSync(a, m, i);
            },
            else => {},
        };
        self.armSched();
    }

    fn armSched(self: *Sources) void {
        const t = self.sched_timer orelse return;
        if (self.sched.earliest()) |e| t.armAbs(e * std.time.ns_per_ms, false) else t.disarm();
    }

    fn onSched(self: *Sources, a: *App) void {
        const t = self.sched_timer orelse return;
        _ = t.consume() catch {};
        a.tick();
        var cx = a.ctx();
        var due: [sched_mod.max_jobs]bool = undefined;
        _ = self.sched.takeDue(sys.monotonicMs(), 50, &due);
        if (due[bus_job]) self.busRead(a);
        if (due[pw_retry_job] and self.pw == null) self.pwInit(a);
        for (a.modules, 0..) |*m, i| {
            if (i >= due.len or i >= pw_retry_job or !due[i]) continue;
            switch (m.spec.kind) {
                .cpu => M.cpu.poll(m, &cx),
                .memory => M.memory.poll(m, &cx),
                .disk => M.disk.poll(m, &cx),
                .battery => if (M.battery.read(m)) self.batteryApply(a, m, i, &cx),
                .network => M.network.refreshSignal(m, &cx, &self.wifi),
                else => {},
            }
        }
        self.armSched();
        a.touch();
    }

    /// Pointer entered/left a disk module: swap formats and poll faster while hovered.
    pub fn diskHover(self: *Sources, a: *App, i: usize, h: bool) void {
        const m = &a.modules[i];
        if (m.st.disk.hovered == h) return;
        var cx = a.ctx();
        M.disk.hover(m, &cx, h);
        if (m.st.disk.fd < 0) return;
        const sp = m.spec.spec.disk;
        if (sp.interval_hover == 0 or sp.interval_hover == sp.interval) return;
        const iv = if (h) sp.interval_hover else sp.interval;
        self.sched.every(i, @as(u64, iv) * 1000, sys.monotonicMs());
        self.armSched();
    }

    fn batteryApply(self: *Sources, a: *App, m: *M.Module, i: usize, cx: *const M.Ctx) void {
        _ = M.battery.apply(m, cx);
        self.flashSync(a, m, i);
    }

    /// Arm/disarm the flash timer to the battery's current tier.
    fn flashSync(self: *Sources, a: *App, m: *M.Module, i: usize) void {
        const cycle = M.battery.cycleMs(m);
        if (cycle == null) {
            if (self.flash_module == i) {
                if (self.flash) |t| t.disarm();
                self.flash_module = null;
            }
            return;
        }
        if (self.flash_module != null and self.flash_module != i) return; // one flashing battery
        if (self.flash == null) {
            const t = sys.Timer.init(.MONOTONIC) catch return;
            a.epoll.add(t.fd, @intFromEnum(Tag.flash)) catch return;
            self.flash = t;
        }
        if (m.pulse_cycle > 0) {
            // Test-only pulse: frames drive everything; no flip timer.
            self.flash.?.disarm();
        } else if (self.flash_module != i or self.flash_cycle != cycle.?) {
            const half: u64 = @as(u64, cycle.?) / 2 * std.time.ns_per_ms;
            self.flash.?.armRel(half, half);
        }
        self.flash_cycle = cycle.?;
        self.flash_module = i;
    }

    fn onFlash(self: *Sources, a: *App) void {
        const t = self.flash orelse return;
        _ = t.consume() catch {};
        const i = self.flash_module orelse return;
        a.tick();
        var cx = a.ctx();
        M.battery.flip(&a.modules[i], &cx);
        self.stat_flips += 1;
        a.touch();
    }

    // ---------------------------------------------------------------- Hyprland

    fn hyprInit(self: *Sources, a: *App) void {
        self.hypr_dir = hypr.socketDir(&self.hypr_dir_buf) orelse {
            sys.warn("HYPRLAND_INSTANCE_SIGNATURE not set: workspaces/submap hidden", .{});
            return;
        };
        self.hypr_rd.connect(self.hypr_dir.?) catch {
            sys.warn("cannot connect to Hyprland's event socket: workspaces/submap hidden", .{});
            self.hypr_dir = null;
            return;
        };
        a.epoll.add(self.hypr_rd.fd, @intFromEnum(Tag.hypr)) catch {};
        a.tick();
        self.hyprQueryWorkspaces(a);
        if (hypr.request(self.hypr_dir.?, "j/activeworkspace", &self.reply)) |r| {
            const json = @import("json.zig");
            var it = json.ArrayIter.init(r);
            if (it.next()) |o| if (o.int("id")) |id| {
                var cx = a.ctx();
                for (a.modules) |*m| if (m.spec.kind == .workspaces) M.workspaces.setActive(m, &cx, @intCast(id));
            };
        } else |_| {}
    }

    fn hyprQueryWorkspaces(self: *Sources, a: *App) void {
        const dir = self.hypr_dir orelse return;
        self.stat_hypr_queries += 1;
        const r = hypr.request(dir, "j/workspaces", &self.reply) catch return;
        var infos: [64]hypr.WsInfo = undefined;
        const n = hypr.parseWorkspaces(r, &infos);
        var cx = a.ctx();
        for (a.modules) |*m| if (m.spec.kind == .workspaces) M.workspaces.setWorkspaces(m, &cx, infos[0..n]);
        a.touch();
    }

    fn hyprLine(ctx: LineCtx, line: []const u8) void {
        const self = ctx.s;
        const a = ctx.a;
        const ev = hypr.parseEvent(line);
        var cx = a.ctx();
        switch (ev) {
            .ignore => return,
            .active => |id| for (a.modules) |*m| if (m.spec.kind == .workspaces) M.workspaces.setActive(m, &cx, id),
            .refresh => self.hypr_refresh = true,
            .urgent => |addr| {
                const n = @min(addr.len, self.hypr_urgent_buf.len);
                @memcpy(self.hypr_urgent_buf[0..n], addr[0..n]);
                self.hypr_urgent_len = n;
            },
            .submap => |name| for (a.modules) |*m| if (m.spec.kind == .submap) M.submap.set(m, &cx, name),
        }
        self.stat_hypr_events += 1;
        a.touch();
    }

    fn hyprRead(self: *Sources, a: *App) void {
        a.tick();
        const alive = self.hypr_rd.fill();
        self.hypr_rd.lines(LineCtx{ .s = self, .a = a }, hyprLine);
        if (self.hypr_refresh) {
            self.hypr_refresh = false;
            self.hyprQueryWorkspaces(a);
        }
        if (self.hypr_urgent_len > 0) {
            const addr = self.hypr_urgent_buf[0..self.hypr_urgent_len];
            self.hypr_urgent_len = 0;
            if (self.hypr_dir) |dir| if (hypr.request(dir, "j/clients", &self.reply)) |r| {
                if (hypr.workspaceOfWindow(r, addr)) |id| {
                    var cx = a.ctx();
                    for (a.modules) |*m| if (m.spec.kind == .workspaces) M.workspaces.setUrgent(m, &cx, id);
                    a.touch();
                }
            } else |_| {};
        }
        if (!alive) {
            sys.warn("Hyprland event socket closed", .{});
            a.epoll.remove(self.hypr_rd.fd);
            self.hypr_rd.close();
            self.hypr_dir = null;
            var cx = a.ctx();
            for (a.modules) |*m| if (m.spec.kind == .workspaces or m.spec.kind == .submap) m.setAvailable(&cx, false);
            a.touch();
        }
    }

    /// Test hook: feed a synthetic workspacev2 event (1 <-> 2) to the workspaces module,
    /// so a "switch" costs only what the bar does (Hyprland does not change workspaces).
    fn testWorkspace(self: *Sources, a: *App) void {
        a.tick();
        var target: i32 = 2;
        for (a.modules) |*m| if (m.spec.kind == .workspaces) {
            target = if (m.st.workspaces.active == 1) 2 else 1;
        };
        var line: [32]u8 = undefined;
        const l = std.fmt.bufPrint(&line, "workspacev2>>{d},{d}", .{ target, target }) catch return;
        hyprLine(.{ .s = self, .a = a }, l);
    }

    fn hyprDispatch(self: *Sources, comptime fmt: []const u8, args: anytype) void {
        const dir = self.hypr_dir orelse return;
        var cmd: [160]u8 = undefined;
        const s = std.fmt.bufPrint(&cmd, fmt, args) catch return;
        var r: [64]u8 = undefined;
        const reply = hypr.request(dir, s, &r) catch return;
        if (!std.mem.startsWith(u8, reply, "ok")) sys.warn("hyprland: {s}", .{reply});
    }

    fn onSignal(self: *Sources, a: *App) void {
        var info: linux.signalfd_siginfo = undefined;
        while (true) {
            const n = sys.read(self.sigfd, std.mem.asBytes(&info)) catch return;
            if (n != @sizeOf(linux.signalfd_siginfo)) return;
            switch (info.signo) {
                @intFromEnum(linux.SIG.TERM), @intFromEnum(linux.SIG.INT), @intFromEnum(linux.SIG.HUP) => a.running = false,
                @intFromEnum(linux.SIG.USR2) => a.pending_reload = true,
                @intFromEnum(linux.SIG.USR1) => a.logStats(),
                @intFromEnum(linux.SIG.CHLD) => reap(),
                @intFromEnum(test_hover_sig) => a.testHover(),
                @intFromEnum(test_up_sig) => a.testAction(3),
                @intFromEnum(test_down_sig) => a.testAction(4),
                @intFromEnum(test_ws_sig) => self.testWorkspace(a),
                else => {},
            }
        }
    }

    fn reap() void {
        while (true) {
            var status: i32 = 0;
            const rc = linux.waitpid(-1, &status, linux.W.NOHANG);
            if (sys.errnoOf(rc) != .SUCCESS or rc == 0) return;
        }
    }

    // ---- actions routed to sources (filled in by later phases)

    pub fn hyprFocus(self: *Sources, ws: i32) void {
        if (ws < 1) return;
        self.hyprDispatch("dispatch hl.dsp.focus({{ workspace = {d} }})", .{ws});
    }
    pub fn hyprWorkspace(self: *Sources, sel: []const u8) void {
        self.hyprDispatch("dispatch hl.dsp.focus({{ workspace = \"{s}\" }})", .{sel});
    }
    pub fn volumeStep(self: *Sources, step: i8) void {
        const p = self.pw orelse return;
        const a = app_mod.app;
        for (a.modules) |*m| if (m.spec.kind == .volume and m.available) {
            const target = M.volume.stepTarget(m.st.volume.pct, step, m.spec.spec.volume.max_volume);
            if (target != m.st.volume.pct) {
                c.bar_pw_set_volume(p, target);
                // Show it now; PipeWire's Props event confirms a moment later.
                a.tick();
                var cx = a.ctx();
                M.volume.set(m, &cx, true, target, m.st.volume.muted);
                a.touch();
            }
            return;
        };
    }
    pub fn toggleMute(self: *Sources) void {
        const p = self.pw orelse return;
        const a = app_mod.app;
        for (a.modules) |*m| if (m.spec.kind == .volume and m.available) {
            c.bar_pw_set_mute(p, @intFromBool(!m.st.volume.muted));
            return;
        };
    }
    pub fn brightnessStep(self: *Sources, step: i8) void {
        if (!self.bus_ok) return;
        const a = app_mod.app;
        for (a.modules) |*m| if (m.spec.kind == .backlight and m.available) {
            const s = &m.st.backlight;
            const raw = M.backlight.stepRaw(s.cur, s.max, step);
            if (raw == s.cur) return;
            var dev: [64]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&dev, "{s}", .{m.spec.spec.backlight.device}, 0) catch return;
            self.bus.setBrightness(z.ptr, raw);
            s.cur = raw;
            a.tick();
            var cx = a.ctx();
            M.backlight.render(m, &cx);
            a.touch();
            self.busUpdate(a);
            return;
        };
    }
    pub fn cycleProfile(self: *Sources) void {
        if (!self.bus_ok or !self.bus.profile_ok) return;
        self.bus.setProfile(bus_mod.nextProfile(self.bus.profile, self.bus.have_perf));
        self.busUpdate(app_mod.app);
    }
};

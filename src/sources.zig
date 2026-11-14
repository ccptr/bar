//! Event sources multiplexed on the single epoll loop: signals, the clock timer, the
//! polling scheduler, the flash timer, and (in later phases) Hyprland IPC, netlink,
//! sd-bus and PipeWire.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const M = @import("module.zig");
const App = @import("app.zig").App;
const hypr = @import("hypr.zig");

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

const LineCtx = struct { s: *Sources, a: *App };

pub const Sources = struct {
    sigfd: sys.fd_t = -1,
    clock: ?sys.Timer = null,
    sched: ?sys.Timer = null,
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
                linux.sigaddset(&set, test_hover_sig);
                linux.sigaddset(&fdset, test_hover_sig);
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
        inline for (.{ "clock", "sched", "flash" }) |name| {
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
            else => {},
        }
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
        _ = .{ self, step };
    }
    pub fn toggleMute(self: *Sources) void {
        _ = self;
    }
    pub fn brightnessStep(self: *Sources, step: i8) void {
        _ = .{ self, step };
    }
    pub fn cycleProfile(self: *Sources) void {
        _ = self;
    }
};

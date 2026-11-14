//! Event sources multiplexed on the single epoll loop: signals, the clock timer, the
//! polling scheduler, the flash timer, and (in later phases) Hyprland IPC, netlink,
//! sd-bus and PipeWire.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const M = @import("module.zig");
const App = @import("app.zig").App;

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

pub const Sources = struct {
    sigfd: sys.fd_t = -1,
    clock: ?sys.Timer = null,
    sched: ?sys.Timer = null,
    flash: ?sys.Timer = null,
    /// Signals are installed once (they survive reloads).
    signals_ready: bool = false,

    pub fn init(self: *Sources, a: *App) !void {
        if (!self.signals_ready) {
            var set = linux.sigemptyset();
            for ([_]linux.SIG{ .TERM, .INT, .HUP, .USR1, .USR2, .CHLD, .PIPE }) |sg| linux.sigaddset(&set, sg);
            _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
            // PIPE stays blocked (EPIPE is handled at the call site); the rest go to signalfd.
            var fdset = linux.sigemptyset();
            for ([_]linux.SIG{ .TERM, .INT, .HUP, .USR1, .USR2, .CHLD }) |sg| linux.sigaddset(&fdset, sg);
            self.sigfd = @intCast(try sys.check(linux.signalfd(-1, &fdset, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)));
            try a.epoll.add(self.sigfd, @intFromEnum(Tag.signal));
            self.signals_ready = true;
        }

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
            else => {},
        }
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
        _ = .{ self, ws };
    }
    pub fn hyprWorkspace(self: *Sources, sel: []const u8) void {
        _ = .{ self, sel };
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

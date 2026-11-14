//! Thin wrappers over raw Linux syscalls (std.os.linux). No std.Io, so no hidden threads.
const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;

pub const Error = error{Syscall};

pub fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        else => error.Syscall,
    };
}

pub fn errnoOf(rc: usize) linux.E {
    return linux.errno(rc);
}

pub fn close(fd: fd_t) void {
    if (fd >= 0) _ = linux.close(fd);
}

/// read() that retries on EINTR. Returns 0 on EAGAIN.
pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.Syscall,
        }
    }
}

pub fn writeAll(fd: fd_t, data: []const u8) Error!void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, data.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => continue,
            else => return error.Syscall,
        }
    }
}

/// Open + read a whole small file into `buf`. Returns the filled slice.
pub fn readFile(path: [*:0]const u8, buf: []u8) Error![]u8 {
    const fd: fd_t = @intCast(try check(linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)));
    defer close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = try read(fd, buf[n..]);
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

/// Read a whole file into a NUL-terminated arena buffer (load time).
pub fn readFileAlloc(a: std.mem.Allocator, path: [*:0]const u8, max: usize) ![:0]u8 {
    const fd = try openRead(path);
    defer close(fd);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (list.items.len < max) {
        const n = try read(fd, &chunk);
        if (n == 0) break;
        try list.appendSlice(a, chunk[0..n]);
    }
    return list.toOwnedSliceSentinel(a, 0);
}

/// pread from offset 0 of an fd kept open (used for /proc files: no open() per poll).
pub fn preadAll(fd: fd_t, buf: []u8) Error![]u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.pread(fd, buf.ptr + n, buf.len - n, @intCast(n));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += rc;
            },
            .INTR => continue,
            else => return error.Syscall,
        }
    }
    return buf[0..n];
}

pub fn openRead(path: [*:0]const u8) Error!fd_t {
    return @intCast(try check(linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)));
}

pub fn monotonicNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn monotonicMs() u64 {
    return monotonicNs() / std.time.ns_per_ms;
}

pub fn realtimeSec() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

// ---------------------------------------------------------------- epoll

pub const Epoll = struct {
    fd: fd_t,

    pub fn init() Error!Epoll {
        return .{ .fd = @intCast(try check(linux.epoll_create1(linux.EPOLL.CLOEXEC))) };
    }

    pub fn add(self: Epoll, fd: fd_t, tag: u64) Error!void {
        var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = tag } };
        _ = try check(linux.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, fd, &ev));
    }

    pub fn modify(self: Epoll, fd: fd_t, tag: u64, events: u32) Error!void {
        var ev: linux.epoll_event = .{ .events = events, .data = .{ .u64 = tag } };
        _ = try check(linux.epoll_ctl(self.fd, linux.EPOLL.CTL_MOD, fd, &ev));
    }

    pub fn remove(self: Epoll, fd: fd_t) void {
        _ = linux.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    pub fn wait(self: Epoll, events: []linux.epoll_event, timeout_ms: i32) usize {
        const rc = linux.epoll_wait(self.fd, events.ptr, @intCast(events.len), timeout_ms);
        return switch (linux.errno(rc)) {
            .SUCCESS => rc,
            else => 0, // EINTR
        };
    }
};

// ---------------------------------------------------------------- timerfd

pub const Timer = struct {
    fd: fd_t,

    pub fn init(clock: linux.timerfd_clockid_t) Error!Timer {
        return .{ .fd = @intCast(try check(linux.timerfd_create(clock, .{ .CLOEXEC = true, .NONBLOCK = true }))) };
    }

    pub fn deinit(self: *Timer) void {
        close(self.fd);
        self.fd = -1;
    }

    fn ts(ns: u64) linux.timespec {
        return .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    }

    /// Arm relative (one-shot if interval_ns == 0).
    pub fn armRel(self: Timer, first_ns: u64, interval_ns: u64) void {
        const spec: linux.itimerspec = .{ .it_value = ts(@max(first_ns, 1)), .it_interval = ts(interval_ns) };
        _ = linux.timerfd_settime(self.fd, .{}, &spec, null);
    }

    /// Arm at an absolute time of the timer's clock.
    pub fn armAbs(self: Timer, abs_ns: u64, cancel_on_set: bool) void {
        const spec: linux.itimerspec = .{ .it_value = ts(@max(abs_ns, 1)), .it_interval = ts(0) };
        _ = linux.timerfd_settime(self.fd, .{ .ABSTIME = true, .CANCEL_ON_SET = cancel_on_set }, &spec, null);
    }

    pub fn disarm(self: Timer) void {
        const spec: linux.itimerspec = .{ .it_value = ts(0), .it_interval = ts(0) };
        // it_value of 0 disarms; ts(0) gives {0,0}.
        var s = spec;
        s.it_value = .{ .sec = 0, .nsec = 0 };
        _ = linux.timerfd_settime(self.fd, .{}, &s, null);
    }

    /// Consume the expiration count. Returns error.Canceled when a CANCEL_ON_SET timer
    /// was cancelled by a clock change.
    pub fn consume(self: Timer) error{Canceled}!u64 {
        var n: u64 = 0;
        const rc = linux.read(self.fd, @ptrCast(&n), 8);
        return switch (linux.errno(rc)) {
            .SUCCESS => n,
            .CANCELED => error.Canceled,
            else => 0,
        };
    }
};

// ---------------------------------------------------------------- env

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

pub fn env(name: [*:0]const u8) ?[]const u8 {
    const v = getenv(name) orelse return null;
    return std.mem.span(v);
}

/// Logging without std.Io: format into a stack buffer, single write(2) to stderr.
pub fn log(comptime level: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "bar: " ++ level ++ ": " ++ fmt ++ "\n", args) catch blk: {
        buf[buf.len - 4 ..].* = "...\n".*;
        break :blk buf[0..];
    };
    writeAll(2, s) catch {};
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    log("info", fmt, args);
}
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    log("warning", fmt, args);
}
pub fn err(comptime fmt: []const u8, args: anytype) void {
    log("error", fmt, args);
}

/// Startup timeline (BAR_TIMING=1): milliseconds since process start.
pub var t0_ns: u64 = 0;
pub fn mark(comptime what: []const u8) void {
    if (env("BAR_TIMING") == null) return;
    info("t+{d:.1} ms: " ++ what, .{@as(f64, @floatFromInt(monotonicNs() - t0_ns)) / 1e6});
}

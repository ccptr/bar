//! Deadline scheduler behind one CLOCK_MONOTONIC timerfd. Periodic jobs are aligned to
//! multiples of their interval, so jobs with related intervals (10 s, 30 s, 60 s) fire
//! in the same wakeup instead of three separate ones.
const std = @import("std");

pub const max_jobs = 64;

pub const Sched = struct {
    /// Absolute deadline in ms (0 = idle).
    next: [max_jobs]u64 = @splat(0),
    interval: [max_jobs]u64 = @splat(0),

    fn aligned(now: u64, interval: u64) u64 {
        return (now / interval + 1) * interval;
    }

    /// Run job `i` every `interval_ms`, first at the next aligned boundary.
    pub fn every(self: *Sched, i: usize, interval_ms: u64, now: u64) void {
        self.interval[i] = interval_ms;
        self.next[i] = if (interval_ms == 0) 0 else aligned(now, interval_ms);
    }

    /// Run job `i` once after `delay_ms` (keeps its periodic schedule afterwards).
    pub fn soon(self: *Sched, i: usize, delay_ms: u64, now: u64) void {
        const t = now + delay_ms;
        if (self.next[i] == 0 or t < self.next[i]) self.next[i] = t;
    }

    pub fn stop(self: *Sched, i: usize) void {
        self.next[i] = 0;
        self.interval[i] = 0;
    }

    pub fn earliest(self: *const Sched) ?u64 {
        var best: ?u64 = null;
        for (self.next) |n| if (n != 0 and (best == null or n < best.?)) {
            best = n;
        };
        return best;
    }

    /// Mark jobs due at `now` (with slack for coalescing) and reschedule them.
    pub fn takeDue(self: *Sched, now: u64, slack: u64, due: *[max_jobs]bool) usize {
        var count: usize = 0;
        for (&self.next, self.interval, due) |*n, iv, *d| {
            d.* = n.* != 0 and n.* <= now + slack;
            if (!d.*) continue;
            count += 1;
            n.* = if (iv == 0) 0 else aligned(now + slack, iv);
        }
        return count;
    }
};

test "aligned periodic jobs coalesce" {
    var s: Sched = .{};
    const now: u64 = 1_000_123;
    s.every(0, 10_000, now); // cpu
    s.every(1, 30_000, now); // memory
    s.every(2, 60_000, now); // battery
    try std.testing.expectEqual(@as(?u64, 1_010_000), s.earliest());
    var due: [max_jobs]bool = undefined;
    // Walk a simulated minute and count wakeups (= distinct deadlines).
    var t: u64 = now;
    var wakeups: usize = 0;
    var runs = [3]usize{ 0, 0, 0 };
    while (s.earliest()) |e| {
        if (e > now + 60_000) break;
        t = e;
        wakeups += 1;
        _ = s.takeDue(t, 5, &due);
        for (0..3) |i| if (due[i]) {
            runs[i] += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 6), wakeups); // only the cpu cadence
    try std.testing.expectEqual(@as(usize, 6), runs[0]);
    try std.testing.expectEqual(@as(usize, 2), runs[1]);
    try std.testing.expectEqual(@as(usize, 1), runs[2]);
}

test "one-shot soon and stop" {
    var s: Sched = .{};
    s.every(0, 60_000, 0);
    s.soon(0, 2_000, 0);
    try std.testing.expectEqual(@as(?u64, 2_000), s.earliest());
    var due: [max_jobs]bool = undefined;
    try std.testing.expectEqual(@as(usize, 1), s.takeDue(2_000, 5, &due));
    try std.testing.expectEqual(@as(?u64, 60_000), s.earliest()); // back on its period
    s.soon(1, 500, 2_000); // a pure one-shot job
    _ = s.takeDue(2_500, 0, &due);
    try std.testing.expect(due[1]);
    try std.testing.expectEqual(@as(u64, 0), s.next[1]);
    s.stop(0);
    try std.testing.expectEqual(@as(?u64, null), s.earliest());
}

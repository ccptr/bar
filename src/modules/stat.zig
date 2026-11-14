//! Pure /proc parsers and threshold helpers (tested).
const std = @import("std");

pub const CpuTimes = struct {
    total: u64 = 0,
    idle: u64 = 0,
};

/// First line of /proc/stat: "cpu  user nice system idle iowait irq softirq steal ...".
pub fn parseCpu(buf: []const u8) ?CpuTimes {
    if (!std.mem.startsWith(u8, buf, "cpu ")) return null;
    const end = std.mem.indexOfScalar(u8, buf, '\n') orelse buf.len;
    var it = std.mem.tokenizeScalar(u8, buf[4..end], ' ');
    var t: CpuTimes = .{};
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= 8) break; // guest/guest_nice are already included in user/nice
        const v = std.fmt.parseInt(u64, tok, 10) catch return null;
        t.total += v;
        if (i == 3 or i == 4) t.idle += v; // idle + iowait
    }
    if (i < 4) return null;
    return t;
}

pub fn usage(prev: CpuTimes, cur: CpuTimes) u8 {
    const dt = cur.total -| prev.total;
    if (dt == 0) return 0;
    const di = cur.idle -| prev.idle;
    const busy = dt -| di;
    return @intCast(@min(100, (busy * 100 + dt / 2) / dt));
}

/// Percentage of memory in use: (MemTotal - MemAvailable) / MemTotal, rounded.
pub fn parseMemPercent(buf: []const u8) ?u8 {
    var total: ?u64 = null;
    var avail: ?u64 = null;
    var it = std.mem.splitScalar(u8, buf, '\n');
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        var vt = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const v = std.fmt.parseInt(u64, vt.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, key, "MemTotal")) total = v;
        if (std.mem.eql(u8, key, "MemAvailable")) avail = v;
        if (total != null and avail != null) break;
    }
    const t = total orelse return null;
    const a = avail orelse return null;
    if (t == 0) return null;
    return @intCast(@min(100, ((t -| a) * 100 + t / 2) / t));
}

pub fn stateColor(v: u8, warning: ?u8, critical: ?u8, normal: u32, warn_c: u32, crit_c: u32) u32 {
    if (critical) |c| if (v >= c) return crit_c;
    if (warning) |w| if (v >= w) return warn_c;
    return normal;
}

/// Waybar's icon selection: idx = value / (100 / n), clamped.
pub fn iconIndex(value: u32, n: usize) usize {
    if (n == 0) return 0;
    const step = @max(1, 100 / @as(u32, @intCast(n)));
    return @min(n - 1, value / step);
}

test "parse /proc/stat" {
    const s = "cpu  4705 356 584 3699 23 23 0 0 0 0\ncpu0 1393 280 278 913 6 9 0 0 0 0\n";
    const t = parseCpu(s).?;
    try std.testing.expectEqual(@as(u64, 4705 + 356 + 584 + 3699 + 23 + 23), t.total);
    try std.testing.expectEqual(@as(u64, 3699 + 23), t.idle);
    try std.testing.expectEqual(@as(?CpuTimes, null), parseCpu("intr 1 2 3"));
    const later: CpuTimes = .{ .total = t.total + 100, .idle = t.idle + 91 };
    try std.testing.expectEqual(@as(u8, 9), usage(t, later));
    try std.testing.expectEqual(@as(u8, 0), usage(t, t));
}

test "parse /proc/meminfo" {
    const s =
        \\MemTotal:        7965720 kB
        \\MemFree:          123456 kB
        \\MemAvailable:    4141176 kB
        \\Buffers:            1234 kB
        \\
    ;
    try std.testing.expectEqual(@as(?u8, 48), parseMemPercent(s));
    try std.testing.expectEqual(@as(?u8, null), parseMemPercent("MemTotal: 10 kB\n"));
}

test "thresholds and icon index" {
    try std.testing.expectEqual(@as(u32, 1), stateColor(69, 70, 90, 1, 2, 3));
    try std.testing.expectEqual(@as(u32, 2), stateColor(70, 70, 90, 1, 2, 3));
    try std.testing.expectEqual(@as(u32, 3), stateColor(95, 70, 90, 1, 2, 3));
    try std.testing.expectEqual(@as(u32, 1), stateColor(95, null, null, 1, 2, 3));
    try std.testing.expectEqual(@as(usize, 0), iconIndex(19, 5));
    try std.testing.expectEqual(@as(usize, 1), iconIndex(20, 5));
    try std.testing.expectEqual(@as(usize, 4), iconIndex(100, 5));
    try std.testing.expectEqual(@as(usize, 2), iconIndex(100, 3));
    try std.testing.expectEqual(@as(usize, 1), iconIndex(50, 3));
    try std.testing.expectEqual(@as(usize, 3), iconIndex(80, 4));
}

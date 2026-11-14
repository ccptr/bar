//! Clock: a CLOCK_REALTIME timerfd armed at each minute boundary
//! (TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, so suspend and clock changes re-arm it).
const std = @import("std");
const c = @import("c");
const format = @import("../format.zig");
const sys = @import("../sys.zig");
const M = @import("../module.zig");

pub const State = struct {
    alt: bool = false,
};

const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub const Fields = struct {
    wday: u32,
    mday: u32,
    mon: u32, // 0..11
    year: u32,
    hour: u32,
    min: u32,

    pub fn placeholder(self: Fields, id: u8, out: *format.Text, col: ?u32) void {
        switch (id) {
            0 => out.putUtf8(weekdays[self.wday % 7], col),
            1 => out.put2(self.mday, col),
            2 => out.putUtf8(months[self.mon % 12], col),
            3 => out.put2(self.mon + 1, col),
            4 => out.putInt(self.year, col),
            5 => out.put2(self.hour, col),
            6 => out.put2(self.min, col),
            else => {},
        }
    }
};

pub fn update(m: *M.Module, ctx: *const M.Ctx) void {
    const t: c.time_t = @intCast(sys.realtimeSec());
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&t, &tm) == null) return;
    const fields: Fields = .{
        .wday = @intCast(tm.tm_wday),
        .mday = @intCast(tm.tm_mday),
        .mon = @intCast(tm.tm_mon),
        .year = @intCast(tm.tm_year + 1900),
        .hour = @intCast(tm.tm_hour),
        .min = @intCast(tm.tm_min),
    };
    const sp = m.spec.spec.clock;
    var text: format.Text = .{};
    format.expand(if (m.st.clock.alt) sp.format_alt else sp.format, &text, fields);
    m.setText(ctx, &text);
}

pub fn toggle(m: *M.Module, ctx: *const M.Ctx) void {
    m.st.clock.alt = !m.st.clock.alt;
    update(m, ctx);
}

/// Next minute boundary (CLOCK_REALTIME ns) after `now_s`.
pub fn nextMinuteNs(now_s: i64) u64 {
    const next = @divFloor(now_s, 60) * 60 + 60;
    return @as(u64, @intCast(next)) * std.time.ns_per_s;
}

test "clock fields format like waybar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = @import("../config.zig");
    var d: config.Diag = .{};
    const l = try config.defaults(arena.allocator(), &d);
    const sp = l.modules[2].spec.clock;
    const f: Fields = .{ .wday = 6, .mday = 14, .mon = 10, .year = 2026, .hour = 13, .min = 31 };
    var t: format.Text = .{};
    format.expand(sp.format, &t, f);
    var buf: [64]u8 = undefined;
    for (t.slice(), 0..) |cp, i| buf[i] = @intCast(cp);
    try std.testing.expectEqualStrings("Sat 14 Nov   13:31", buf[0..t.len]);
    t.reset();
    format.expand(sp.format_alt, &t, Fields{ .wday = 0, .mday = 7, .mon = 0, .year = 2026, .hour = 9, .min = 5 });
    for (t.slice(), 0..) |cp, i| buf[i] = @intCast(cp);
    try std.testing.expectEqualStrings("2026-01-07   09:05", buf[0..t.len]);
}

test "next minute boundary" {
    try std.testing.expectEqual(@as(u64, 120 * std.time.ns_per_s), nextMinuteNs(61));
    try std.testing.expectEqual(@as(u64, 120 * std.time.ns_per_s), nextMinuteNs(60));
    try std.testing.expectEqual(@as(u64, 60 * std.time.ns_per_s), nextMinuteNs(59));
}

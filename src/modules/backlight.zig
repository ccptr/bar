//! Backlight: brightness via backlight uevents (sysfs brightness files do not reliably
//! support inotify); changes go through logind's Session.SetBrightness over sd-bus.
const std = @import("std");
const format = @import("../format.zig");
const sys = @import("../sys.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const State = struct {
    fd: sys.fd_t = -1,
    max: u32 = 0,
    cur: u32 = 0,
};

pub fn start(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.backlight;
    const dev = m.spec.spec.backlight.device;
    var pbuf: [128]u8 = undefined;
    var buf: [32]u8 = undefined;
    const maxp = std.fmt.bufPrintSentinel(&pbuf, "/sys/class/backlight/{s}/max_brightness", .{dev}, 0) catch return m.setAvailable(ctx, false);
    const data = sys.readFile(maxp, &buf) catch return m.setAvailable(ctx, false);
    s.max = std.fmt.parseInt(u32, std.mem.trim(u8, data, " \n"), 10) catch 0;
    if (s.max == 0) return m.setAvailable(ctx, false);
    const curp = std.fmt.bufPrintSentinel(&pbuf, "/sys/class/backlight/{s}/actual_brightness", .{dev}, 0) catch return;
    s.fd = sys.openRead(curp) catch return m.setAvailable(ctx, false);
    refresh(m, ctx);
}

pub fn stop(m: *M.Module) void {
    sys.close(m.st.backlight.fd);
    m.st.backlight.fd = -1;
}

pub fn matches(m: *const M.Module, devpath: []const u8) bool {
    const dev = m.spec.spec.backlight.device;
    return std.mem.endsWith(u8, devpath, dev) and devpath.len > dev.len and devpath[devpath.len - dev.len - 1] == '/';
}

pub fn refresh(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.backlight;
    if (s.fd < 0) return;
    var buf: [32]u8 = undefined;
    const data = sys.preadAll(s.fd, &buf) catch return;
    s.cur = std.fmt.parseInt(u32, std.mem.trim(u8, data, " \n"), 10) catch return;
    render(m, ctx);
}

pub fn percent(cur: u32, max: u32) u32 {
    if (max == 0) return 0;
    return @intCast((@as(u64, cur) * 100 + max / 2) / max);
}

/// Raw value for a step of `step` percent (0..100%); always moves at least one raw unit.
pub fn stepRaw(cur: u32, max: u32, step: i8) u32 {
    const pct: i32 = @intCast(percent(cur, max));
    const target_pct = std.math.clamp(pct + step, 0, 100);
    var raw: i64 = @intCast((@as(u64, @intCast(target_pct)) * max + 50) / 100);
    if (raw == cur) raw += if (step > 0) 1 else -1;
    return @intCast(std.math.clamp(raw, 0, max));
}

const Fill = struct {
    icon: u21,
    v: u32,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        if (id == 0) out.putColored(self.icon, col) else out.putInt(self.v, col);
    }
};

pub fn render(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.backlight;
    const sp = m.spec.spec.backlight;
    const p = percent(s.cur, s.max);
    var t: format.Text = .{};
    format.expand(sp.format, &t, Fill{ .icon = sp.icons[stat.iconIndex(p, sp.icons.len)], .v = p });
    m.setText(ctx, &t);
}

test "backlight percent and steps" {
    try std.testing.expectEqual(@as(u32, 100), percent(19393, 19393));
    try std.testing.expectEqual(@as(u32, 50), percent(9697, 19393));
    const up = stepRaw(9697, 19393, 1);
    try std.testing.expectEqual(@as(u32, 51), percent(up, 19393));
    const down = stepRaw(9697, 19393, -1);
    try std.testing.expectEqual(@as(u32, 49), percent(down, 19393));
    try std.testing.expectEqual(@as(u32, 19393), stepRaw(19393, 19393, 1));
    try std.testing.expectEqual(@as(u32, 0), stepRaw(200, 19393, -1)); // 1% -> 0%
    try std.testing.expectEqual(@as(u32, 0), stepRaw(0, 19393, -1)); // stays at 0
    try std.testing.expectEqual(@as(u32, 1), percent(stepRaw(0, 19393, 1), 19393)); // 0% -> 1%
    try std.testing.expectEqual(@as(u32, 0), stepRaw(1, 10, -1));
    // Small max: a step always moves.
    try std.testing.expectEqual(@as(u32, 8), stepRaw(7, 10, 1));
}

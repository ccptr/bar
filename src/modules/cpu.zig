//! CPU usage from /proc/stat (fd kept open, pread per poll; no open() per read).
const std = @import("std");
const format = @import("../format.zig");
const sys = @import("../sys.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const State = struct {
    fd: sys.fd_t = -1,
    prev: stat.CpuTimes = .{},
    has_prev: bool = false,
    usage: u8 = 0,
};

pub const Times = stat.CpuTimes;

pub fn start(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.cpu;
    s.fd = sys.openRead("/proc/stat") catch -1;
    if (s.fd < 0) return m.setAvailable(ctx, false);
    poll(m, ctx);
}

pub fn stop(m: *M.Module) void {
    sys.close(m.st.cpu.fd);
    m.st.cpu.fd = -1;
}

pub fn poll(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.cpu;
    var buf: [256]u8 = undefined; // the first line is all we need
    const data = sys.preadAll(s.fd, &buf) catch return;
    const t = stat.parseCpu(data) orelse return;
    s.usage = if (s.has_prev) stat.usage(s.prev, t) else stat.usage(.{}, t);
    s.prev = t;
    s.has_prev = true;
    render(m, ctx, s.usage);
}

const Fill = struct {
    icon: u21,
    v: u32,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        if (id == 0) out.putColored(self.icon, col) else out.putInt(self.v, col);
    }
};

pub fn render(m: *M.Module, ctx: *const M.Ctx, v: u8) void {
    const sp = switch (m.spec.spec) {
        .cpu => |x| x,
        .memory => |x| x,
        else => unreachable,
    };
    var t: format.Text = .{};
    format.expand(sp.format, &t, Fill{ .icon = sp.icon, .v = v });
    m.setText(ctx, &t);
    const fg = stat.stateColor(v, sp.warning, sp.critical, m.style().fg, sp.color_warning, sp.color_critical);
    m.setFg(ctx, fg, ctx.anim.state_color);
}

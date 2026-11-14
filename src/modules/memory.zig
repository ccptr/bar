//! Memory usage from /proc/meminfo (MemAvailable-based), fd kept open.
const sys = @import("../sys.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");
const cpu = @import("cpu.zig");

pub const State = struct {
    fd: sys.fd_t = -1,
};

pub fn start(m: *M.Module, ctx: *const M.Ctx) void {
    m.st.memory.fd = sys.openRead("/proc/meminfo") catch -1;
    if (m.st.memory.fd < 0) return m.setAvailable(ctx, false);
    poll(m, ctx);
}

pub fn stop(m: *M.Module) void {
    sys.close(m.st.memory.fd);
    m.st.memory.fd = -1;
}

pub fn poll(m: *M.Module, ctx: *const M.Ctx) void {
    var buf: [512]u8 = undefined; // MemTotal/MemFree/MemAvailable are the first lines
    const data = sys.preadAll(m.st.memory.fd, &buf) catch return;
    const pct = stat.parseMemPercent(data) orelse return;
    cpu.render(m, ctx, pct);
}

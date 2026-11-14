//! Volume of the default PipeWire sink (native API; the loop fd sits in bar's epoll).
const format = @import("../format.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const State = struct {
    pct: i32 = 0,
    muted: bool = false,
};

const Fill = struct {
    icon: u21,
    v: u32,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        if (id == 0) out.putColored(self.icon, col) else out.putInt(self.v, col);
    }
};

pub fn set(m: *M.Module, ctx: *const M.Ctx, available: bool, pct: i32, muted: bool) void {
    if (!available) return m.setAvailable(ctx, false);
    const s = &m.st.volume;
    s.pct = pct;
    s.muted = muted;
    const sp = m.spec.spec.volume;
    var t: format.Text = .{};
    const v: u32 = @intCast(@max(0, pct));
    if (muted) {
        format.expand(sp.format_muted, &t, Fill{ .icon = sp.icon_muted, .v = v });
    } else {
        format.expand(sp.format, &t, Fill{ .icon = sp.icons[stat.iconIndex(v, sp.icons.len)], .v = v });
    }
    m.setText(ctx, &t);
}

/// Target percentage for a scroll step, capped at max_volume.
pub fn stepTarget(cur: i32, step: i8, max: u8) i32 {
    return @max(0, @min(@as(i32, max), cur + step));
}

//! Power profile over D-Bus (ActiveProfile + PropertiesChanged); click cycles.
const format = @import("../format.zig");
const bus = @import("../bus.zig");
const M = @import("../module.zig");

pub const State = struct {
    profile: bus.Profile = .unknown,
};

const names = [_][]const u8{ "performance", "balanced", "power-saver", "unknown" };

const Fill = struct {
    icon: u21,
    name: []const u8,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        if (id == 0) out.putColored(self.icon, col) else out.putUtf8(self.name, col);
    }
};

pub fn set(m: *M.Module, ctx: *const M.Ctx, p: ?bus.Profile) void {
    const profile = p orelse return m.setAvailable(ctx, false);
    m.st.power_profile.profile = profile;
    const sp = m.spec.spec.power_profile;
    const icon = switch (profile) {
        .performance => sp.icons[0],
        .balanced => sp.icons[1],
        .power_saver, .unknown => sp.icons[2],
    };
    var t: format.Text = .{};
    format.expand(sp.format, &t, Fill{ .icon = icon, .name = names[@intFromEnum(profile)] });
    m.setText(ctx, &t);
    m.setRestBg(ctx, if (profile == .performance) sp.bg_performance else m.style().bg, ctx.anim.state_color);
}

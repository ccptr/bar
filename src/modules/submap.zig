//! Submap: shown only while a Hyprland submap is active (the `submap` event).
const format = @import("../format.zig");
const M = @import("../module.zig");

pub const State = struct {};

const Fill = struct {
    name: []const u8,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        _ = id;
        out.putUtf8(self.name, col);
    }
};

pub fn set(m: *M.Module, ctx: *const M.Ctx, name: []const u8) void {
    if (name.len == 0) {
        m.setAvailable(ctx, false);
        return;
    }
    var t: format.Text = .{};
    format.expand(m.spec.spec.submap.format, &t, Fill{ .name = name });
    m.setText(ctx, &t);
}

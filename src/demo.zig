//! BAR_DEMO=1: fill every text module with sample content from its own format, so the
//! layout and pills can be checked before the real sources are connected.
const std = @import("std");
const config = @import("config.zig");
const format = @import("format.zig");
const M = @import("module.zig");

const Filler = struct {
    kind: config.Kind,
    icon: u21,

    pub fn placeholder(self: Filler, id: u8, out: *format.Text, col: ?u32) void {
        const name = config.placeholders(self.kind)[id];
        if (std.mem.eql(u8, name, "icon")) return out.putColored(self.icon, col);
        if (std.mem.eql(u8, name, "essid")) return out.putUtf8("Jamie Reimer-5G", col);
        if (std.mem.eql(u8, name, "name")) return out.putUtf8("resize", col);
        if (std.mem.eql(u8, name, "volume") or std.mem.eql(u8, name, "percent")) return out.putInt(100, col);
        if (std.mem.eql(u8, name, "usage")) return out.putInt(9, col);
        if (std.mem.eql(u8, name, "percentage")) return out.putInt(48, col);
        if (std.mem.eql(u8, name, "capacity")) return out.putInt(19, col);
        if (std.mem.eql(u8, name, "read")) return out.putUtf8("12M", col);
        if (std.mem.eql(u8, name, "write")) return out.putUtf8("640K", col);
        if (std.mem.eql(u8, name, "latency")) return out.putUtf8("0.21", col);
        out.putUtf8("demo", col);
    }
};

pub fn fill(m: *M.Module, ctx: *const M.Ctx) void {
    const sp = m.spec.spec;
    var t: format.Text = .{};
    switch (sp) {
        .workspaces, .clock => return,
        .submap => |s| format.expand(s.format, &t, Filler{ .kind = .submap, .icon = 0 }),
        .network => |s| format.expand(s.formats[if (s.interface != null) 1 else 0], &t, Filler{ .kind = .network, .icon = if (s.interface != null) s.icons[0] else s.icons_wifi[3] }),
        .volume => |s| format.expand(s.format, &t, Filler{ .kind = .volume, .icon = s.icons[2] }),
        .backlight => |s| format.expand(s.format, &t, Filler{ .kind = .backlight, .icon = s.icons[2] }),
        .power_profile => |s| format.expand(s.format, &t, Filler{ .kind = .power_profile, .icon = s.icons[1] }),
        .cpu => |s| format.expand(s.format, &t, Filler{ .kind = .cpu, .icon = s.icon }),
        .memory => |s| format.expand(s.format, &t, Filler{ .kind = .memory, .icon = s.icon }),
        .disk => |s| format.expand(s.format, &t, Filler{ .kind = .disk, .icon = s.icon }),
        .battery => |s| format.expand(s.formats[1], &t, Filler{ .kind = .battery, .icon = s.icon_charging }),
    }
    m.setText(ctx, &t);
}

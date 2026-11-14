//! Network / VPN. Link, address and default-route state come from rtnetlink events
//! (no polling); SSID and signal from nl80211, refreshed every `interval` s on Wi-Fi.
const std = @import("std");
const format = @import("../format.zig");
const netlink = @import("../netlink.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const Mode = enum(u2) { wifi, ethernet, linked, disconnected };

pub const State = struct {
    mode: Mode = .disconnected,
    ifindex: i32 = 0,
    wireless: bool = false,
    info: netlink.Wifi.Info = .{},
    ifname: [16]u8 = undefined,
    ifname_len: u8 = 0,
    ip: [16]u8 = undefined,
    ip_len: u8 = 0,
};

/// Pick the link this module shows.
pub fn pickLink(net: *const netlink.NetState, iface: ?[]const u8) ?*const netlink.Link {
    if (iface) |name| return net.byName(name);
    if (net.defaultIf()) |l| return l;
    // No default route: a physical link that is up is "linked".
    for (net.links[0..net.n]) |*l| {
        if ((l.flags & netlink.IFF_LOOPBACK) != 0) continue;
        if (l.up() and (l.wireless or std.mem.startsWith(u8, l.nameSlice(), "en") or std.mem.startsWith(u8, l.nameSlice(), "eth"))) return l;
    }
    return null;
}

pub fn modeOf(l: ?*const netlink.Link) Mode {
    const link = l orelse return .disconnected;
    if (!link.up()) return .disconnected;
    if (!link.hasAddr()) return .linked;
    return if (link.wireless) .wifi else .ethernet;
}

/// Re-evaluate from netlink state. Returns true when on Wi-Fi (signal polling wanted).
pub fn update(m: *M.Module, ctx: *const M.Ctx, net: *const netlink.NetState, wifi: *netlink.Wifi) bool {
    const s = &m.st.network;
    const sp = m.spec.spec.network;
    const l = pickLink(net, sp.interface);
    const mode = modeOf(l);
    const index = if (l) |x| x.index else 0;
    if (mode == .wifi and (s.mode != .wifi or s.ifindex != index)) {
        s.info = wifi.query(index);
    }
    s.mode = mode;
    s.ifindex = index;
    if (l) |x| {
        @memcpy(s.ifname[0..x.name_len], x.name[0..x.name_len]);
        s.ifname_len = x.name_len;
        @memcpy(s.ip[0..x.ip_len], x.ip[0..x.ip_len]);
        s.ip_len = x.ip_len;
    } else {
        s.ifname_len = 0;
        s.ip_len = 0;
    }
    render(m, ctx);
    return mode == .wifi;
}

pub fn refreshSignal(m: *M.Module, ctx: *const M.Ctx, wifi: *netlink.Wifi) void {
    const s = &m.st.network;
    if (s.mode != .wifi) return;
    s.info = wifi.query(s.ifindex);
    render(m, ctx);
}

const Fill = struct {
    s: *const State,
    icon: u21,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        const s = self.s;
        switch (id) {
            0 => out.putColored(self.icon, col),
            1 => out.putUtf8(s.info.ssid[0..s.info.ssid_len], col),
            2 => out.putUtf8(s.ifname[0..s.ifname_len], col),
            3 => out.putInt(if (s.info.signal) |d| netlink.signalPercent(d) else 0, col),
            4 => out.putUtf8(s.ip[0..s.ip_len], col),
            else => {},
        }
    }
};

fn render(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.network;
    const sp = m.spec.spec.network;
    const icon = switch (s.mode) {
        .wifi => sp.icons_wifi[stat.iconIndex(if (s.info.signal) |d| netlink.signalPercent(d) else 0, sp.icons_wifi.len)],
        .ethernet => sp.icons[0],
        .linked => sp.icons[1],
        .disconnected => sp.icons[2],
    };
    var t: format.Text = .{};
    format.expand(sp.formats[@intFromEnum(s.mode)], &t, Fill{ .s = s, .icon = icon });
    m.setText(ctx, &t);
}

test "mode selection" {
    var l: netlink.Link = .{ .index = 3, .flags = netlink.IFF_UP | netlink.IFF_LOWER_UP, .wireless = true };
    try std.testing.expectEqual(Mode.linked, modeOf(&l));
    l.v4 = 1;
    try std.testing.expectEqual(Mode.wifi, modeOf(&l));
    l.wireless = false;
    try std.testing.expectEqual(Mode.ethernet, modeOf(&l));
    l.flags = netlink.IFF_UP;
    try std.testing.expectEqual(Mode.disconnected, modeOf(&l));
    try std.testing.expectEqual(Mode.disconnected, modeOf(null));
}

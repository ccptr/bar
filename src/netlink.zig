//! Netlink: rtnetlink link/address/route tracking (VPN + network modules), kernel
//! uevents (battery, backlight), and nl80211 queries (SSID, signal). Parsing is pure
//! and allocation-free; sockets are thin wrappers.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

// ---- constants (checked against <linux/rtnetlink.h>, <linux/nl80211.h>)
pub const RTM_NEWLINK = 16;
pub const RTM_DELLINK = 17;
pub const RTM_GETLINK = 18;
pub const RTM_NEWADDR = 20;
pub const RTM_DELADDR = 21;
pub const RTM_GETADDR = 22;
pub const RTM_NEWROUTE = 24;
pub const RTM_DELROUTE = 25;
pub const RTM_GETROUTE = 26;
pub const RTMGRP_LINK = 1;
pub const RTMGRP_IPV4_IFADDR = 0x10;
pub const RTMGRP_IPV4_ROUTE = 0x40;
pub const RTMGRP_IPV6_IFADDR = 0x100;
pub const IFLA_IFNAME = 3;
pub const IFA_ADDRESS = 1;
pub const IFA_LOCAL = 2;
pub const RTA_OIF = 4;
pub const RTA_PRIORITY = 6;
pub const RTA_TABLE = 15;
pub const RT_TABLE_MAIN = 254;
pub const IFF_UP = 1;
pub const IFF_LOOPBACK = 8;
pub const IFF_RUNNING = 0x40;
pub const IFF_LOWER_UP = 0x10000;
pub const NLM_F_REQUEST = 1;
pub const NLM_F_DUMP = 0x300;
pub const NLMSG_ERROR = 2;
pub const NLMSG_DONE = 3;
pub const GENL_ID_CTRL = 16;
pub const CTRL_CMD_GETFAMILY = 3;
pub const CTRL_ATTR_FAMILY_ID = 1;
pub const CTRL_ATTR_FAMILY_NAME = 2;
pub const NL80211_CMD_GET_INTERFACE = 5;
pub const NL80211_CMD_GET_STATION = 17;
pub const NL80211_ATTR_IFINDEX = 3;
pub const NL80211_ATTR_STA_INFO = 21;
pub const NL80211_ATTR_SSID = 52;
pub const NL80211_STA_INFO_SIGNAL = 7;
pub const NL80211_STA_INFO_SIGNAL_AVG = 13;

pub const Hdr = extern struct {
    len: u32,
    type: u16,
    flags: u16,
    seq: u32,
    pid: u32,
};

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// Iterate netlink messages in a datagram.
pub const MsgIter = struct {
    buf: []const u8,
    off: usize = 0,

    pub const Msg = struct { hdr: Hdr, payload: []const u8 };

    pub fn next(self: *MsgIter) ?Msg {
        if (self.off + @sizeOf(Hdr) > self.buf.len) return null;
        const h = std.mem.bytesToValue(Hdr, self.buf[self.off..][0..@sizeOf(Hdr)]);
        if (h.len < @sizeOf(Hdr) or self.off + h.len > self.buf.len) return null;
        const m: Msg = .{ .hdr = h, .payload = self.buf[self.off + @sizeOf(Hdr) .. self.off + h.len] };
        self.off += align4(h.len);
        return m;
    }
};

/// Iterate rtattr / nlattr (same layout: u16 len, u16 type).
pub const AttrIter = struct {
    buf: []const u8,
    off: usize = 0,

    pub const Attr = struct { type: u16, data: []const u8 };

    pub fn next(self: *AttrIter) ?Attr {
        if (self.off + 4 > self.buf.len) return null;
        const len = std.mem.readInt(u16, self.buf[self.off..][0..2], .little);
        const typ = std.mem.readInt(u16, self.buf[self.off + 2 ..][0..2], .little) & 0x3fff;
        if (len < 4 or self.off + len > self.buf.len) return null;
        const a: Attr = .{ .type = typ, .data = self.buf[self.off + 4 .. self.off + len] };
        self.off += align4(len);
        return a;
    }
};

fn rd(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}

// ================================================================= link state

pub const Link = struct {
    index: i32,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    flags: u32 = 0,
    wireless: bool = false,
    v4: u8 = 0,
    v6: u8 = 0,
    ip: [16]u8 = @splat(0),
    ip_len: u8 = 0,

    pub fn nameSlice(self: *const Link) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn up(self: *const Link) bool {
        return (self.flags & IFF_UP) != 0 and (self.flags & (IFF_LOWER_UP | IFF_RUNNING)) != 0;
    }
    pub fn hasAddr(self: *const Link) bool {
        return self.v4 + self.v6 > 0;
    }
};

pub const NetState = struct {
    links: [24]Link = undefined,
    n: u8 = 0,
    routes: [8]struct { oif: i32, metric: u32 } = undefined,
    nroutes: u8 = 0,
    /// Bumped on every change, so modules can skip work when nothing changed.
    gen: u32 = 0,

    pub fn find(self: *NetState, index: i32) ?*Link {
        for (self.links[0..self.n]) |*l| if (l.index == index) return l;
        return null;
    }

    pub fn byName(self: *const NetState, name: []const u8) ?*const Link {
        for (self.links[0..self.n]) |*l| if (std.mem.eql(u8, l.nameSlice(), name)) return l;
        return null;
    }

    pub fn byIndex(self: *const NetState, index: i32) ?*const Link {
        for (self.links[0..self.n]) |*l| if (l.index == index) return l;
        return null;
    }

    /// Interface of the lowest-metric IPv4 default route in the main table.
    pub fn defaultIf(self: *const NetState) ?*const Link {
        var best: ?usize = null;
        for (self.routes[0..self.nroutes], 0..) |r, i| {
            if (best == null or r.metric < self.routes[best.?].metric) best = i;
        }
        return self.byIndex((self.routes[best orelse return null]).oif);
    }

    /// Apply one rtnetlink message. `isWireless` is consulted for new links.
    pub fn apply(self: *NetState, typ: u16, p: []const u8, isWireless: *const fn ([]const u8) bool) void {
        switch (typ) {
            RTM_NEWLINK, RTM_DELLINK => {
                if (p.len < 16) return;
                const index = rd(i32, p, 4);
                const flags = rd(u32, p, 8);
                if (typ == RTM_DELLINK) {
                    for (self.links[0..self.n], 0..) |l, i| if (l.index == index) {
                        self.links[i] = self.links[self.n - 1];
                        self.n -= 1;
                        break;
                    };
                    self.gen +%= 1;
                    return;
                }
                const l = self.find(index) orelse blk: {
                    if (self.n == self.links.len) return;
                    self.links[self.n] = .{ .index = index };
                    self.n += 1;
                    break :blk &self.links[self.n - 1];
                };
                l.flags = flags;
                var it: AttrIter = .{ .buf = p[16..] };
                while (it.next()) |a| if (a.type == IFLA_IFNAME) {
                    const name = std.mem.sliceTo(a.data, 0);
                    const len = @min(name.len, l.name.len);
                    const changed = !std.mem.eql(u8, l.name[0..l.name_len], name[0..len]);
                    @memcpy(l.name[0..len], name[0..len]);
                    l.name_len = @intCast(len);
                    if (changed) l.wireless = isWireless(l.nameSlice());
                };
                self.gen +%= 1;
            },
            RTM_NEWADDR, RTM_DELADDR => {
                if (p.len < 8) return;
                const family = p[0];
                const scope = p[3];
                const index = rd(i32, p, 4);
                if (scope != 0) return; // only global addresses count as "connected"
                const l = self.find(index) orelse return;
                const add = typ == RTM_NEWADDR;
                if (family == linux.AF.INET) {
                    l.v4 = if (add) l.v4 +| 1 else l.v4 -| 1;
                    if (add) {
                        var it: AttrIter = .{ .buf = p[8..] };
                        var addr: ?[]const u8 = null;
                        while (it.next()) |a| {
                            if (a.type == IFA_LOCAL and a.data.len == 4) addr = a.data;
                            if (a.type == IFA_ADDRESS and a.data.len == 4 and addr == null) addr = a.data;
                        }
                        if (addr) |ad| {
                            const s = std.fmt.bufPrint(&l.ip, "{d}.{d}.{d}.{d}", .{ ad[0], ad[1], ad[2], ad[3] }) catch "";
                            l.ip_len = @intCast(s.len);
                        }
                    } else if (l.v4 == 0) l.ip_len = 0;
                } else if (family == linux.AF.INET6) {
                    l.v6 = if (add) l.v6 +| 1 else l.v6 -| 1;
                }
                self.gen +%= 1;
            },
            RTM_NEWROUTE, RTM_DELROUTE => {
                if (p.len < 12) return;
                const family = p[0];
                const dst_len = p[1];
                var table: u32 = p[4];
                if (family != linux.AF.INET or dst_len != 0) return;
                var oif: i32 = 0;
                var metric: u32 = 0;
                var it: AttrIter = .{ .buf = p[12..] };
                while (it.next()) |a| switch (a.type) {
                    RTA_OIF => if (a.data.len >= 4) {
                        oif = rd(i32, a.data, 0);
                    },
                    RTA_PRIORITY => if (a.data.len >= 4) {
                        metric = rd(u32, a.data, 0);
                    },
                    RTA_TABLE => if (a.data.len >= 4) {
                        table = rd(u32, a.data, 0);
                    },
                    else => {},
                };
                if (table != RT_TABLE_MAIN or oif == 0) return;
                var found: ?usize = null;
                for (self.routes[0..self.nroutes], 0..) |r, i| if (r.oif == oif and r.metric == metric) {
                    found = i;
                };
                if (typ == RTM_NEWROUTE) {
                    if (found == null and self.nroutes < self.routes.len) {
                        self.routes[self.nroutes] = .{ .oif = oif, .metric = metric };
                        self.nroutes += 1;
                    }
                } else if (found) |i| {
                    self.routes[i] = self.routes[self.nroutes - 1];
                    self.nroutes -= 1;
                }
                self.gen +%= 1;
            },
            else => {},
        }
    }
};

pub fn sysfsWireless(name: []const u8) bool {
    var buf: [96]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "/sys/class/net/{s}/phy80211", .{name}, 0) catch return false;
    return sys.errnoOf(linux.access(p, linux.F_OK)) == .SUCCESS;
}

// ================================================================= sockets

pub fn open(protocol: u32, groups: u32) !sys.fd_t {
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, protocol)));
    errdefer sys.close(fd);
    var addr: linux.sockaddr.nl = .{ .pid = 0, .groups = groups };
    _ = try sys.check(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl)));
    return fd;
}

/// Send a request: header + fixed payload (+ attrs already appended in `body`).
pub fn send(fd: sys.fd_t, typ: u16, flags: u16, seq: u32, body: []const u8) !void {
    var buf: [256]u8 = undefined;
    const len = @sizeOf(Hdr) + body.len;
    if (len > buf.len) return error.TooLong;
    const h: Hdr = .{ .len = @intCast(len), .type = typ, .flags = flags | NLM_F_REQUEST, .seq = seq, .pid = 0 };
    @memcpy(buf[0..@sizeOf(Hdr)], std.mem.asBytes(&h));
    @memcpy(buf[@sizeOf(Hdr)..len], body);
    var addr: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
    const rc = linux.sendto(fd, &buf, len, 0, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl));
    _ = try sys.check(rc);
}

/// Dump request with a family-only payload (rtgenmsg padded to the right struct size).
pub fn dump(fd: sys.fd_t, typ: u16, seq: u32) !void {
    var body: [16]u8 = @splat(0);
    body[0] = linux.AF.UNSPEC;
    const size: usize = switch (typ) {
        RTM_GETLINK => 16, // ifinfomsg
        RTM_GETADDR => 8, // ifaddrmsg
        else => 12, // rtmsg
    };
    if (typ == RTM_GETROUTE) body[0] = linux.AF.INET;
    try send(fd, typ, NLM_F_DUMP, seq, body[0..size]);
}

// ================================================================= uevent

pub const Uevent = struct {
    action: []const u8 = "",
    subsystem: []const u8 = "",
    devpath: []const u8 = "",
    ps_name: []const u8 = "",
    ps_status: []const u8 = "",
    ps_capacity: ?u8 = null,
    ps_online: ?bool = null,
};

/// Parse a kernel uevent datagram ("action@devpath\0KEY=VALUE\0...").
/// Messages from udevd ("libudev" header) are rejected.
pub fn parseUevent(buf: []const u8) ?Uevent {
    if (std.mem.startsWith(u8, buf, "libudev")) return null;
    var u: Uevent = .{};
    var it = std.mem.splitScalar(u8, buf, 0);
    const head = it.next() orelse return null;
    if (std.mem.indexOfScalar(u8, head, '@') == null) return null;
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "ACTION")) u.action = v else if (std.mem.eql(u8, k, "SUBSYSTEM")) u.subsystem = v else if (std.mem.eql(u8, k, "DEVPATH")) u.devpath = v else if (std.mem.eql(u8, k, "POWER_SUPPLY_NAME")) u.ps_name = v else if (std.mem.eql(u8, k, "POWER_SUPPLY_STATUS")) u.ps_status = v else if (std.mem.eql(u8, k, "POWER_SUPPLY_CAPACITY")) {
            u.ps_capacity = std.fmt.parseInt(u8, v, 10) catch null;
        } else if (std.mem.eql(u8, k, "POWER_SUPPLY_ONLINE")) {
            u.ps_online = std.mem.eql(u8, v, "1");
        }
    }
    return u;
}

// ================================================================= nl80211

pub const Wifi = struct {
    fd: sys.fd_t = -1,
    family: u16 = 0,
    seq: u32 = 1,

    pub fn init(self: *Wifi) !void {
        self.fd = try open(16, 0); // NETLINK_GENERIC
        errdefer {
            sys.close(self.fd);
            self.fd = -1;
        }
        const tv: linux.timeval = .{ .sec = 0, .usec = 200_000 };
        _ = linux.setsockopt(self.fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
        // Resolve the "nl80211" family id.
        var body: [4 + 4 + 8]u8 = @splat(0);
        body[0] = CTRL_CMD_GETFAMILY;
        body[1] = 1;
        putAttr(body[4..], CTRL_ATTR_FAMILY_NAME, "nl80211\x00");
        var reply: [4096]u8 = undefined;
        const r = try self.call(GENL_ID_CTRL, 0, &body, &reply);
        var mi: MsgIter = .{ .buf = r };
        while (mi.next()) |m| {
            if (m.hdr.type != GENL_ID_CTRL or m.payload.len < 4) continue;
            var ai: AttrIter = .{ .buf = m.payload[4..] };
            while (ai.next()) |a| if (a.type == CTRL_ATTR_FAMILY_ID and a.data.len >= 2) {
                self.family = rd(u16, a.data, 0);
            };
        }
        if (self.family == 0) return error.NoNl80211;
    }

    pub fn deinit(self: *Wifi) void {
        sys.close(self.fd);
        self.fd = -1;
    }

    fn putAttr(dst: []u8, typ: u16, data: []const u8) void {
        std.mem.writeInt(u16, dst[0..2], @intCast(4 + data.len), .little);
        std.mem.writeInt(u16, dst[2..4], typ, .little);
        @memcpy(dst[4 .. 4 + data.len], data);
    }

    /// Blocking request/response (the kernel answers immediately; 200 ms timeout).
    fn call(self: *Wifi, typ: u16, flags: u16, body: []const u8, out: []u8) ![]u8 {
        self.seq +%= 1;
        try send(self.fd, typ, flags, self.seq, body);
        var n: usize = 0;
        // Read until NLMSG_DONE (dumps) or one non-multipart reply.
        while (n < out.len) {
            const rc = linux.recvfrom(self.fd, out.ptr + n, out.len - n, 0, null, null);
            switch (sys.errnoOf(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => {
                    // Non-blocking socket: wait briefly for the kernel's answer.
                    var pfd = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
                    if (linux.poll(&pfd, 1, 200) == 0) break;
                    continue;
                },
                else => return error.Recv,
            }
            const got = out[n .. n + rc];
            n += rc;
            var mi: MsgIter = .{ .buf = got };
            var done = (flags & NLM_F_DUMP) == 0;
            while (mi.next()) |m| {
                if (m.hdr.type == NLMSG_DONE or m.hdr.type == NLMSG_ERROR) done = true;
            }
            if (done) break;
        }
        return out[0..n];
    }

    pub const Info = struct {
        ssid: [32]u8 = undefined,
        ssid_len: u8 = 0,
        /// dBm, or null when not associated.
        signal: ?i8 = null,
    };

    pub fn query(self: *Wifi, ifindex: i32) Info {
        var info: Info = .{};
        if (self.fd < 0) return info;
        var body: [4 + 8]u8 = @splat(0);
        var reply: [8192]u8 = undefined;
        var idx: [4]u8 = undefined;
        std.mem.writeInt(i32, &idx, ifindex, .little);
        // SSID from GET_INTERFACE.
        body[0] = NL80211_CMD_GET_INTERFACE;
        body[1] = 1;
        putAttr(body[4..], NL80211_ATTR_IFINDEX, &idx);
        if (self.call(self.family, 0, &body, &reply)) |r| parseInterface(r, &info) else |_| {}
        // Signal from the station dump (the AP when associated).
        body[0] = NL80211_CMD_GET_STATION;
        if (self.call(self.family, NLM_F_DUMP, &body, &reply)) |r| parseStation(r, &info) else |_| {}
        return info;
    }
};

pub fn parseInterface(r: []const u8, info: *Wifi.Info) void {
    var mi: MsgIter = .{ .buf = r };
    while (mi.next()) |m| {
        if (m.hdr.type < 16 or m.payload.len < 4) continue;
        var ai: AttrIter = .{ .buf = m.payload[4..] };
        while (ai.next()) |a| if (a.type == NL80211_ATTR_SSID) {
            const n = @min(a.data.len, info.ssid.len);
            @memcpy(info.ssid[0..n], a.data[0..n]);
            info.ssid_len = @intCast(n);
        };
    }
}

pub fn parseStation(r: []const u8, info: *Wifi.Info) void {
    var mi: MsgIter = .{ .buf = r };
    while (mi.next()) |m| {
        if (m.hdr.type < 16 or m.payload.len < 4) continue;
        var ai: AttrIter = .{ .buf = m.payload[4..] };
        while (ai.next()) |a| if (a.type == NL80211_ATTR_STA_INFO) {
            var si: AttrIter = .{ .buf = a.data };
            var avg: ?i8 = null;
            var sig: ?i8 = null;
            while (si.next()) |s| {
                if (s.data.len < 1) continue;
                if (s.type == NL80211_STA_INFO_SIGNAL) sig = @bitCast(s.data[0]);
                if (s.type == NL80211_STA_INFO_SIGNAL_AVG) avg = @bitCast(s.data[0]);
            }
            if (avg orelse sig) |v| info.signal = v;
        };
    }
}

/// dBm to 0..100, the way Waybar scales it (optimum -45 dBm, floor -90 dBm).
pub fn signalPercent(dbm: i8) u8 {
    const optimum: i32 = -45;
    const min: i32 = -90;
    const d: i32 = dbm;
    const dist: i32 = @intCast(@abs(d - optimum));
    const pct = 100 - @divTrunc(dist * 100, optimum - min);
    return @intCast(std.math.clamp(pct, 0, 100));
}

// ================================================================= tests

fn noWifi(_: []const u8) bool {
    return false;
}
fn yesWifi(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "wl");
}

fn attr(buf: []u8, off: *usize, typ: u16, data: []const u8) void {
    std.mem.writeInt(u16, buf[off.*..][0..2], @intCast(4 + data.len), .little);
    std.mem.writeInt(u16, buf[off.* + 2 ..][0..2], typ, .little);
    @memcpy(buf[off.* + 4 .. off.* + 4 + data.len], data);
    off.* += align4(4 + data.len);
}

fn linkMsg(buf: []u8, index: i32, flags: u32, name: []const u8) []const u8 {
    @memset(buf[0..16], 0);
    std.mem.writeInt(i32, buf[4..8], index, .little);
    std.mem.writeInt(u32, buf[8..12], flags, .little);
    var off: usize = 16;
    var nb: [17]u8 = @splat(0);
    @memcpy(nb[0..name.len], name);
    attr(buf, &off, IFLA_IFNAME, nb[0 .. name.len + 1]);
    return buf[0..off];
}

test "rtnetlink link, address and default route tracking" {
    var st: NetState = .{};
    var b: [128]u8 = undefined;
    st.apply(RTM_NEWLINK, linkMsg(&b, 3, IFF_UP | IFF_LOWER_UP, "wlan0"), yesWifi);
    st.apply(RTM_NEWLINK, linkMsg(&b, 5, IFF_UP | IFF_LOWER_UP, "wg0-mullvad"), yesWifi);
    try std.testing.expectEqual(@as(u8, 2), st.n);
    const wl = st.byName("wlan0").?;
    try std.testing.expect(wl.wireless and wl.up() and !wl.hasAddr());

    // Address 192.168.1.20 (global scope) on wlan0.
    var a: [64]u8 = @splat(0);
    a[0] = linux.AF.INET;
    a[1] = 24;
    a[3] = 0;
    std.mem.writeInt(i32, a[4..8], 3, .little);
    var off: usize = 8;
    attr(&a, &off, IFA_LOCAL, &.{ 192, 168, 1, 20 });
    st.apply(RTM_NEWADDR, a[0..off], yesWifi);
    try std.testing.expect(st.byName("wlan0").?.hasAddr());
    try std.testing.expectEqualStrings("192.168.1.20", st.byName("wlan0").?.ip[0..st.byName("wlan0").?.ip_len]);
    // Link-local scope addresses are ignored.
    a[3] = 253;
    st.apply(RTM_NEWADDR, a[0..off], yesWifi);
    try std.testing.expectEqual(@as(u8, 1), st.byName("wlan0").?.v4);

    // Default route via wlan0 (metric 600) and a VPN default in another table (ignored).
    var r: [64]u8 = @splat(0);
    r[0] = linux.AF.INET;
    r[4] = RT_TABLE_MAIN;
    off = 12;
    var oif: [4]u8 = undefined;
    std.mem.writeInt(i32, &oif, 3, .little);
    attr(&r, &off, RTA_OIF, &oif);
    var met: [4]u8 = undefined;
    std.mem.writeInt(u32, &met, 600, .little);
    attr(&r, &off, RTA_PRIORITY, &met);
    st.apply(RTM_NEWROUTE, r[0..off], yesWifi);
    try std.testing.expectEqualStrings("wlan0", st.defaultIf().?.nameSlice());
    var r2 = r;
    r2[4] = 52; // table 1836018789 is >255: uses RTA_TABLE; here a small non-main table
    std.mem.writeInt(i32, &oif, 5, .little);
    @memcpy(r2[12 + 4 .. 12 + 8], &oif);
    st.apply(RTM_NEWROUTE, r2[0..off], yesWifi);
    try std.testing.expectEqualStrings("wlan0", st.defaultIf().?.nameSlice());

    st.apply(RTM_DELROUTE, r[0..off], yesWifi);
    try std.testing.expect(st.defaultIf() == null);

    // Link down / removed.
    st.apply(RTM_NEWLINK, linkMsg(&b, 5, IFF_UP, "wg0-mullvad"), yesWifi);
    try std.testing.expect(!st.byName("wg0-mullvad").?.up());
    st.apply(RTM_DELLINK, linkMsg(&b, 5, 0, "wg0-mullvad"), yesWifi);
    try std.testing.expect(st.byName("wg0-mullvad") == null);
}

test "message and attribute iteration" {
    var buf: [64]u8 = @splat(0);
    const h: Hdr = .{ .len = 20, .type = NLMSG_DONE, .flags = 0, .seq = 1, .pid = 0 };
    @memcpy(buf[0..16], std.mem.asBytes(&h));
    const h2: Hdr = .{ .len = 16, .type = NLMSG_ERROR, .flags = 0, .seq = 2, .pid = 0 };
    @memcpy(buf[20..36], std.mem.asBytes(&h2));
    var it: MsgIter = .{ .buf = buf[0..36] };
    try std.testing.expectEqual(@as(u16, NLMSG_DONE), it.next().?.hdr.type);
    try std.testing.expectEqual(@as(u16, NLMSG_ERROR), it.next().?.hdr.type);
    try std.testing.expect(it.next() == null);
    // Truncated message is not returned.
    var bad: MsgIter = .{ .buf = buf[0..10] };
    try std.testing.expect(bad.next() == null);
}

test "uevent parsing" {
    const msg = "change@/devices/LNXSYSTM:00/PNP0C0A:00/power_supply/BAT0\x00ACTION=change\x00DEVPATH=/devices/x/power_supply/BAT0\x00SUBSYSTEM=power_supply\x00POWER_SUPPLY_NAME=BAT0\x00POWER_SUPPLY_STATUS=Discharging\x00POWER_SUPPLY_CAPACITY=19\x00";
    const u = parseUevent(msg).?;
    try std.testing.expectEqualStrings("power_supply", u.subsystem);
    try std.testing.expectEqualStrings("BAT0", u.ps_name);
    try std.testing.expectEqualStrings("Discharging", u.ps_status);
    try std.testing.expectEqual(@as(?u8, 19), u.ps_capacity);
    const ac = parseUevent("change@/x/AC\x00SUBSYSTEM=power_supply\x00POWER_SUPPLY_NAME=AC\x00POWER_SUPPLY_ONLINE=0\x00").?;
    try std.testing.expectEqual(@as(?bool, false), ac.ps_online);
    try std.testing.expect(parseUevent("libudev\x00\xfe\xed") == null);
    const bl = parseUevent("change@/devices/pci/drm/card1/card1-eDP-1/intel_backlight\x00ACTION=change\x00SUBSYSTEM=backlight\x00").?;
    try std.testing.expectEqualStrings("backlight", bl.subsystem);
}

test "nl80211 station and interface parsing" {
    var buf: [128]u8 = @splat(0);
    // GET_INTERFACE reply: genl header + SSID attr.
    var off: usize = 16 + 4;
    attr(&buf, &off, NL80211_ATTR_SSID, "Jamie Reimer-5G");
    const h: Hdr = .{ .len = @intCast(off), .type = 30, .flags = 0, .seq = 1, .pid = 0 };
    @memcpy(buf[0..16], std.mem.asBytes(&h));
    var info: Wifi.Info = .{};
    parseInterface(buf[0..off], &info);
    try std.testing.expectEqualStrings("Jamie Reimer-5G", info.ssid[0..info.ssid_len]);

    var sb: [128]u8 = @splat(0);
    var nested: [32]u8 = @splat(0);
    var noff: usize = 0;
    attr(&nested, &noff, NL80211_STA_INFO_SIGNAL, &.{@bitCast(@as(i8, -52))});
    off = 16 + 4;
    attr(&sb, &off, NL80211_ATTR_STA_INFO, nested[0..noff]);
    const h2: Hdr = .{ .len = @intCast(off), .type = 30, .flags = 2, .seq = 2, .pid = 0 };
    @memcpy(sb[0..16], std.mem.asBytes(&h2));
    parseStation(sb[0..off], &info);
    try std.testing.expectEqual(@as(?i8, -52), info.signal);
}

test "signal percent" {
    try std.testing.expectEqual(@as(u8, 100), signalPercent(-45));
    try std.testing.expectEqual(@as(u8, 0), signalPercent(-90));
    try std.testing.expectEqual(@as(u8, 0), signalPercent(-100));
    try std.testing.expectEqual(@as(u8, 85), signalPercent(-52));
    try std.testing.expectEqual(@as(u8, 78), signalPercent(-35)); // too strong is punished
}

//! System D-Bus via sd-bus, driven from bar's epoll loop (async calls only):
//!   - power profiles: ActiveProfile + PropertiesChanged (org.freedesktop.UPower.PowerProfiles,
//!     falling back to net.hadess.PowerProfiles), Set to cycle
//!   - logind Session.SetBrightness for the backlight (no brightnessctl, no helper)
const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");

pub const Profile = enum { performance, balanced, power_saver, unknown };

pub fn parseProfile(s: []const u8) Profile {
    if (std.mem.eql(u8, s, "performance")) return .performance;
    if (std.mem.eql(u8, s, "balanced")) return .balanced;
    if (std.mem.eql(u8, s, "power-saver")) return .power_saver;
    return .unknown;
}

pub fn profileName(p: Profile) [*:0]const u8 {
    return switch (p) {
        .performance => "performance",
        .balanced => "balanced",
        .power_saver, .unknown => "power-saver",
    };
}

/// Click order: power-saver -> balanced -> performance -> power-saver (skipping missing).
pub fn nextProfile(cur: Profile, have_perf: bool) Profile {
    return switch (cur) {
        .power_saver => .balanced,
        .balanced => if (have_perf) .performance else .power_saver,
        .performance, .unknown => .power_saver,
    };
}

const Service = struct { name: [*:0]const u8, path: [*:0]const u8, iface: [*:0]const u8 };
const services = [_]Service{
    .{ .name = "org.freedesktop.UPower.PowerProfiles", .path = "/org/freedesktop/UPower/PowerProfiles", .iface = "org.freedesktop.UPower.PowerProfiles" },
    .{ .name = "net.hadess.PowerProfiles", .path = "/net/hadess/PowerProfiles", .iface = "net.hadess.PowerProfiles" },
};

pub const Bus = struct {
    bus: ?*c.sd_bus = null,
    svc: usize = 0,
    profile: Profile = .unknown,
    have_perf: bool = true,
    profile_ok: bool = false,
    match_slot: ?*c.sd_bus_slot = null,
    session_path: [128]u8 = undefined,
    /// Called when the active profile changes.
    on_profile: ?*const fn (ctx: ?*anyopaque, p: ?Profile) void = null,
    ctx: ?*anyopaque = null,

    pub fn init(self: *Bus) !void {
        var b: ?*c.sd_bus = null;
        if (c.sd_bus_open_system(&b) < 0) return error.NoBus;
        self.bus = b;
        // logind session object: "auto" resolves the caller's session.
        const sid = sys.env("XDG_SESSION_ID");
        _ = std.fmt.bufPrintSentinel(&self.session_path, "/org/freedesktop/login1/session/auto", .{}, 0) catch {};
        if (sid) |id| {
            var enc: [*c]u8 = null;
            var idz: [32]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&idz, "{s}", .{id}, 0) catch "";
            if (c.sd_bus_path_encode("/org/freedesktop/login1/session", z.ptr, &enc) >= 0) {
                _ = std.fmt.bufPrintSentinel(&self.session_path, "{s}", .{std.mem.span(enc)}, 0) catch {};
                std.c.free(enc);
            }
        }
    }

    pub fn deinit(self: *Bus) void {
        if (self.match_slot) |s| _ = c.sd_bus_slot_unref(s);
        if (self.bus) |b| _ = c.sd_bus_flush_close_unref(b);
        self.* = .{};
    }

    pub fn fd(self: *const Bus) sys.fd_t {
        return c.sd_bus_get_fd(self.bus);
    }

    pub fn events(self: *const Bus) u32 {
        const e = c.sd_bus_get_events(self.bus);
        return if (e < 0) 1 else @intCast(e);
    }

    /// Absolute CLOCK_MONOTONIC deadline in ms of the next bus timeout, if any.
    pub fn timeoutMs(self: *const Bus) ?u64 {
        var usec: u64 = 0;
        if (c.sd_bus_get_timeout(self.bus, &usec) < 0 or usec == std.math.maxInt(u64)) return null;
        return usec / 1000;
    }

    pub fn process(self: *Bus) void {
        while (c.sd_bus_process(self.bus, null) > 0) {}
    }

    // ------------------------------------------------------------ power profiles

    pub fn watchProfiles(self: *Bus) void {
        const s = services[self.svc];
        _ = c.sd_bus_call_method_async(self.bus, null, s.name, s.path, "org.freedesktop.DBus.Properties", "Get", onGetProfile, self, "ss", s.iface, @as([*:0]const u8, "ActiveProfile"));
        _ = c.sd_bus_call_method_async(self.bus, null, s.name, s.path, "org.freedesktop.DBus.Properties", "Get", onGetProfiles, self, "ss", s.iface, @as([*:0]const u8, "Profiles"));
        if (self.match_slot) |sl| _ = c.sd_bus_slot_unref(sl);
        self.match_slot = null;
        _ = c.sd_bus_match_signal_async(self.bus, &self.match_slot, s.name, s.path, "org.freedesktop.DBus.Properties", "PropertiesChanged", onChanged, null, self);
    }

    fn report(self: *Bus) void {
        if (self.on_profile) |f| f(self.ctx, if (self.profile_ok) self.profile else null);
    }

    fn onGetProfile(m: ?*c.sd_bus_message, ud: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
        const self: *Bus = @ptrCast(@alignCast(ud));
        if (c.sd_bus_message_is_method_error(m, null) != 0) {
            if (self.svc + 1 < services.len) {
                self.svc += 1;
                self.watchProfiles();
            } else {
                self.profile_ok = false;
                self.report();
            }
            return 0;
        }
        var s: [*c]const u8 = null;
        if (c.sd_bus_message_read(m, "v", "s", &s) < 0) return 0;
        self.profile = parseProfile(std.mem.span(s));
        self.profile_ok = true;
        self.report();
        return 0;
    }

    fn onGetProfiles(m: ?*c.sd_bus_message, ud: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
        const self: *Bus = @ptrCast(@alignCast(ud));
        if (c.sd_bus_message_is_method_error(m, null) != 0) return 0;
        // v -> aa{sv}: look for Profile == "performance".
        if (c.sd_bus_message_enter_container(m, 'v', "aa{sv}") < 0) return 0;
        if (c.sd_bus_message_enter_container(m, 'a', "a{sv}") < 0) return 0;
        var perf = false;
        while (c.sd_bus_message_enter_container(m, 'a', "{sv}") > 0) {
            while (c.sd_bus_message_enter_container(m, 'e', "sv") > 0) {
                var key: [*c]const u8 = null;
                _ = c.sd_bus_message_read(m, "s", &key);
                if (key != null and std.mem.eql(u8, std.mem.span(key), "Profile")) {
                    var v: [*c]const u8 = null;
                    if (c.sd_bus_message_read(m, "v", "s", &v) >= 0 and v != null and std.mem.eql(u8, std.mem.span(v), "performance")) perf = true;
                } else _ = c.sd_bus_message_skip(m, "v");
                _ = c.sd_bus_message_exit_container(m);
            }
            _ = c.sd_bus_message_exit_container(m);
        }
        self.have_perf = perf;
        return 0;
    }

    fn onChanged(m: ?*c.sd_bus_message, ud: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
        const self: *Bus = @ptrCast(@alignCast(ud));
        var iface: [*c]const u8 = null;
        if (c.sd_bus_message_read(m, "s", &iface) < 0) return 0;
        if (c.sd_bus_message_enter_container(m, 'a', "{sv}") < 0) return 0;
        while (c.sd_bus_message_enter_container(m, 'e', "sv") > 0) {
            var key: [*c]const u8 = null;
            _ = c.sd_bus_message_read(m, "s", &key);
            if (key != null and std.mem.eql(u8, std.mem.span(key), "ActiveProfile")) {
                var v: [*c]const u8 = null;
                if (c.sd_bus_message_read(m, "v", "s", &v) >= 0 and v != null) {
                    self.profile = parseProfile(std.mem.span(v));
                    self.profile_ok = true;
                    self.report();
                }
            } else _ = c.sd_bus_message_skip(m, "v");
            _ = c.sd_bus_message_exit_container(m);
        }
        return 0;
    }

    pub fn setProfile(self: *Bus, p: Profile) void {
        const s = services[self.svc];
        _ = c.sd_bus_call_method_async(self.bus, null, s.name, s.path, "org.freedesktop.DBus.Properties", "Set", onReply, null, "ssv", s.iface, @as([*:0]const u8, "ActiveProfile"), @as([*:0]const u8, "s"), profileName(p));
    }

    // ------------------------------------------------------------ logind brightness

    pub fn setBrightness(self: *Bus, device: [*:0]const u8, value: u32) void {
        const rc = c.sd_bus_call_method_async(self.bus, null, "org.freedesktop.login1", @ptrCast(&self.session_path), "org.freedesktop.login1.Session", "SetBrightness", onReply, null, "ssu", @as([*:0]const u8, "backlight"), device, value);
        if (rc < 0) sys.warn("SetBrightness: sd-bus error {d} (path {s})", .{ rc, std.mem.sliceTo(&self.session_path, 0) });
    }

    fn onReply(m: ?*c.sd_bus_message, _: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
        if (c.sd_bus_message_is_method_error(m, null) != 0) {
            const e = c.sd_bus_message_get_error(m);
            if (e != null and e.*.message != null) sys.warn("D-Bus: {s}", .{std.mem.span(e.*.message)});
        }
        return 0;
    }
};

test "profile cycling" {
    try std.testing.expectEqual(Profile.balanced, nextProfile(.power_saver, true));
    try std.testing.expectEqual(Profile.performance, nextProfile(.balanced, true));
    try std.testing.expectEqual(Profile.power_saver, nextProfile(.balanced, false));
    try std.testing.expectEqual(Profile.power_saver, nextProfile(.performance, true));
    try std.testing.expectEqual(Profile.power_saver, parseProfile("power-saver"));
}

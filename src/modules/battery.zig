//! Battery. Readings come from power_supply uevents (the kernel already read the
//! battery, so they are free) plus one read of /sys/class/power_supply/<bat>/uevent
//! every `interval` seconds (default 60): each uncached read makes ACPI query the
//! firmware (~10 ms CPU, ~250 ms wait). The flash timer never reads the battery.
const std = @import("std");
const anim = @import("../anim.zig");
const format = @import("../format.zig");
const sys = @import("../sys.zig");
const netlink = @import("../netlink.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const Status = enum { unknown, charging, discharging, full, not_charging };

pub const State = struct {
    capacity: u8 = 0,
    status: Status = .unknown,
    ac_online: ?bool = null,
    have: bool = false,
    flash: anim.Flash = .{},
    /// Test override (BAR_TEST_BATTERY="18,Discharging"): no sysfs reads at all.
    fake: bool = false,
    reads: u32 = 0,
};

pub fn parseStatus(s: []const u8) Status {
    const eq = std.mem.eql;
    if (eq(u8, s, "Charging")) return .charging;
    if (eq(u8, s, "Discharging")) return .discharging;
    if (eq(u8, s, "Full")) return .full;
    if (eq(u8, s, "Not charging")) return .not_charging;
    return .unknown;
}

pub const Reading = struct { capacity: ?u8 = null, status: ?Status = null };

/// Parse the sysfs uevent file ("KEY=VALUE" lines).
pub fn parseFile(buf: []const u8) Reading {
    var r: Reading = .{};
    var it = std.mem.splitScalar(u8, buf, '\n');
    while (it.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = line[0..eq];
        const v = line[eq + 1 ..];
        if (std.mem.eql(u8, k, "POWER_SUPPLY_CAPACITY")) r.capacity = std.fmt.parseInt(u8, v, 10) catch null;
        if (std.mem.eql(u8, k, "POWER_SUPPLY_STATUS")) r.status = parseStatus(v);
    }
    return r;
}

/// discharging=0, charging=1, plugged=2, full=3. A battery still reporting
/// "Discharging" while the adapter is online (the status lags the AC uevent) counts as plugged.
pub fn formatIndex(status: Status, ac_online: ?bool) usize {
    return switch (status) {
        .discharging => if (ac_online == true) 2 else 0,
        .charging => 1,
        .not_charging, .unknown => 2,
        .full => 3,
    };
}

/// Flash while discharging, unless ignore_charging (then any status but full).
/// Discharging with the adapter online flashes only if discharging_on_ac.
pub fn flashEligible(status: Status, ac_online: ?bool, ignore_charging: bool, discharging_on_ac: bool) bool {
    if (status == .full) return false;
    if (ignore_charging) return true;
    if (status != .discharging) return false;
    return ac_online != true or discharging_on_ac;
}

pub fn start(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.battery;
    if (sys.env("BAR_TEST_BATTERY")) |fake| {
        var it = std.mem.splitScalar(u8, fake, ',');
        s.capacity = std.fmt.parseInt(u8, it.next() orelse "50", 10) catch 50;
        s.status = parseStatus(it.next() orelse "Discharging");
        s.fake = true;
        s.have = true;
        _ = apply(m, ctx);
        return;
    }
    if (!read(m)) return m.setAvailable(ctx, false);
    _ = apply(m, ctx);
}

/// One sysfs read (the expensive one). Returns false if the battery is missing.
pub fn read(m: *M.Module) bool {
    const s = &m.st.battery;
    if (s.fake) return true;
    var pbuf: [128]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pbuf, "/sys/class/power_supply/{s}/uevent", .{m.spec.spec.battery.bat}, 0) catch return false;
    var buf: [1024]u8 = undefined;
    const data = sys.readFile(path, &buf) catch return false;
    const r = parseFile(data);
    s.reads += 1;
    if (r.capacity) |c| s.capacity = c;
    if (r.status) |st| s.status = st;
    s.have = r.capacity != null;
    return s.have;
}

pub const UeventResult = enum { none, changed, changed_reread_soon };

pub fn onUevent(m: *M.Module, u: *const netlink.Uevent) UeventResult {
    const s = &m.st.battery;
    const sp = m.spec.spec.battery;
    if (s.fake) return .none;
    if (std.mem.eql(u8, u.ps_name, sp.bat)) {
        var changed = false;
        if (u.ps_capacity) |c| {
            changed = changed or c != s.capacity;
            s.capacity = c;
            s.have = true;
        }
        if (u.ps_status.len > 0) {
            const st = parseStatus(u.ps_status);
            changed = changed or st != s.status;
            s.status = st;
        }
        return if (changed) .changed else .none;
    }
    if (std.mem.eql(u8, u.ps_name, sp.adapter)) {
        s.ac_online = u.ps_online;
        // Apply now (the icon switches to plugged at once); the battery's status
        // follows a moment later, so read it once then.
        return .changed_reread_soon;
    }
    return .none;
}

const Fill = struct {
    icon: u21,
    cap: u32,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        if (id == 0) out.putColored(self.icon, col) else out.putInt(self.cap, col);
    }
};

/// Rebuild text and flash state. Returns what the flash timer must do.
pub fn apply(m: *M.Module, ctx: *const M.Ctx) anim.Flash.Change {
    const s = &m.st.battery;
    const sp = m.spec.spec.battery;
    if (!s.have) return .none;

    const tier: ?usize = if (sp.flash_enabled and flashEligible(s.status, s.ac_online, sp.ignore_charging, sp.discharging_on_ac)) anim.flashTier(sp.tiers, s.capacity) else null;
    const change = s.flash.update(tier);

    const fi = formatIndex(s.status, s.ac_online);
    var icon: u21 = switch (fi) {
        1 => sp.icon_charging,
        2 => sp.icon_plugged,
        3 => sp.icon_full,
        else => sp.icons[stat.iconIndex(s.capacity, sp.icons.len)],
    };
    if (tier) |t| if (sp.tiers[t].icon != 0) {
        icon = sp.tiers[t].icon;
    };
    // While flashing the bold font is used, so switch weight before measuring text.
    m.setBold(ctx, tier != null or m.spec.style.bold);
    m.mono_text = tier != null;
    var t: format.Text = .{};
    format.expand(sp.formats[fi], &t, Fill{ .icon = icon, .cap = s.capacity });
    m.setText(ctx, &t);

    switch (change) {
        .started, .retimed => flashVisuals(m, ctx),
        .stopped => {
            const tr = fadeTr(m, ctx, 3000);
            m.setRestBg(ctx, m.style().bg, tr);
            m.setFg(ctx, m.style().fg, tr);
            m.pulse_cycle = 0;
        },
        .none => {},
    }
    return change;
}

fn fadeTr(m: *const M.Module, ctx: *const M.Ctx, cycle_ms: u32) anim.Transition {
    const sp = m.spec.spec.battery;
    const ms = anim.flashFadeMs(cycle_ms, sp.fade_permille, sp.fade_max_ms);
    return ctx.tr(.{ .ms = @intCast(@min(ms, 65535)), .easing = ctx.anim.flash_edge.easing });
}

pub fn cycleMs(m: *const M.Module) ?u32 {
    const s = &m.st.battery;
    const t = s.flash.tier orelse return null;
    return m.spec.spec.battery.tiers[t].cycle_ms;
}

/// Apply the on/off colors of the current phase with a short fade.
fn flashVisuals(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.battery;
    const sp = m.spec.spec.battery;
    const t = s.flash.tier orelse return;
    const tone = sp.tiers[t].tone;
    if (sys.env("BAR_TEST_PULSE") != null) {
        // Test-only: continuous sine-like pulse (frames every vsync, capped by fps).
        m.pulse_cycle = sp.tiers[t].cycle_ms;
        m.pulse_bg = .{ m.style().bg, tone };
        m.pulse_fg = .{ tone, sp.ink };
        m.content_dirty = true;
        return;
    }
    const tr = fadeTr(m, ctx, sp.tiers[t].cycle_ms);
    if (s.flash.on) {
        m.setRestBg(ctx, tone, tr);
        m.setFg(ctx, sp.ink, tr);
    } else {
        m.setRestBg(ctx, m.style().bg, tr);
        m.setFg(ctx, tone, tr);
    }
}

/// Flash timer expired: flip and fade. No battery read here.
pub fn flip(m: *M.Module, ctx: *const M.Ctx) void {
    m.st.battery.flash.flip();
    if (m.pulse_cycle == 0) flashVisuals(m, ctx);
}

test "battery parsing and states" {
    const r = parseFile("POWER_SUPPLY_NAME=BAT0\nPOWER_SUPPLY_STATUS=Discharging\nPOWER_SUPPLY_CAPACITY=19\n");
    try std.testing.expectEqual(@as(?u8, 19), r.capacity);
    try std.testing.expectEqual(@as(?Status, .discharging), r.status);
    try std.testing.expectEqual(@as(usize, 0), formatIndex(.discharging, null));
    try std.testing.expectEqual(@as(usize, 0), formatIndex(.discharging, false));
    try std.testing.expectEqual(@as(usize, 2), formatIndex(.discharging, true));
    try std.testing.expectEqual(@as(usize, 1), formatIndex(.charging, true));
    try std.testing.expectEqual(@as(usize, 2), formatIndex(.not_charging, true));
    try std.testing.expectEqual(@as(usize, 3), formatIndex(.full, true));
    try std.testing.expect(flashEligible(.discharging, null, false, true));
    try std.testing.expect(flashEligible(.discharging, false, false, false));
    try std.testing.expect(flashEligible(.discharging, true, false, true)); // plugged, still discharging
    try std.testing.expect(!flashEligible(.discharging, true, false, false)); // ...unless disabled
    try std.testing.expect(!flashEligible(.charging, true, false, true));
    try std.testing.expect(!flashEligible(.not_charging, true, false, true));
    try std.testing.expect(flashEligible(.charging, true, true, false));
    try std.testing.expect(!flashEligible(.full, true, true, true));
}

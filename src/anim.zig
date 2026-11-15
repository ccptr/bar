//! Animation math: easing lookup tables, interruptible tweens, frame pacing and the
//! low-battery flash phase machine. Pure logic; no I/O, no allocation.
const std = @import("std");
const color = @import("color.zig");

pub const Easing = enum { linear, ease_out, ease_in_out };

const lut_bits = 8;
const lut_len = (1 << lut_bits) + 1;

/// Easing tables, 257 entries of 0..65535, computed at compile time (zero runtime cost).
const luts = blk: {
    @setEvalBranchQuota(100000);
    var tables: [3][lut_len]u16 = undefined;
    for (0..lut_len) |i| {
        const t: f64 = @as(f64, @floatFromInt(i)) / @as(f64, lut_len - 1);
        const lin = t;
        const u = 1.0 - t;
        const out = 1.0 - u * u * u;
        const w = -2.0 * t + 2.0;
        const inout = if (t < 0.5) 4.0 * t * t * t else 1.0 - w * w * w / 2.0;
        for (.{ lin, out, inout }, 0..) |v, k| {
            tables[k][i] = @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 65535.0));
        }
    }
    break :blk tables;
};

/// Map linear progress p (0..65535) through an easing curve, interpolating the LUT.
pub fn ease(e: Easing, p: u16) u16 {
    if (p == 0xffff) return 0xffff;
    const tab = &luts[@intFromEnum(e)];
    const idx: u32 = p >> (16 - lut_bits);
    const frac: u32 = p & ((1 << (16 - lut_bits)) - 1);
    const a: u32 = tab[idx];
    const b: u32 = tab[@min(idx + 1, lut_len - 1)];
    return @intCast((a * ((1 << (16 - lut_bits)) - frac) + b * frac) >> (16 - lut_bits));
}

/// Linear progress for elapsed/dur as 0..65535.
pub fn progress(elapsed: u32, dur: u32) u16 {
    if (dur == 0 or elapsed >= dur) return 0xffff;
    return @intCast((@as(u64, elapsed) * 0xffff) / dur);
}

pub const Transition = struct {
    ms: u16,
    easing: Easing,
};

/// An interruptible tween over a color (premultiplied ARGB) or an integer.
/// Times are u32 milliseconds with wrapping arithmetic (wl_callback timestamps).
pub fn Tween(comptime T: type) type {
    return struct {
        const Self = @This();
        from: T,
        to: T,
        start: u32 = 0,
        dur: u16 = 0,
        easing: Easing = .linear,
        active: bool = false,

        pub fn init(v: T) Self {
            return .{ .from = v, .to = v };
        }

        /// Current (interpolated) value at `now`.
        pub fn value(self: *const Self, now: u32) T {
            if (!self.active) return self.to;
            const p = ease(self.easing, progress(now -% self.start, self.dur));
            return interp(self.from, self.to, p);
        }

        /// Retarget. Starts from the current interpolated value (interruptible).
        /// Returns true if anything changed. dur == 0 snaps.
        pub fn set(self: *Self, target: T, now: u32, tr: Transition) bool {
            if (self.to == target) return false;
            const cur = self.value(now);
            self.from = cur;
            self.to = target;
            self.start = now;
            self.dur = tr.ms;
            self.easing = tr.easing;
            self.active = tr.ms > 0 and cur != target;
            return true;
        }

        pub fn snap(self: *Self, target: T) void {
            self.from = target;
            self.to = target;
            self.active = false;
        }

        /// Advance: returns true while still running after `now`.
        pub fn step(self: *Self, now: u32) bool {
            if (!self.active) return false;
            if (now -% self.start >= self.dur) {
                self.active = false;
                self.from = self.to;
                return false;
            }
            return true;
        }
    };
}

fn interp(a: anytype, b: @TypeOf(a), p: u16) @TypeOf(a) {
    const T = @TypeOf(a);
    if (T == color.Argb) return color.lerp(a, b, p);
    // Signed integer lerp, rounded.
    const da: i64 = a;
    const db: i64 = b;
    return @intCast(da + @divFloor((db - da) * p + 0x7fff, 0xffff));
}

pub const ColorTween = Tween(color.Argb);
pub const IntTween = Tween(i32);

/// Frame-rate cap. A callback earlier than 1/fps after the last rendered frame is skipped
/// (the caller re-requests a callback without rendering). fps = 0 means no cap, and so
/// does any fps above the display's refresh rate (every callback renders).
pub const Pacer = struct {
    interval_ms: u32,
    last: u32 = 0,
    has_last: bool = false,

    pub fn init(fps: u32) Pacer {
        return .{ .interval_ms = if (fps == 0) 0 else 1000 / fps };
    }

    /// Slack absorbs ms rounding/jitter of 60 Hz callbacks (16/17 ms apart).
    const slack_ms = 4;

    pub fn shouldRender(self: *Pacer, now: u32) bool {
        if (!self.has_last or now -% self.last + slack_ms >= self.interval_ms) {
            self.last = now;
            self.has_last = true;
            return true;
        }
        return false;
    }

    /// Called when animations stop, so the next one renders its first frame immediately.
    pub fn reset(self: *Pacer) void {
        self.has_last = false;
    }
};

// ------------------------------------------------------------- low-battery flash

pub const FlashTier = struct {
    below: u8,
    cycle_ms: u32,
    tone: color.Argb,
    /// Icon override (codepoint), 0 = use the level icon.
    icon: u21 = 0,
};

/// Pick the tightest tier for a capacity: the tier with the smallest `below` that is >=
/// capacity. Returns null when no tier applies.
pub fn flashTier(tiers: []const FlashTier, capacity: u8) ?usize {
    var best: ?usize = null;
    for (tiers, 0..) |t, i| {
        if (capacity <= t.below) {
            if (best == null or t.below < tiers[best.?].below) best = i;
        }
    }
    return best;
}

/// Fade length at each flip: fraction of half a cycle, capped.
pub fn flashFadeMs(cycle_ms: u32, fraction_permille: u32, max_ms: u32) u32 {
    const half = cycle_ms / 2;
    return @min(half * fraction_permille / 1000, max_ms);
}

/// The flash phase machine: `on` alternates every half cycle (driven by a timerfd).
pub const Flash = struct {
    tier: ?usize = null,
    on: bool = false,

    pub const Change = enum { none, started, stopped, retimed };

    /// Update the tier from a new reading. Returns what the caller must do with the timer.
    pub fn update(self: *Flash, new_tier: ?usize) Change {
        if (new_tier == self.tier) return .none;
        const old = self.tier;
        self.tier = new_tier;
        if (new_tier == null) {
            self.on = false;
            return .stopped;
        }
        if (old == null) {
            self.on = true; // first flip shows the "on" state right away
            return .started;
        }
        return .retimed;
    }

    pub fn flip(self: *Flash) void {
        if (self.tier != null) self.on = !self.on;
    }
};

// ------------------------------------------------------------------------ tests

test "easing endpoints and monotonic" {
    for ([_]Easing{ .linear, .ease_out, .ease_in_out }) |e| {
        try std.testing.expectEqual(@as(u16, 0), ease(e, 0));
        try std.testing.expectEqual(@as(u16, 65535), ease(e, 65535));
        var prev: u16 = 0;
        var p: u32 = 0;
        while (p <= 65535) : (p += 257) {
            const v = ease(e, @intCast(p));
            try std.testing.expect(v >= prev);
            prev = v;
        }
    }
    // ease_out is ahead of linear at the midpoint; ease_in_out is ~0.5.
    try std.testing.expect(ease(.ease_out, 32768) > 50000);
    const m = ease(.ease_in_out, 32768);
    try std.testing.expect(m > 32000 and m < 33600);
}

test "tween interpolation and interruption" {
    var t = IntTween.init(0);
    try std.testing.expect(t.set(100, 1000, .{ .ms = 100, .easing = .linear }));
    try std.testing.expectEqual(@as(i32, 0), t.value(1000));
    try std.testing.expectEqual(@as(i32, 50), t.value(1050));
    try std.testing.expect(t.step(1050));
    // Interrupt at 50%: new tween starts from 50, not from 0 or 100.
    try std.testing.expect(t.set(0, 1050, .{ .ms = 100, .easing = .linear }));
    try std.testing.expectEqual(@as(i32, 50), t.value(1050));
    try std.testing.expectEqual(@as(i32, 25), t.value(1100));
    try std.testing.expect(!t.step(1150));
    try std.testing.expectEqual(@as(i32, 0), t.value(1150));
    // Same target: no-op.
    try std.testing.expect(!t.set(0, 1200, .{ .ms = 100, .easing = .linear }));
    // Zero duration snaps and is never active.
    try std.testing.expect(t.set(7, 1200, .{ .ms = 0, .easing = .linear }));
    try std.testing.expect(!t.active);
    try std.testing.expectEqual(@as(i32, 7), t.value(1200));
}

test "tween wraps around u32 time" {
    var t = IntTween.init(0);
    const start: u32 = 0xffff_fff0;
    _ = t.set(160, start, .{ .ms = 160, .easing = .linear });
    try std.testing.expectEqual(@as(i32, 80), t.value(start +% 80));
}

test "color tween" {
    var t = ColorTween.init(0xff1d1d27);
    _ = t.set(0xff282836, 0, .{ .ms = 100, .easing = .ease_out });
    const mid = t.value(50);
    try std.testing.expect(mid != 0xff1d1d27 and mid != 0xff282836);
    try std.testing.expectEqual(@as(u32, 0xff282836), t.value(100));
}

test "pacer caps frame rate" {
    var p = Pacer.init(30);
    var rendered: u32 = 0;
    var now: u32 = 0;
    // 60 callbacks at ~60 Hz (alternating 16/17 ms) over one second.
    for (0..60) |i| {
        if (p.shouldRender(now)) rendered += 1;
        now += if (i % 3 == 0) 16 else 17;
    }
    try std.testing.expect(rendered >= 29 and rendered <= 31);
    var p60 = Pacer.init(60);
    rendered = 0;
    now = 0;
    for (0..60) |i| {
        if (p60.shouldRender(now)) rendered += 1;
        now += if (i % 3 == 0) 16 else 17;
    }
    try std.testing.expectEqual(@as(u32, 60), rendered);
    // 0 and absurdly high caps never skip a callback.
    for ([_]u32{ 0, 1000, 4_000_000_000 }) |fps| {
        var pu = Pacer.init(fps);
        rendered = 0;
        now = 0;
        for (0..60) |i| {
            if (pu.shouldRender(now)) rendered += 1;
            now += if (i % 3 == 0) 16 else 17;
        }
        try std.testing.expectEqual(@as(u32, 60), rendered);
    }
}

test "flash tiers" {
    const tiers = [_]FlashTier{
        .{ .below = 25, .cycle_ms = 3000, .tone = 1 },
        .{ .below = 20, .cycle_ms = 2000, .tone = 1 },
        .{ .below = 15, .cycle_ms = 1200, .tone = 2 },
        .{ .below = 10, .cycle_ms = 700, .tone = 2, .icon = 0xf0083 },
        .{ .below = 5, .cycle_ms = 400, .tone = 2, .icon = 0xf0083 },
    };
    try std.testing.expectEqual(@as(?usize, null), flashTier(&tiers, 26));
    try std.testing.expectEqual(@as(?usize, 0), flashTier(&tiers, 25));
    try std.testing.expectEqual(@as(?usize, 1), flashTier(&tiers, 19));
    try std.testing.expectEqual(@as(?usize, 2), flashTier(&tiers, 15));
    try std.testing.expectEqual(@as(?usize, 3), flashTier(&tiers, 6));
    try std.testing.expectEqual(@as(?usize, 4), flashTier(&tiers, 0));
    // Fade = 25% of half-cycle, capped at 180 ms.
    try std.testing.expectEqual(@as(u32, 180), flashFadeMs(3000, 250, 180));
    try std.testing.expectEqual(@as(u32, 150), flashFadeMs(1200, 250, 180));
    try std.testing.expectEqual(@as(u32, 87), flashFadeMs(700, 250, 180));
    try std.testing.expectEqual(@as(u32, 50), flashFadeMs(400, 250, 180));
}

test "flash phase machine" {
    var f: Flash = .{};
    try std.testing.expectEqual(Flash.Change.none, f.update(null));
    try std.testing.expectEqual(Flash.Change.started, f.update(1));
    try std.testing.expect(f.on);
    f.flip();
    try std.testing.expect(!f.on);
    try std.testing.expectEqual(Flash.Change.retimed, f.update(2));
    try std.testing.expectEqual(Flash.Change.none, f.update(2));
    try std.testing.expectEqual(Flash.Change.stopped, f.update(null));
    try std.testing.expect(!f.on);
    f.flip(); // no-op while stopped
    try std.testing.expect(!f.on);
}

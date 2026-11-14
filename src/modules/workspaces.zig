//! Workspaces: dots in one pill. Workspaces 1..persistent are always shown, more appear
//! when they exist. State comes only from socket2 events (+ a j/workspaces query when
//! structure changes). The active highlight (an ember dot) slides between positions;
//! dot state colors fade.
const std = @import("std");
const anim = @import("../anim.zig");
const color = @import("../color.zig");
const render = @import("../render.zig");
const hypr = @import("../hypr.zig");
const M = @import("../module.zig");

pub const max_slots = 20;

pub const Slot = struct {
    id: i32,
    windows: u16 = 0,
    urgent: bool = false,
    color: anim.ColorTween,
};

pub const State = struct {
    slots: [max_slots]Slot = undefined,
    n: u8 = 0,
    active: i32 = 1,
    hover: ?u8 = null,
    /// Highlight x (relative to the first dot), animated.
    slide: anim.IntTween = .init(0),
    has_active: bool = false,
    /// Slot width (dot + padding) and resolved glyphs, set at load.
    dot_w: i32 = 0,
    glyphs: [4]?*const render.Glyph = .{ null, null, null, null },
    pending_urgent: [32]u8 = undefined,
};

fn st(m: *M.Module) *State {
    return &m.st.workspaces;
}
fn stc(m: *const M.Module) *const State {
    return &m.st.workspaces;
}

const Idx = enum(u2) { active, occupied, empty, urgent };

fn slotColor(m: *const M.Module, s: *const Slot, hovered: bool) color.Argb {
    const sp = m.spec.spec.workspaces;
    if (hovered) return sp.color_hover;
    if (s.urgent) return sp.colors[@intFromEnum(Idx.urgent)];
    if (s.windows > 0 or s.id == stc(m).active) return sp.colors[@intFromEnum(Idx.occupied)];
    return sp.colors[@intFromEnum(Idx.empty)];
}

fn slotIcon(s: *const Slot, active: i32) Idx {
    if (s.urgent) return .urgent;
    if (s.windows > 0 or s.id == active) return .occupied;
    return .empty;
}

/// Build the displayed list from a j/workspaces reply.
pub fn setWorkspaces(m: *M.Module, ctx: *const M.Ctx, infos: []const hypr.WsInfo) void {
    const s = st(m);
    const sp = m.spec.spec.workspaces;
    var ids: [max_slots]i32 = undefined;
    var n: usize = 0;
    var k: i32 = 1;
    while (k <= sp.persistent and n < max_slots) : (k += 1) {
        ids[n] = k;
        n += 1;
    }
    for (infos) |w| {
        if (w.id < 0 and !sp.show_special) continue;
        if (w.id >= 1 and w.id <= sp.persistent) continue;
        if (n == max_slots) break;
        ids[n] = w.id;
        n += 1;
    }
    std.mem.sort(i32, ids[0..n], {}, std.sort.asc(i32));

    var next: [max_slots]Slot = undefined;
    for (ids[0..n], 0..) |id, i| {
        var windows: u16 = 0;
        for (infos) |w| if (w.id == id) {
            windows = w.windows;
        };
        // Keep the color tween and urgency of a workspace that already had a slot.
        var prev: ?Slot = null;
        for (s.slots[0..s.n]) |old| if (old.id == id) {
            prev = old;
        };
        next[i] = if (prev) |p| p else .{ .id = id, .color = undefined };
        next[i].windows = windows;
        if (prev == null) next[i].color = .init(slotColor(m, &next[i], false));
    }
    const width_changed = n != s.n;
    @memcpy(s.slots[0..n], next[0..n]);
    s.n = @intCast(n);
    if (s.hover) |h| if (h >= s.n) {
        s.hover = null;
    };
    retargetColors(m, ctx);
    placeHighlight(m, ctx, false);
    if (width_changed) m.widthChanged(ctx) else m.content_dirty = true;
    m.setAvailable(ctx, true);
}

pub fn setActive(m: *M.Module, ctx: *const M.Ctx, id: i32) void {
    const s = st(m);
    if (s.active == id and s.has_active) return;
    s.active = id;
    for (s.slots[0..s.n]) |*sl| if (sl.id == id) {
        sl.urgent = false;
    };
    retargetColors(m, ctx);
    placeHighlight(m, ctx, true);
    m.content_dirty = m.content_dirty or !m.animating();
}

pub fn setUrgent(m: *M.Module, ctx: *const M.Ctx, id: i32) void {
    const s = st(m);
    if (id == s.active) return;
    for (s.slots[0..s.n]) |*sl| if (sl.id == id) {
        sl.urgent = true;
    };
    retargetColors(m, ctx);
}

fn retargetColors(m: *M.Module, ctx: *const M.Ctx) void {
    const s = st(m);
    for (s.slots[0..s.n], 0..) |*sl, i| {
        const hovered = s.hover != null and s.hover.? == i;
        _ = sl.color.set(slotColor(m, sl, hovered), ctx.now, ctx.tr(ctx.anim.dot_color));
    }
    m.content_dirty = m.content_dirty or !m.animating();
}

fn indexOf(s: *const State, id: i32) ?usize {
    for (s.slots[0..s.n], 0..) |sl, i| if (sl.id == id) return i;
    return null;
}

fn placeHighlight(m: *M.Module, ctx: *const M.Ctx, animate: bool) void {
    const s = st(m);
    const i = indexOf(s, s.active) orelse {
        s.has_active = false;
        return;
    };
    const x: i32 = @as(i32, @intCast(i)) * s.dot_w;
    if (!s.has_active or !animate) {
        s.slide.snap(x);
    } else {
        _ = s.slide.set(x, ctx.now, ctx.tr(ctx.anim.workspace_slide));
    }
    s.has_active = true;
}

pub fn hover(m: *M.Module, ctx: *const M.Ctx, rel_x: ?i32) void {
    const s = st(m);
    var new: ?u8 = null;
    if (rel_x) |rx| {
        const x = rx - m.px(@as(i32, m.style().padding));
        if (x >= 0 and s.dot_w > 0) {
            const i = @divTrunc(x, s.dot_w);
            if (i < s.n) new = @intCast(i);
        }
    }
    if (new == s.hover) return;
    s.hover = new;
    retargetColors(m, ctx);
}

/// Workspace id under rel_x (pill-relative), if any.
pub fn click(m: *M.Module, rel_x: i32) ?i32 {
    const s = st(m);
    const x = rel_x - m.px(@as(i32, m.style().padding));
    if (x < 0 or s.dot_w == 0) return null;
    const i: usize = @intCast(@divTrunc(x, s.dot_w));
    if (i >= s.n) return null;
    return s.slots[i].id;
}

pub fn width(m: *const M.Module) i32 {
    const s = stc(m);
    if (s.n == 0) return 0;
    return 2 * m.px(@as(i32, m.style().padding)) + @as(i32, s.n) * s.dot_w;
}

/// Called at load with fonts: resolve dot glyphs and the slot width.
pub fn maxWidth(m: *const M.Module, fonts: *const render.Fonts) i32 {
    const s: *State = @constCast(stc(m));
    const sp = m.spec.spec.workspaces;
    var adv: i32 = 0;
    for (sp.icons, 0..) |cp, i| {
        s.glyphs[i] = fonts.glyph(m.bold, cp);
        if (s.glyphs[i]) |g| adv = @max(adv, g.advance.x);
    }
    s.dot_w = adv + 2 * m.px(@as(i32, sp.dot_padding));
    return @as(i32, max_slots) * s.dot_w;
}

pub fn animating(m: *const M.Module) bool {
    const s = stc(m);
    if (s.slide.active) return true;
    for (s.slots[0..s.n]) |sl| if (sl.color.active) return true;
    return false;
}

pub fn step(m: *M.Module, now: u32) bool {
    const s = st(m);
    var any = s.slide.step(now);
    for (s.slots[0..s.n]) |*sl| any = sl.color.step(now) or any;
    return any;
}

pub fn draw(m: *M.Module, paint: *render.Paint, fonts: *const render.Fonts, cv: render.Canvas, x: i32, y: i32, w: i32, h: i32, now: u32) void {
    _ = w;
    const s = st(m);
    const sp = m.spec.spec.workspaces;
    const x0 = x + m.px(@as(i32, m.style().padding));
    const baseline = y + @divTrunc(h - (fonts.ascent + fonts.descent), 2) + fonts.ascent;
    if (s.hover) |hi| {
        paint.roundRect(cv, x0 + @as(i32, hi) * s.dot_w, y, s.dot_w, h, m.px(sp.hover_radius), m.style().hover_bg);
    }
    for (s.slots[0..s.n], 0..) |*sl, i| {
        const g = s.glyphs[@intFromEnum(slotIcon(sl, s.active))] orelse continue;
        const sx = x0 + @as(i32, @intCast(i)) * s.dot_w;
        paint.glyph(cv, g, sx + @divTrunc(s.dot_w - g.advance.x, 2), baseline, sl.color.value(now));
    }
    if (s.has_active) {
        if (s.glyphs[@intFromEnum(Idx.active)]) |g| {
            const hx = x0 + s.slide.value(now);
            paint.glyph(cv, g, hx + @divTrunc(s.dot_w - g.advance.x, 2), baseline, sp.colors[@intFromEnum(Idx.active)]);
        }
    }
}

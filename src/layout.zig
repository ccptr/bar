//! Pure layout: place module rectangles left / center / right. All values in buffer px.
const std = @import("std");
const config = @import("config.zig");

pub const Item = struct {
    side: config.Side,
    visible: bool,
    w: i32,
    h: i32,
};

pub const Slot = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    visible: bool = false,
};

pub const Params = struct {
    bar_w: i32,
    /// Space between screen edges and the outer modules.
    edge: i32,
    gap: i32,
    /// Top of the pill row and its default height (modules with other heights center on it).
    row_y: i32,
    row_h: i32,
};

pub fn compute(items: []const Item, p: Params, out: []Slot) void {
    for (items, out) |it, *o| {
        o.* = .{ .visible = it.visible and it.w > 0, .w = it.w, .h = it.h, .y = p.row_y + @divTrunc(p.row_h - it.h, 2) };
    }
    // Left: from the left edge.
    var x = p.edge;
    for (items, out) |it, *o| if (it.side == .left and o.visible) {
        o.x = x;
        x += o.w + p.gap;
    };
    // Right: from the right edge, right-to-left.
    x = p.bar_w - p.edge;
    var i: usize = items.len;
    while (i > 0) {
        i -= 1;
        if (items[i].side != .right or !out[i].visible) continue;
        x -= out[i].w;
        out[i].x = x;
        x -= p.gap;
    }
    // Center: the group is centered on the bar.
    var total: i32 = 0;
    var count: i32 = 0;
    for (items, out) |it, o| if (it.side == .center and o.visible) {
        total += o.w;
        count += 1;
    };
    if (count > 0) total += p.gap * (count - 1);
    x = @divTrunc(p.bar_w - total, 2);
    for (items, out) |it, *o| if (it.side == .center and o.visible) {
        o.x = x;
        x += o.w + p.gap;
    };
}

/// Hit test on x only: the whole bar height is clickable, so flicking the pointer to
/// the screen edge still hits the module under it.
pub fn hit(slots: []const Slot, x: i32) ?usize {
    for (slots, 0..) |s, k| {
        if (s.visible and x >= s.x and x < s.x + s.w) return k;
    }
    return null;
}

test "left, center and right placement (Ember geometry)" {
    const items = [_]Item{
        .{ .side = .left, .visible = true, .w = 133, .h = 22 }, // workspaces
        .{ .side = .left, .visible = false, .w = 0, .h = 22 }, // submap hidden
        .{ .side = .center, .visible = true, .w = 150, .h = 22 }, // clock
        .{ .side = .right, .visible = true, .w = 27, .h = 22 }, // vpn
        .{ .side = .right, .visible = true, .w = 62, .h = 22 }, // battery
    };
    var out: [items.len]Slot = undefined;
    compute(&items, .{ .bar_w = 1366, .edge = 6, .gap = 4, .row_y = 3, .row_h = 22 }, &out);
    try std.testing.expectEqual(@as(i32, 6), out[0].x);
    try std.testing.expect(!out[1].visible);
    try std.testing.expectEqual(@as(i32, (1366 - 150) / 2), out[2].x);
    // Battery hugs the right edge; vpn sits one gap to its left.
    try std.testing.expectEqual(@as(i32, 1366 - 6 - 62), out[4].x);
    try std.testing.expectEqual(@as(i32, 1366 - 6 - 62 - 4 - 27), out[3].x);
    try std.testing.expectEqual(@as(i32, 3), out[3].y);
}

test "hidden modules leave no gap; heights center on the row" {
    const items = [_]Item{
        .{ .side = .right, .visible = true, .w = 10, .h = 22 },
        .{ .side = .right, .visible = false, .w = 50, .h = 22 },
        .{ .side = .right, .visible = true, .w = 20, .h = 18 },
    };
    var out: [items.len]Slot = undefined;
    compute(&items, .{ .bar_w = 100, .edge = 0, .gap = 5, .row_y = 3, .row_h = 22 }, &out);
    try std.testing.expectEqual(@as(i32, 80), out[2].x);
    try std.testing.expectEqual(@as(i32, 65), out[0].x);
    try std.testing.expectEqual(@as(i32, 5), out[2].y);
}

test "center group with gaps and hit testing" {
    const items = [_]Item{
        .{ .side = .center, .visible = true, .w = 40, .h = 22 },
        .{ .side = .center, .visible = true, .w = 20, .h = 22 },
    };
    var out: [items.len]Slot = undefined;
    compute(&items, .{ .bar_w = 200, .edge = 6, .gap = 4, .row_y = 3, .row_h = 22 }, &out);
    try std.testing.expectEqual(@as(i32, 68), out[0].x);
    try std.testing.expectEqual(@as(i32, 112), out[1].x);
    try std.testing.expectEqual(@as(?usize, 0), hit(&out, 68));
    try std.testing.expectEqual(@as(?usize, null), hit(&out, 109)); // in the gap
    try std.testing.expectEqual(@as(?usize, 1), hit(&out, 131));
    try std.testing.expectEqual(@as(?usize, null), hit(&out, 132));
}

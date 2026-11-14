//! Colors are stored as premultiplied ARGB u32 (pixman a8r8g8b8 layout).
const std = @import("std");

pub const Argb = u32;

pub const ParseError = error{InvalidColor};

/// Parse "#rrggbb" or "#rrggbbaa" into premultiplied ARGB.
pub fn parseHex(s: []const u8) ParseError!Argb {
    if (s.len != 7 and s.len != 9) return error.InvalidColor;
    if (s[0] != '#') return error.InvalidColor;
    const r = std.fmt.parseUnsigned(u8, s[1..3], 16) catch return error.InvalidColor;
    const g = std.fmt.parseUnsigned(u8, s[3..5], 16) catch return error.InvalidColor;
    const b = std.fmt.parseUnsigned(u8, s[5..7], 16) catch return error.InvalidColor;
    const a: u8 = if (s.len == 9) std.fmt.parseUnsigned(u8, s[7..9], 16) catch return error.InvalidColor else 0xff;
    return premul(a, r, g, b);
}

pub fn premul(a: u8, r: u8, g: u8, b: u8) Argb {
    const pa: u32 = a;
    const pr: u32 = (@as(u32, r) * pa + 127) / 255;
    const pg: u32 = (@as(u32, g) * pa + 127) / 255;
    const pb: u32 = (@as(u32, b) * pa + 127) / 255;
    return (pa << 24) | (pr << 16) | (pg << 8) | pb;
}

pub fn alpha(c: Argb) u8 {
    return @truncate(c >> 24);
}

pub fn isOpaque(c: Argb) bool {
    return alpha(c) == 0xff;
}

/// Integer lerp of premultiplied ARGB. `t` is 0..65535 (0 = a, 65535 = b).
/// Uses two packed lanes per multiply (00RR00BB and 00AA00GG), the classic trick.
pub fn lerp(a: Argb, b: Argb, t: u16) Argb {
    if (t == 0) return a;
    if (t == 0xffff) return b;
    const w: u32 = t >> 8; // 0..255
    const w2 = w + (w >> 7); // map 255 -> 256 so t near max reaches b
    const iw2: u32 = 256 - w2;
    const a_rb = a & 0x00ff00ff;
    const a_ag = (a >> 8) & 0x00ff00ff;
    const b_rb = b & 0x00ff00ff;
    const b_ag = (b >> 8) & 0x00ff00ff;
    const rb = ((a_rb * iw2 + b_rb * w2) >> 8) & 0x00ff00ff;
    const ag = ((a_ag * iw2 + b_ag * w2) >> 8) & 0x00ff00ff;
    return rb | (ag << 8);
}

/// pixman_color_t uses 16-bit channels (premultiplied).
pub fn toPixman16(c: Argb) [4]u16 {
    const a: u16 = @truncate(c >> 24);
    const r: u16 = @truncate((c >> 16) & 0xff);
    const g: u16 = @truncate((c >> 8) & 0xff);
    const b: u16 = @truncate(c & 0xff);
    return .{ r * 257, g * 257, b * 257, a * 257 };
}

test "parse hex" {
    try std.testing.expectEqual(@as(Argb, 0xff14141b), try parseHex("#14141b"));
    try std.testing.expectEqual(@as(Argb, 0xffe9a26b), try parseHex("#E9A26B"));
    // 50% alpha white -> premultiplied 0x80808080
    try std.testing.expectEqual(@as(Argb, 0x80808080), try parseHex("#ffffff80"));
    try std.testing.expectEqual(@as(Argb, 0), try parseHex("#ff000000"));
    try std.testing.expectError(error.InvalidColor, parseHex("14141b"));
    try std.testing.expectError(error.InvalidColor, parseHex("#14141"));
    try std.testing.expectError(error.InvalidColor, parseHex("#zz141b"));
}

test "lerp endpoints and midpoint" {
    const a: Argb = 0xff000000;
    const b: Argb = 0xffffffff;
    try std.testing.expectEqual(a, lerp(a, b, 0));
    try std.testing.expectEqual(b, lerp(a, b, 0xffff));
    const m = lerp(a, b, 0x8000);
    try std.testing.expectEqual(@as(u8, 0xff), alpha(m));
    const r: u8 = @truncate(m >> 16);
    try std.testing.expect(r >= 0x7e and r <= 0x81);
    // Monotonic in t.
    var prev: u8 = 0;
    var t: u32 = 0;
    while (t <= 0xffff) : (t += 0x0fff) {
        const x: u8 = @truncate(lerp(a, b, @intCast(t)) >> 8);
        try std.testing.expect(x >= prev);
        prev = x;
    }
    // Lerp between equal colors is identity.
    try std.testing.expectEqual(@as(Argb, 0xffe9a26b), lerp(0xffe9a26b, 0xffe9a26b, 1234));
}

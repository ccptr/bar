//! Format strings, compiled at load time into a small token list.
//!
//!   "{icon:sky}  {volume}%"     placeholder `icon` in color sky, literal, placeholder, literal
//!   "{:rose}󰤮{:}  offline"      color span: literal in rose, then back to the default color
//!   "{{" / "}}"                  literal braces
//!
//! Colors are palette names or #rrggbb / #rrggbbaa. At runtime, expanding a format is
//! copying codepoints into a fixed `Text` buffer: no parsing and no allocation.
const std = @import("std");
const color = @import("color.zig");

pub const max_cells = 96;
pub const max_spans = 8;

pub const Token = union(enum) {
    /// Literal codepoints: cps[start..start+len].
    lit: struct { start: u16, len: u16 },
    /// Placeholder by index into the module's placeholder list, optional own color.
    ph: struct { id: u8, color: ?color.Argb },
    /// Color span change (null = back to the module's default foreground).
    span: ?color.Argb,
};

pub const Format = struct {
    tokens: []const Token,
    cps: []const u21,

    pub const empty: Format = .{ .tokens = &.{}, .cps = &.{} };

    /// Every codepoint that can appear literally (for glyph pre-warming).
    pub fn literals(self: Format) []const u21 {
        return self.cps;
    }

    pub fn usesPlaceholder(self: Format, id: u8) bool {
        for (self.tokens) |t| switch (t) {
            .ph => |p| if (p.id == id) return true,
            else => {},
        };
        return false;
    }
};

pub const CompileError = error{ InvalidFormat, UnknownPlaceholder, UnknownColor, OutOfMemory };

pub const Diag = struct {
    msg_buf: [160]u8 = undefined,
    msg: []const u8 = "",

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        self.msg = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..];
    }
};

/// Resolves a color name to ARGB; returns null for unknown names.
pub const ColorResolver = struct {
    ctx: *const anyopaque,
    resolveFn: *const fn (ctx: *const anyopaque, name: []const u8) ?color.Argb,

    pub fn resolve(self: ColorResolver, name: []const u8) ?color.Argb {
        if (name.len > 0 and name[0] == '#') return color.parseHex(name) catch null;
        return self.resolveFn(self.ctx, name);
    }
};

pub fn compile(
    arena: std.mem.Allocator,
    src: []const u8,
    placeholders: []const []const u8,
    colors: ColorResolver,
    diag: *Diag,
) CompileError!Format {
    var tokens: std.ArrayList(Token) = .empty;
    var cps: std.ArrayList(u21) = .empty;

    var lit_start: usize = 0;
    var i: usize = 0;
    const view = std.unicode.Utf8View.init(src) catch {
        diag.set("format \"{s}\" is not valid UTF-8", .{src});
        return error.InvalidFormat;
    };
    _ = view;

    const flushLit = struct {
        fn f(a: std.mem.Allocator, toks: *std.ArrayList(Token), cp_list: *std.ArrayList(u21), start: *usize) !void {
            const len = cp_list.items.len - start.*;
            if (len > 0) try toks.append(a, .{ .lit = .{ .start = @intCast(start.*), .len = @intCast(len) } });
            start.* = cp_list.items.len;
        }
    }.f;

    while (i < src.len) {
        const ch = src[i];
        if (ch == '{') {
            if (i + 1 < src.len and src[i + 1] == '{') {
                try cps.append(arena, '{');
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, src, i + 1, '}') orelse {
                diag.set("unterminated '{{' in format \"{s}\"", .{src});
                return error.InvalidFormat;
            };
            const inner = src[i + 1 .. close];
            try flushLit(arena, &tokens, &cps, &lit_start);
            const colon = std.mem.indexOfScalar(u8, inner, ':');
            const name = if (colon) |c| inner[0..c] else inner;
            const color_name: ?[]const u8 = if (colon) |c| inner[c + 1 ..] else null;

            var resolved: ?color.Argb = null;
            if (color_name) |cn| {
                if (cn.len > 0) {
                    resolved = colors.resolve(cn) orelse {
                        diag.set("unknown color '{s}' in format \"{s}\"", .{ cn, src });
                        return error.UnknownColor;
                    };
                }
            }
            if (name.len == 0) {
                if (color_name == null) {
                    diag.set("empty placeholder '{{}}' in format \"{s}\"", .{src});
                    return error.InvalidFormat;
                }
                try tokens.append(arena, .{ .span = resolved });
            } else {
                const id = for (placeholders, 0..) |p, k| {
                    if (std.mem.eql(u8, p, name)) break k;
                } else {
                    var list_buf: [96]u8 = undefined;
                    var w: usize = 0;
                    for (placeholders, 0..) |p, k| {
                        const sep = if (k == 0) "" else ", ";
                        const s = std.fmt.bufPrint(list_buf[w..], "{s}{s}", .{ sep, p }) catch break;
                        w += s.len;
                    }
                    diag.set("unknown placeholder '{{{s}}}' in format \"{s}\" (available: {s})", .{ name, src, list_buf[0..w] });
                    return error.UnknownPlaceholder;
                };
                try tokens.append(arena, .{ .ph = .{ .id = @intCast(id), .color = resolved } });
            }
            i = close + 1;
            continue;
        }
        if (ch == '}') {
            if (i + 1 < src.len and src[i + 1] == '}') {
                try cps.append(arena, '}');
                i += 2;
                continue;
            }
            diag.set("unmatched '}}' in format \"{s}\"", .{src});
            return error.InvalidFormat;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch {
            diag.set("format \"{s}\" is not valid UTF-8", .{src});
            return error.InvalidFormat;
        };
        if (i + n > src.len) return error.InvalidFormat;
        const cp = std.unicode.utf8Decode(src[i .. i + n]) catch return error.InvalidFormat;
        try cps.append(arena, cp);
        i += n;
    }
    try flushLit(arena, &tokens, &cps, &lit_start);

    return .{ .tokens = try tokens.toOwnedSlice(arena), .cps = try cps.toOwnedSlice(arena) };
}

/// Decode a UTF-8 string into codepoints (load-time helper for icons/labels).
pub fn decodeAll(arena: std.mem.Allocator, s: []const u8) error{ InvalidUtf8, OutOfMemory }![]const u21 {
    var out: std.ArrayList(u21) = .empty;
    var it = (std.unicode.Utf8View.init(s) catch return error.InvalidUtf8).iterator();
    while (it.nextCodepoint()) |cp| try out.append(arena, cp);
    return out.toOwnedSlice(arena);
}

/// Decode a single-codepoint string (icons). Returns error for empty / multi.
pub fn decodeOne(s: []const u8) error{InvalidUtf8}!u21 {
    var it = (std.unicode.Utf8View.init(s) catch return error.InvalidUtf8).iterator();
    const cp = it.nextCodepoint() orelse return error.InvalidUtf8;
    return cp;
}

// --------------------------------------------------------------------- runtime text

/// The rendered content of a module: codepoints, each tagged with a span index.
/// Span colors are `null` for "module foreground" (which may itself be animated).
pub const Text = struct {
    cps: [max_cells]u21 = undefined,
    span_of: [max_cells]u8 = undefined,
    len: u16 = 0,
    spans: [max_spans]?color.Argb = undefined,
    span_count: u8 = 0,
    cur_span: ?color.Argb = null,
    overflow: bool = false,

    pub fn reset(self: *Text) void {
        self.len = 0;
        self.span_count = 0;
        self.cur_span = null;
        self.overflow = false;
    }

    fn spanIndex(self: *Text, c: ?color.Argb) u8 {
        if (self.span_count > 0 and self.spans[self.span_count - 1] == c) return self.span_count - 1;
        if (self.span_count == max_spans) return self.span_count - 1;
        self.spans[self.span_count] = c;
        self.span_count += 1;
        return self.span_count - 1;
    }

    pub fn putColored(self: *Text, cp: u21, c: ?color.Argb) void {
        if (self.len == max_cells) {
            self.overflow = true;
            return;
        }
        self.span_of[self.len] = self.spanIndex(c);
        self.cps[self.len] = cp;
        self.len += 1;
    }

    pub fn putCps(self: *Text, s: []const u21, c: ?color.Argb) void {
        for (s) |cp| self.putColored(cp, c);
    }

    /// UTF-8 string (e.g. an SSID). Invalid bytes become U+FFFD.
    pub fn putUtf8(self: *Text, s: []const u8, c: ?color.Argb) void {
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
                self.putColored(0xfffd, c);
                i += 1;
                continue;
            };
            if (i + n > s.len) {
                self.putColored(0xfffd, c);
                break;
            }
            const cp = std.unicode.utf8Decode(s[i .. i + n]) catch 0xfffd;
            self.putColored(cp, c);
            i += n;
        }
    }

    /// Unsigned decimal, no allocation.
    pub fn putInt(self: *Text, v: u32, c: ?color.Argb) void {
        var buf: [10]u8 = undefined;
        var n: usize = 0;
        var x = v;
        while (true) {
            buf[buf.len - 1 - n] = @intCast('0' + x % 10);
            n += 1;
            x /= 10;
            if (x == 0) break;
        }
        for (buf[buf.len - n ..]) |d| self.putColored(d, c);
    }

    /// Two-digit zero-padded (clock fields).
    pub fn put2(self: *Text, v: u32, c: ?color.Argb) void {
        self.putColored(@intCast('0' + (v / 10) % 10), c);
        self.putColored(@intCast('0' + v % 10), c);
    }

    pub fn slice(self: *const Text) []const u21 {
        return self.cps[0..self.len];
    }

    pub fn eql(a: *const Text, b: *const Text) bool {
        if (a.len != b.len or a.span_count != b.span_count) return false;
        if (!std.mem.eql(u21, a.cps[0..a.len], b.cps[0..b.len])) return false;
        if (!std.mem.eql(u8, a.span_of[0..a.len], b.span_of[0..b.len])) return false;
        for (a.spans[0..a.span_count], b.spans[0..b.span_count]) |x, y| if (x != y) return false;
        return true;
    }

    /// Truncate to `max` cells with a trailing ellipsis.
    pub fn truncate(self: *Text, max: u16) void {
        if (max == 0 or self.len <= max) return;
        self.len = max - 1;
        const sp = self.span_of[self.len -| 1];
        self.cps[self.len] = 0x2026;
        self.span_of[self.len] = sp;
        self.len += 1;
    }
};

/// Expand a compiled format. `ctx.placeholder(id, *Text, color)` writes placeholder content.
pub fn expand(f: Format, out: *Text, ctx: anytype) void {
    var span: ?color.Argb = null;
    for (f.tokens) |t| switch (t) {
        .lit => |l| out.putCps(f.cps[l.start .. l.start + l.len], span),
        .ph => |p| ctx.placeholder(p.id, out, p.color orelse span),
        .span => |s| span = s,
    };
}

// ------------------------------------------------------------------------- tests

const TestPalette = struct {
    fn resolve(_: *const anyopaque, name: []const u8) ?color.Argb {
        if (std.mem.eql(u8, name, "sky")) return 0xff82b8d0;
        if (std.mem.eql(u8, name, "rose")) return 0xffe5707e;
        return null;
    }
    const resolver: ColorResolver = .{ .ctx = undefined, .resolveFn = resolve };
};

test "compile literal, placeholder and color" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const f = try compile(a, "{icon:sky}  {volume}%", &.{ "icon", "volume" }, TestPalette.resolver, &d);
    try std.testing.expectEqual(@as(usize, 4), f.tokens.len);
    try std.testing.expectEqual(@as(u8, 0), f.tokens[0].ph.id);
    try std.testing.expectEqual(@as(?color.Argb, 0xff82b8d0), f.tokens[0].ph.color);
    try std.testing.expectEqual(@as(u16, 2), f.tokens[1].lit.len);
    try std.testing.expectEqual(@as(u8, 1), f.tokens[2].ph.id);
    try std.testing.expectEqual(@as(?color.Argb, null), f.tokens[2].ph.color);
    try std.testing.expectEqual(@as(u21, '%'), f.cps[f.tokens[3].lit.start]);
}

test "compile spans, braces, hex colors, unicode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const f = try compile(a, "{:rose}󰤮{:}  {{x}} {:#102030}", &.{}, TestPalette.resolver, &d);
    try std.testing.expectEqual(@as(?color.Argb, 0xffe5707e), f.tokens[0].span);
    try std.testing.expectEqual(@as(u21, 0xf092e), f.cps[f.tokens[1].lit.start]);
    try std.testing.expectEqual(@as(?color.Argb, null), f.tokens[2].span);
    // "  {x} " literal
    const l = f.tokens[3].lit;
    try std.testing.expectEqualSlices(u21, &.{ ' ', ' ', '{', 'x', '}', ' ' }, f.cps[l.start .. l.start + l.len]);
    try std.testing.expectEqual(@as(?color.Argb, 0xff102030), f.tokens[4].span);
}

test "compile errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    try std.testing.expectError(error.UnknownPlaceholder, compile(a, "{nope}", &.{ "icon", "volume" }, TestPalette.resolver, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.msg, "available: icon, volume") != null);
    try std.testing.expectError(error.UnknownColor, compile(a, "{icon:mauve}", &.{"icon"}, TestPalette.resolver, &d));
    try std.testing.expectError(error.InvalidFormat, compile(a, "{icon", &.{"icon"}, TestPalette.resolver, &d));
    try std.testing.expectError(error.InvalidFormat, compile(a, "a}b", &.{}, TestPalette.resolver, &d));
    try std.testing.expectError(error.InvalidFormat, compile(a, "{}", &.{}, TestPalette.resolver, &d));
    try std.testing.expectError(error.InvalidFormat, compile(a, "\xff", &.{}, TestPalette.resolver, &d));
}

test "expand into text with spans" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const f = try compile(a, "{icon:sky}  {volume}%", &.{ "icon", "volume" }, TestPalette.resolver, &d);
    const Ctx = struct {
        vol: u32,
        pub fn placeholder(self: @This(), id: u8, out: *Text, c: ?color.Argb) void {
            switch (id) {
                0 => out.putColored(0xf057e, c),
                1 => out.putInt(self.vol, c),
                else => unreachable,
            }
        }
    };
    var t: Text = .{};
    expand(f, &t, Ctx{ .vol = 42 });
    try std.testing.expectEqualSlices(u21, &.{ 0xf057e, ' ', ' ', '4', '2', '%' }, t.slice());
    try std.testing.expectEqual(@as(u8, 2), t.span_count);
    try std.testing.expectEqual(@as(?color.Argb, 0xff82b8d0), t.spans[0]);
    try std.testing.expectEqual(@as(?color.Argb, null), t.spans[1]);
    try std.testing.expectEqual(@as(u8, 0), t.span_of[0]);
    try std.testing.expectEqual(@as(u8, 1), t.span_of[1]);

    var t2: Text = .{};
    expand(f, &t2, Ctx{ .vol = 42 });
    try std.testing.expect(t.eql(&t2));
    t2.reset();
    expand(f, &t2, Ctx{ .vol = 100 });
    try std.testing.expect(!t.eql(&t2));
}

test "number formatting" {
    var t: Text = .{};
    t.putInt(0, null);
    t.putInt(7, null);
    t.putInt(100, null);
    t.putInt(4294967295, null);
    t.put2(5, null);
    t.put2(13, null);
    var buf: [32]u8 = undefined;
    for (t.slice(), 0..) |cp, i| buf[i] = @intCast(cp);
    try std.testing.expectEqualStrings("0710042949672950513", buf[0..t.len]);
}

test "truncate with ellipsis" {
    var t: Text = .{};
    t.putUtf8("Jamie Reimer-5G-extended-name", null);
    t.truncate(10);
    try std.testing.expectEqual(@as(u16, 10), t.len);
    try std.testing.expectEqual(@as(u21, 0x2026), t.cps[9]);
    try std.testing.expectEqual(@as(u21, 'J'), t.cps[0]);
    var s: Text = .{};
    s.putUtf8("short", null);
    s.truncate(10);
    try std.testing.expectEqual(@as(u16, 5), s.len);
}

test "utf8 with invalid bytes" {
    var t: Text = .{};
    t.putUtf8("a\xffb", null);
    try std.testing.expectEqualSlices(u21, &.{ 'a', 0xfffd, 'b' }, t.slice());
}

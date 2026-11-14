//! Software rendering with pixman + fcft. Everything that can be precomputed is built
//! at load (fonts, warm glyph cache, corner masks); per-frame drawing allocates nothing.
const std = @import("std");
const c = @import("c");
const color = @import("color.zig");
const sys = @import("sys.zig");

pub const Glyph = c.struct_fcft_glyph;

// ------------------------------------------------------------------ fonts

pub const Fonts = struct {
    regular: *c.struct_fcft_font,
    bold: *c.struct_fcft_font,
    ascent: i32,
    descent: i32,
    height: i32,
    /// Widest advance over the pre-warmed ASCII set (used for max-width estimates).
    max_ascii_advance: i32 = 0,

    pub fn init(regular: [:0]const u8, bold: [:0]const u8, fallbacks: []const [:0]const u8, scale: u32, buf: []u8) !Fonts {
        const reg = try openFont(regular, fallbacks, scale, buf);
        errdefer c.fcft_destroy(reg);
        const bld = try openFont(bold, fallbacks, scale, buf);
        return .{
            .regular = reg,
            .bold = bld,
            .ascent = reg.ascent,
            .descent = reg.descent,
            .height = reg.height,
        };
    }

    fn openFont(pattern: [:0]const u8, fallbacks: []const [:0]const u8, scale: u32, buf: []u8) !*c.struct_fcft_font {
        var names: [9][*c]const u8 = undefined;
        names[0] = (try scalePattern(pattern, scale, buf[0 .. buf.len / 2])).ptr;
        var n: usize = 1;
        for (fallbacks) |f| {
            if (n == names.len) break;
            names[n] = f.ptr;
            n += 1;
        }
        return c.fcft_from_name(n, @ptrCast(&names), null) orelse {
            sys.err("failed to load font '{s}'", .{pattern});
            return error.FontLoad;
        };
    }

    pub fn deinit(self: *Fonts) void {
        c.fcft_destroy(self.regular);
        c.fcft_destroy(self.bold);
    }

    pub fn font(self: *const Fonts, bold: bool) *c.struct_fcft_font {
        return if (bold) self.bold else self.regular;
    }

    pub fn glyph(self: *const Fonts, bold: bool, cp: u21) ?*const Glyph {
        return c.fcft_rasterize_char_utf32(self.font(bold), cp, c.FCFT_SUBPIXEL_NONE);
    }

    /// Rasterize every codepoint once in both weights so steady-state rendering only
    /// ever hits fcft's cache.
    pub fn warm(self: *Fonts, cps: []const u21) void {
        for (cps) |cp| {
            inline for (.{ false, true }) |b| {
                if (self.glyph(b, cp)) |g| {
                    if (cp >= 0x20 and cp < 0x7f) self.max_ascii_advance = @max(self.max_ascii_advance, g.advance.x);
                }
            }
        }
    }
};

/// Multiply a ":pixelsize=N" / ":size=N" value by `scale` (integer output scales).
pub fn scalePattern(pattern: [:0]const u8, scale: u32, buf: []u8) ![:0]const u8 {
    if (scale <= 1) return pattern;
    inline for (.{ "pixelsize=", "size=" }) |key| {
        if (std.mem.indexOf(u8, pattern, key)) |i| {
            const start = i + key.len;
            var end = start;
            while (end < pattern.len and (std.ascii.isDigit(pattern[end]) or pattern[end] == '.')) end += 1;
            const v = std.fmt.parseFloat(f64, pattern[start..end]) catch return pattern;
            return std.fmt.bufPrintSentinel(buf, "{s}{d}{s}", .{ pattern[0..start], v * @as(f64, @floatFromInt(scale)), pattern[end..] }, 0) catch pattern;
        }
    }
    return pattern;
}

// ------------------------------------------------------------------ canvas

pub const Canvas = struct {
    img: *c.pixman_image_t,
    data: [*]u32,
    /// Stride in u32 units.
    stride: u32,
    w: i32,
    h: i32,

    pub fn init(data: [*]u32, w: i32, h: i32, stride_bytes: u32, opaque_fmt: bool) !Canvas {
        const fmt: c.pixman_format_code_t = if (opaque_fmt) c.PIXMAN_x8r8g8b8 else c.PIXMAN_a8r8g8b8;
        const img = c.pixman_image_create_bits_no_clear(fmt, w, h, data, @intCast(stride_bytes)) orelse return error.Pixman;
        return .{ .img = img, .data = data, .stride = stride_bytes / 4, .w = w, .h = h };
    }

    pub fn deinit(self: *Canvas) void {
        _ = c.pixman_image_unref(self.img);
    }

    /// Opaque/SRC rectangle fill (no allocation: pixman_fill fast path).
    pub fn fill(self: Canvas, x: i32, y: i32, w: i32, h: i32, col: color.Argb) void {
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x + w, self.w);
        const y1 = @min(y + h, self.h);
        if (x1 <= x0 or y1 <= y0) return;
        _ = c.pixman_fill(@ptrCast(self.data), @intCast(self.stride), 32, x0, y0, x1 - x0, y1 - y0, col);
    }

    /// Copy a rectangle from another canvas of the same size (buffer copy-forward).
    pub fn copyFrom(self: Canvas, src: Canvas, x: i32, y: i32, w: i32, h: i32) void {
        if (w <= 0 or h <= 0) return;
        _ = c.pixman_blt(@ptrCast(src.data), @ptrCast(self.data), @intCast(src.stride), @intCast(self.stride), 32, 32, x, y, x, y, w, h);
    }
};

// ------------------------------------------------------------------ paint resources

/// A8 coverage masks for the four corners of one radius.
pub const Corners = struct {
    r: u16,
    masks: [4]*c.pixman_image_t, // tl, tr, bl, br

    pub fn init(r: u16) !Corners {
        var out: Corners = .{ .r = r, .masks = undefined };
        for (&out.masks, 0..) |*m, k| {
            const img = c.pixman_image_create_bits(c.PIXMAN_a8, r, r, null, 0) orelse return error.Pixman;
            const data: [*]u8 = @ptrCast(c.pixman_image_get_data(img));
            const stride: usize = @intCast(c.pixman_image_get_stride(img));
            const flip_x = k == 1 or k == 3;
            const flip_y = k == 2 or k == 3;
            for (0..r) |y| for (0..r) |x| {
                const cov = coverage(r, x, y);
                const dx = if (flip_x) r - 1 - x else x;
                const dy = if (flip_y) r - 1 - y else y;
                data[dy * stride + dx] = cov;
            };
            m.* = img;
        }
        return out;
    }

    pub fn deinit(self: *Corners) void {
        for (self.masks) |m| _ = c.pixman_image_unref(m);
    }
};

/// Anti-aliased coverage of pixel (x, y) in the top-left corner square of radius r,
/// with the circle centered at (r, r). 8x8 supersampling, computed once at load.
pub fn coverage(r: u16, x: usize, y: usize) u8 {
    const rf: f32 = @floatFromInt(r);
    var inside: u32 = 0;
    const n = 8;
    for (0..n) |sy| for (0..n) |sx| {
        const px = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(sx)) + 0.5) / n;
        const py = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) / n;
        const dx = rf - px;
        const dy = rf - py;
        if (dx * dx + dy * dy <= rf * rf) inside += 1;
    };
    return @intCast((inside * 255 + (n * n) / 2) / (n * n));
}

pub const Paint = struct {
    /// 1x1 repeating image used as the solid source; recoloring writes one pixel.
    solid_px: u32 = 0,
    solid: *c.pixman_image_t = undefined,
    corners: [4]?Corners = .{ null, null, null, null },

    pub fn init(self: *Paint) !void {
        self.solid = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, &self.solid_px, 4) orelse return error.Pixman;
        c.pixman_image_set_repeat(self.solid, c.PIXMAN_REPEAT_NORMAL);
    }

    pub fn deinit(self: *Paint) void {
        _ = c.pixman_image_unref(self.solid);
        for (&self.corners) |*co| if (co.*) |*x| x.deinit();
    }

    /// Precompute masks for a radius (load time).
    pub fn addRadius(self: *Paint, r: u16) !void {
        if (r == 0) return;
        for (self.corners) |co| if (co) |x| if (x.r == r) return;
        for (&self.corners) |*co| if (co.* == null) {
            co.* = try Corners.init(r);
            return;
        };
        return error.TooManyRadii;
    }

    fn cornersFor(self: *const Paint, r: u16) ?*const Corners {
        for (&self.corners) |*co| if (co.*) |*x| if (x.r == r) return x;
        return null;
    }

    fn setColor(self: *Paint, col: color.Argb) void {
        self.solid_px = col;
        // pixman reads the bits on every composite; no image state to invalidate.
    }

    /// Rounded rectangle. Corners are anti-aliased with the precomputed masks.
    pub fn roundRect(self: *Paint, cv: Canvas, x: i32, y: i32, w: i32, h: i32, radius: u16, col: color.Argb) void {
        if (w <= 0 or h <= 0) return;
        var r: i32 = radius;
        r = @min(r, @divTrunc(w, 2), @divTrunc(h, 2));
        const co = if (r > 0) self.cornersFor(@intCast(radius)) else null;
        if (co == null or r != radius) {
            // Too small for the mask (or no mask): plain rectangle.
            self.rect(cv, x, y, w, h, col);
            return;
        }
        self.rect(cv, x + r, y, w - 2 * r, h, col);
        self.rect(cv, x, y + r, r, h - 2 * r, col);
        self.rect(cv, x + w - r, y + r, r, h - 2 * r, col);
        self.setColor(col);
        const pos = [4][2]i32{ .{ x, y }, .{ x + w - r, y }, .{ x, y + h - r }, .{ x + w - r, y + h - r } };
        for (co.?.masks, pos) |m, p| {
            c.pixman_image_composite32(c.PIXMAN_OP_OVER, self.solid, m, cv.img, 0, 0, 0, 0, p[0], p[1], r, r);
        }
    }

    pub fn rect(self: *Paint, cv: Canvas, x: i32, y: i32, w: i32, h: i32, col: color.Argb) void {
        if (w <= 0 or h <= 0) return;
        if (color.isOpaque(col)) {
            cv.fill(x, y, w, h, col);
        } else {
            self.setColor(col);
            c.pixman_image_composite32(c.PIXMAN_OP_OVER, self.solid, null, cv.img, 0, 0, 0, 0, x, y, w, h);
        }
    }

    /// Draw one glyph with its pen position at (x, baseline).
    pub fn glyph(self: *Paint, cv: Canvas, g: *const Glyph, x: i32, baseline: i32, col: color.Argb) void {
        if (g.pix == null or g.width == 0) return;
        if (g.is_color_glyph) {
            c.pixman_image_composite32(c.PIXMAN_OP_OVER, g.pix, null, cv.img, 0, 0, 0, 0, x + g.x, baseline - g.y, g.width, g.height);
        } else {
            self.setColor(col);
            c.pixman_image_composite32(c.PIXMAN_OP_OVER, self.solid, g.pix, cv.img, 0, 0, 0, 0, x + g.x, baseline - g.y, g.width, g.height);
        }
    }
};

test "corner coverage is anti-aliased and monotonic toward the center" {
    // Outermost corner pixel is (mostly) outside, the pixel nearest the center is inside.
    try std.testing.expect(coverage(8, 0, 0) < 40);
    try std.testing.expectEqual(@as(u8, 255), coverage(8, 7, 7));
    // Partial coverage exists on the arc.
    var partial = false;
    for (0..8) |i| {
        const v = coverage(8, i, 2);
        if (v > 0 and v < 255) partial = true;
    }
    try std.testing.expect(partial);
    // Coverage never decreases moving toward the circle center along the diagonal.
    var prev: u8 = 0;
    for (0..8) |i| {
        const v = coverage(8, i, i);
        try std.testing.expect(v >= prev);
        prev = v;
    }
}

test "scale font pattern" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Foo:pixelsize=28:weight=bold", try scalePattern("Foo:pixelsize=14:weight=bold", 2, &buf));
    try std.testing.expectEqualStrings("Foo:size=21", try scalePattern("Foo:size=10.5", 2, &buf));
    try std.testing.expectEqualStrings("Foo:size=14", try scalePattern("Foo:size=14", 1, &buf));
}

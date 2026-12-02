//! Runtime state shared by every module: current text (with resolved glyph pointers),
//! visual tweens (background, foreground, per-span colors, width), hover, and drawing.
//! Kind-specific logic lives in modules/*.zig.
const std = @import("std");
const config = @import("config.zig");
const format = @import("format.zig");
const anim = @import("anim.zig");
const color = @import("color.zig");
const render = @import("render.zig");

pub const workspaces = @import("modules/workspaces.zig");
pub const submap = @import("modules/submap.zig");
pub const clock = @import("modules/clock.zig");
pub const network = @import("modules/network.zig");
pub const volume = @import("modules/volume.zig");
pub const backlight = @import("modules/backlight.zig");
pub const power_profile = @import("modules/power_profile.zig");
pub const cpu = @import("modules/cpu.zig");
pub const memory = @import("modules/memory.zig");
pub const disk = @import("modules/disk.zig");
pub const battery = @import("modules/battery.zig");

const Argb = color.Argb;

pub const State = union(config.Kind) {
    workspaces: workspaces.State,
    submap: submap.State,
    clock: clock.State,
    network: network.State,
    volume: volume.State,
    backlight: backlight.State,
    power_profile: power_profile.State,
    cpu: cpu.State,
    memory: memory.State,
    disk: disk.State,
    battery: battery.State,
};

/// Context passed to modules: fonts, timing and transitions.
pub const Ctx = struct {
    fonts: *render.Fonts,
    now: u32,
    smooth: bool,
    anim: *const config.Animation,
    scale: i32,

    pub fn tr(self: *const Ctx, t: anim.Transition) anim.Transition {
        return if (self.smooth) t else .{ .ms = 0, .easing = t.easing };
    }
};

pub const Module = struct {
    spec: *const config.ModuleSpec,
    index: u8,
    /// Source is available (otherwise hidden when hide_when_empty).
    available: bool = false,
    visible: bool = false,
    text: format.Text = .{},
    glyphs: [format.max_cells]?*const render.Glyph = undefined,
    content_w: i32 = 0,
    bold: bool,
    /// All text drawn in the (animated) foreground color, ignoring span colors.
    mono_text: bool = false,
    rest_bg: Argb,
    hovered: bool = false,
    bg: anim.ColorTween,
    fg: anim.ColorTween,
    spans: [format.max_spans]anim.ColorTween = undefined,
    width: anim.IntTween = .init(0),
    /// Upper bound of the pill width (buffer capacity in subsurface mode).
    max_w: i32 = 0,
    /// Content changed: redraw now on every bar.
    content_dirty: bool = true,
    /// Visibility or target width changed: re-layout.
    layout_dirty: bool = true,
    st: State,
    /// Test-only continuous pulse (BAR_TEST_PULSE): full cycle in ms, 0 = off.
    pulse_cycle: u32 = 0,
    pulse_bg: [2]Argb = .{ 0, 0 },
    pulse_fg: [2]Argb = .{ 0, 0 },
    /// Output scale (all geometry here is in buffer pixels).
    scale: i32 = 1,

    pub fn px(self: *const Module, v: anytype) @TypeOf(v) {
        return v * @as(@TypeOf(v), @intCast(self.scale));
    }

    pub fn init(spec: *const config.ModuleSpec, index: u8, scale: i32) Module {
        return .{
            .scale = scale,
            .spec = spec,
            .index = index,
            .bold = spec.style.bold,
            .rest_bg = spec.style.bg,
            .bg = .init(spec.style.bg),
            .fg = .init(spec.style.fg),
            .st = switch (spec.kind) {
                inline else => |k| @unionInit(State, @tagName(k), .{}),
            },
        };
    }

    pub fn style(self: *const Module) *const config.Style {
        return &self.spec.style;
    }

    /// Replace the content. Text changes immediately; colors of matching spans fade
    /// (state_color) and the pill width animates when it changes.
    pub fn setText(self: *Module, ctx: *const Ctx, t: *const format.Text) void {
        var nt = t.*;
        nt.truncate(self.spec.max_length);
        const same_spans = nt.span_count == self.text.span_count;
        if (nt.eql(&self.text) and self.available) return;
        // Resolve glyphs + measure (cache hits: everything was pre-warmed at load).
        var w: i32 = 0;
        for (nt.slice(), 0..) |cp, i| {
            const g = ctx.fonts.glyph(self.bold, cp);
            self.glyphs[i] = g;
            if (g) |gg| w += gg.advance.x;
        }
        for (0..nt.span_count) |i| {
            const target = nt.spans[i] orelse self.fg.to;
            if (same_spans and self.visible) {
                _ = self.spans[i].set(target, ctx.now, ctx.tr(ctx.anim.state_color));
            } else {
                self.spans[i] = .init(target);
            }
        }
        self.text = nt;
        self.content_w = w;
        self.content_dirty = true;
        self.setAvailable(ctx, true);
        self.retarget(ctx);
    }

    /// Re-measure after a font change (bold toggle).
    pub fn setBold(self: *Module, ctx: *const Ctx, bold: bool) void {
        if (self.bold == bold) return;
        self.bold = bold;
        var w: i32 = 0;
        for (self.text.slice(), 0..) |cp, i| {
            const g = ctx.fonts.glyph(bold, cp);
            self.glyphs[i] = g;
            if (g) |gg| w += gg.advance.x;
        }
        self.content_w = w;
        self.content_dirty = true;
        self.retarget(ctx);
    }

    pub fn setAvailable(self: *Module, ctx: *const Ctx, avail: bool) void {
        self.available = avail;
        const vis = avail or !self.spec.hide_when_empty;
        if (vis != self.visible) {
            self.visible = vis;
            self.layout_dirty = true;
            self.content_dirty = true;
            self.width.snap(self.targetWidth());
        }
        _ = ctx;
    }

    pub fn targetWidth(self: *const Module) i32 {
        if (!self.visible) return 0;
        if (self.spec.kind == .workspaces) return workspaces.width(self);
        return self.content_w + 2 * @as(i32, self.px(self.style().padding));
    }

    fn retarget(self: *Module, ctx: *const Ctx) void {
        const tw = self.targetWidth();
        if (tw != self.width.to) {
            if (self.visible and self.width.to > 0) {
                _ = self.width.set(tw, ctx.now, ctx.tr(ctx.anim.width));
            } else {
                self.width.snap(tw);
            }
            self.layout_dirty = true;
        }
    }

    /// Kind code calls this when its width inputs change (workspaces).
    pub fn widthChanged(self: *Module, ctx: *const Ctx) void {
        self.retarget(ctx);
        self.content_dirty = true;
    }

    /// Foreground color (state colors: cpu warning, flash tone).
    pub fn setFg(self: *Module, ctx: *const Ctx, target: Argb, t: anim.Transition) void {
        if (self.fg.set(target, ctx.now, ctx.tr(t))) {
            // Spans that follow the foreground track it.
            for (0..self.text.span_count) |i| {
                if (self.text.spans[i] == null) _ = self.spans[i].set(target, ctx.now, ctx.tr(t));
            }
            if (!self.fg.active) self.content_dirty = true;
        }
    }

    /// Resting background (power profile, flash). Hover overrides it while hovered.
    pub fn setRestBg(self: *Module, ctx: *const Ctx, target: Argb, t: anim.Transition) void {
        self.rest_bg = target;
        if (!self.hovered) {
            if (self.bg.set(target, ctx.now, ctx.tr(t)) and !self.bg.active) self.content_dirty = true;
        }
    }

    pub fn setHover(self: *Module, ctx: *const Ctx, h: bool) void {
        if (!self.style().hover or !self.style().pill) return;
        if (self.hovered == h) return;
        self.hovered = h;
        const target = if (h) self.style().hover_bg else self.rest_bg;
        if (self.bg.set(target, ctx.now, ctx.tr(ctx.anim.hover)) and !self.bg.active) self.content_dirty = true;
    }

    /// Is any tween of this module running?
    pub fn animating(self: *const Module) bool {
        if (self.pulse_cycle > 0) return true;
        if (self.bg.active or self.fg.active or self.width.active) return true;
        for (self.spans[0..self.text.span_count]) |s| if (s.active) return true;
        if (self.spec.kind == .workspaces) return workspaces.animating(self);
        return false;
    }

    /// Advance all tweens to `now`; returns true if any is still running.
    pub fn step(self: *Module, now: u32) bool {
        var any = self.pulse_cycle > 0;
        any = self.bg.step(now) or any;
        any = self.fg.step(now) or any;
        any = self.width.step(now) or any;
        for (self.spans[0..self.text.span_count]) |*s| any = s.step(now) or any;
        if (self.spec.kind == .workspaces) any = workspaces.step(self, now) or any;
        return any;
    }

    pub fn widthNow(self: *const Module, now: u32) i32 {
        return self.width.value(now);
    }

    /// Draw the module into its rectangle (x, y, w, h) of a canvas. The rectangle is
    /// first cleared to the bar background so pill corners blend against it.
    pub fn draw(self: *Module, paint: *render.Paint, fonts: *const render.Fonts, cv: render.Canvas, x: i32, y: i32, w: i32, h: i32, bar_bg: Argb, now: u32) void {
        var bg_now = self.bg.value(now);
        var fg_now = self.fg.value(now);
        if (self.pulse_cycle > 0) {
            // Test-only continuous pulse: (1 - cos)/2 over the full cycle.
            const ph = @as(f32, @floatFromInt(now % self.pulse_cycle)) / @as(f32, @floatFromInt(self.pulse_cycle));
            const k: u16 = @intFromFloat((1.0 - @cos(ph * 2.0 * std.math.pi)) * 0.5 * 65535.0);
            bg_now = color.lerp(self.pulse_bg[0], self.pulse_bg[1], k);
            fg_now = color.lerp(self.pulse_fg[0], self.pulse_fg[1], k);
        }
        paint.rect(cv, x, y, w, h, bar_bg);
        if (self.style().pill) paint.roundRect(cv, x, y, w, h, self.px(self.style().radius), bg_now);
        if (self.spec.kind == .workspaces) {
            workspaces.draw(self, paint, fonts, cv, x, y, w, h, now);
            return;
        }
        const baseline = y + @divTrunc(h - (fonts.ascent + fonts.descent), 2) + fonts.ascent;
        var pen = x + @divTrunc(w - self.content_w, 2);
        for (self.text.slice(), 0..) |_, i| {
            const g = self.glyphs[i] orelse continue;
            const sp = self.text.span_of[i];
            const col = if (self.mono_text or self.text.spans[sp] == null) fg_now else self.spans[sp].value(now);
            paint.glyph(cv, g, pen, baseline, col);
            pen += g.advance.x;
        }
    }

    /// Upper bound of the content width (load time; sizes subsurface buffers).
    /// Sum of literal advances plus a per-placeholder worst case, maxed over formats.
    pub fn computeMaxWidth(self: *Module, fonts: *const render.Fonts) void {
        const pad = 2 * @as(i32, self.px(self.style().padding));
        const adv = @max(fonts.max_ascii_advance, 8);
        const kind = self.spec.kind;
        var est: i32 = 0;
        switch (self.spec.spec) {
            .workspaces => est = workspaces.maxWidth(self, fonts),
            inline else => |sp| {
                inline for (@typeInfo(@TypeOf(sp)).@"struct".field_names) |fname| {
                    const F = @TypeOf(@field(sp, fname));
                    if (F == format.Format) {
                        est = @max(est, self.formatMax(fonts, @field(sp, fname), kind, adv));
                    } else if (F == [4]format.Format) {
                        for (@field(sp, fname)) |f| est = @max(est, self.formatMax(fonts, f, kind, adv));
                    }
                }
            },
        }
        if (self.spec.max_length > 0) est = @min(est, @as(i32, self.spec.max_length) * adv * 2);
        self.max_w = est + pad;
    }

    fn formatMax(self: *const Module, fonts: *const render.Fonts, f: format.Format, kind: config.Kind, adv: i32) i32 {
        var w: i32 = 0;
        for (f.cps) |cp| {
            const a = if (fonts.glyph(true, cp)) |g| g.advance.x else adv;
            const b = if (fonts.glyph(false, cp)) |g| g.advance.x else adv;
            w += @max(a, b);
        }
        for (f.tokens) |t| switch (t) {
            .ph => |p| w += placeholderCells(kind, p.id, self.spec.max_length) * adv,
            else => {},
        };
        return w;
    }
};

/// Worst-case cells for a placeholder (icons count as 2 cells: Nerd Font glyphs are wide).
fn placeholderCells(kind: config.Kind, id: u8, max_length: u16) i32 {
    const name = config.placeholders(kind)[id];
    const eq = std.mem.eql;
    if (eq(u8, name, "icon")) return 2;
    if (eq(u8, name, "essid") or eq(u8, name, "name")) return if (max_length > 0) max_length else 32;
    if (eq(u8, name, "ipaddr")) return 39;
    if (eq(u8, name, "ifname")) return 15;
    if (eq(u8, name, "profile")) return 11;
    if (eq(u8, name, "year")) return 4;
    if (eq(u8, name, "read") or eq(u8, name, "write") or eq(u8, name, "latency")) return 4;
    if (eq(u8, name, "weekday") or eq(u8, name, "month")) return 3;
    return 3; // numbers: up to "100"
}


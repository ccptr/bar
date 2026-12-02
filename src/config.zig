//! Configuration: the ZON schema (whose defaults ARE the Ember theme), loading with
//! `std.zon.parse`, and resolution into a `Loaded` value with colors resolved, format
//! strings compiled and actions pre-split. Everything here happens at load time.
const std = @import("std");
const color = @import("color.zig");
const format = @import("format.zig");
const anim = @import("anim.zig");

const Argb = color.Argb;
const Transition = anim.Transition;

// =============================================================== schema (ZON)

pub const Action = union(enum) {
    none,
    /// Run a command (split on whitespace, quotes respected; no shell).
    spawn: []const u8,
    volume_step: i8,
    brightness_step: i8,
    toggle_mute,
    cycle_power_profile,
    /// Hyprland workspace selector: "3", "e+1", "e-1", "name:foo", ...
    workspace: []const u8,
    toggle_format,
};

/// Fields every module accepts. Merged into each module type with per-module defaults.
pub const Common = struct {
    /// Pill background / text color (palette name or #hex). null = `pill` defaults.
    bg: ?[]const u8 = null,
    fg: ?[]const u8 = null,
    hover_bg: ?[]const u8 = null,
    radius: ?u16 = null,
    height: ?u16 = null,
    padding: ?u16 = null,
    /// Draw a pill background (false: text sits on the bar, like the clock).
    pill: bool = true,
    bold: bool = false,
    /// Fade to hover_bg while the pointer is over the module.
    hover: bool = true,
    /// Maximum cells of output text (0 = unlimited); longer text ends in an ellipsis.
    max_length: u16 = 0,
    /// Hide the module when its source is unavailable or its text is empty.
    hide_when_empty: bool = true,
    on_click: Action = .none,
    on_click_right: Action = .none,
    on_click_middle: Action = .none,
    on_scroll_up: Action = .none,
    on_scroll_down: Action = .none,
};

/// Build a module config type: `Common` (with these defaults) + module-specific fields.
fn Mod(comptime Specific: type, comptime common: Common) type {
    const ci = @typeInfo(Common).@"struct";
    const si = @typeInfo(Specific).@"struct";
    const n = ci.field_names.len + si.field_names.len;
    comptime var names: [n][:0]const u8 = undefined;
    comptime var types: [n]type = undefined;
    comptime var attrs: [n]std.builtin.Type.Struct.FieldAttributes = undefined;
    inline for (ci.field_names, ci.field_types, 0..) |fname, ftype, i| {
        names[i] = fname;
        types[i] = ftype;
        const default: ftype = @field(common, fname);
        attrs[i] = .{ .default_value_ptr = @ptrCast(&default) };
    }
    inline for (si.field_names, si.field_types, si.field_attrs, 0..) |fname, ftype, fattr, i| {
        names[ci.field_names.len + i] = fname;
        types[ci.field_names.len + i] = ftype;
        attrs[ci.field_names.len + i] = fattr;
    }
    const final_names = names;
    const final_types = types;
    const final_attrs = attrs;
    return @Struct(.auto, null, &final_names, &final_types, &final_attrs);
}

pub const States = struct {
    warning: ?u8 = null,
    critical: ?u8 = null,
};

pub const NamedColor = struct { name: []const u8, value: []const u8 };

pub const Colors = struct {
    ink: []const u8 = "#14141b",
    base: []const u8 = "#1d1d27",
    raised: []const u8 = "#282836",
    line: []const u8 = "#2a2a3a",
    text: []const u8 = "#ddd8c4",
    subtle: []const u8 = "#8a8799",
    dim: []const u8 = "#4a4858",
    ember: []const u8 = "#e9a26b",
    gold: []const u8 = "#e7c787",
    rose: []const u8 = "#e5707e",
    sage: []const u8 = "#9fc27a",
    sky: []const u8 = "#82b8d0",
    lilac: []const u8 = "#a99ad6",
    /// Additional names: .{ .{ .name = "orange", .value = "#ffa500" } }
    extra: []const NamedColor = &.{},
};

pub const Bar = struct {
    position: enum { top, bottom } = .bottom,
    layer: enum { background, bottom, top, overlay } = .top,
    height: u16 = 28,
    /// Reserve space (exclusive zone = height) so windows don't overlap the bar.
    exclusive: bool = true,
    /// Output names to show the bar on; empty = all outputs.
    outputs: []const []const u8 = &.{},
    margin: struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 } = .{},
    background: []const u8 = "ink",
    /// Border on the edge facing the windows (bottom for a top bar).
    border: struct { width: u16 = 1, color: []const u8 = "line" } = .{},
    /// Space between the screen edges and the first/last module.
    edge_padding: u16 = 6,
    namespace: []const u8 = "bar",
};

pub const Font = struct {
    /// fontconfig pattern for fcft.
    regular: []const u8 = "FantasqueSansM Nerd Font Propo:pixelsize=14",
    bold: []const u8 = "FantasqueSansM Nerd Font Propo:pixelsize=14:weight=bold",
    fallbacks: []const []const u8 = &.{},
};

pub const Pill = struct {
    radius: u16 = 8,
    height: u16 = 22,
    padding: u16 = 10,
    gap: u16 = 4,
    /// Distance from the bar's outer edge to the pill (top margin for a top bar).
    margin: u16 = 3,
    bg: []const u8 = "base",
    fg: []const u8 = "text",
    hover_bg: []const u8 = "raised",
};

pub const Layout = struct {
    left: []const []const u8 = &.{ "workspaces", "submap" },
    center: []const []const u8 = &.{"clock"},
    right: []const []const u8 = &.{ "network#vpn", "network", "volume", "backlight", "power_profile", "cpu", "memory", "disk", "battery" },
};

pub const Animation = struct {
    mode: enum { smooth, instant } = .smooth,
    /// Frame-rate cap while animating. 0 = no cap: render on every frame callback, at the
    /// display's refresh rate. A value above the refresh rate behaves the same as 0.
    fps: u32 = 0,
    /// Give each pill its own desync subsurface. Off by default: on Hyprland 0.57 one
    /// surface with tight damage measured cheaper (see README, "Measurements").
    subsurfaces: bool = false,
    workspace_slide: Transition = .{ .ms = 160, .easing = .ease_out },
    dot_color: Transition = .{ .ms = 120, .easing = .ease_out },
    hover: Transition = .{ .ms = 100, .easing = .ease_out },
    state_color: Transition = .{ .ms = 200, .easing = .ease_in_out },
    width: Transition = .{ .ms = 120, .easing = .ease_out },
    /// Easing of the flash fades; ms caps the fade length (0 = hard flips).
    flash_edge: Transition = .{ .ms = 180, .easing = .ease_in_out },
};

pub const Workspaces = Mod(struct {
    /// Workspaces 1..N are always shown.
    persistent: u8 = 5,
    show_special: bool = false,
    /// Swap the scroll actions' directions.
    reverse_scroll: bool = false,
    icon_active: []const u8 = "\u{f111}",
    icon_occupied: []const u8 = "\u{f111}",
    icon_empty: []const u8 = "\u{f10c}",
    icon_urgent: []const u8 = "\u{f111}",
    color_active: []const u8 = "ember",
    color_occupied: []const u8 = "subtle",
    color_empty: []const u8 = "dim",
    color_urgent: []const u8 = "rose",
    color_hover: []const u8 = "text",
    /// Horizontal padding around each dot.
    dot_padding: u16 = 6,
    hover_radius: u16 = 6,
}, .{ .padding = 4, .on_scroll_up = .{ .workspace = "e-1" }, .on_scroll_down = .{ .workspace = "e+1" } });

pub const Submap = Mod(struct {
    format: []const u8 = "\u{f030c}  {name}",
}, .{ .bg = "ember", .fg = "ink", .bold = true, .hover = false });

pub const Clock = Mod(struct {
    /// Placeholders: weekday, day, month, mon (01-12), year, hour, minute.
    format: []const u8 = "{weekday} {day} {month}   {hour}:{minute}",
    format_alt: []const u8 = "{year}-{mon}-{day}   {hour}:{minute}",
}, .{ .pill = false, .bold = true, .hover = false, .padding = 12, .on_click = .toggle_format });

pub const Network = Mod(struct {
    /// Interface to watch; null = the interface holding the default route.
    interface: ?[]const u8 = null,
    /// Placeholders: icon, essid, ifname, signal, ipaddr.
    format_wifi: []const u8 = "{icon:sky}  {essid}",
    format_ethernet: []const u8 = "{icon:sky}  wired",
    format_linked: []const u8 = "{icon:gold}  no ip",
    format_disconnected: []const u8 = "{icon:rose}  offline",
    icons_wifi: []const []const u8 = &.{ "\u{f091f}", "\u{f0922}", "\u{f0925}", "\u{f0928}" },
    icon_ethernet: []const u8 = "\u{f0200}",
    icon_linked: []const u8 = "\u{f0200}",
    icon_disconnected: []const u8 = "\u{f092e}",
    /// Seconds between Wi-Fi signal refreshes (only while on Wi-Fi).
    interval: u32 = 30,
}, .{ .max_length = 22, .on_click = .{ .spawn = "footclient -e nmtui" } });

pub const vpn_default: Network = .{
    .interface = "wg0-mullvad",
    .padding = 9,
    .format_wifi = "{icon:sage}",
    .format_ethernet = "{icon:sage}",
    .format_linked = "{icon:gold}",
    .format_disconnected = "{icon:rose}",
    .icons_wifi = &.{"\u{f033e}"},
    .icon_ethernet = "\u{f033e}",
    .icon_linked = "\u{f033e}",
    .icon_disconnected = "\u{f0fc6}",
    .interval = 0,
    .max_length = 0,
    .hide_when_empty = false,
    .on_click = .{ .spawn = "mullvad reconnect" },
};

pub const Volume = Mod(struct {
    /// Placeholders: icon, volume.
    format: []const u8 = "{icon:lilac}  {volume}%",
    format_muted: []const u8 = "{icon:dim}  muted",
    icons: []const []const u8 = &.{ "\u{f057f}", "\u{f0580}", "\u{f057e}" },
    icon_muted: []const u8 = "\u{f075f}",
    max_volume: u8 = 100,
}, .{
    .on_click = .{ .spawn = "pavucontrol" },
    .on_click_right = .toggle_mute,
    .on_scroll_up = .{ .volume_step = 1 },
    .on_scroll_down = .{ .volume_step = -1 },
});

pub const Backlight = Mod(struct {
    device: []const u8 = "intel_backlight",
    /// Placeholders: icon, percent.
    format: []const u8 = "{icon:gold}  {percent}%",
    icons: []const []const u8 = &.{ "\u{f00de}", "\u{f00df}", "\u{f00e0}" },
}, .{
    .on_scroll_up = .{ .brightness_step = 1 },
    .on_scroll_down = .{ .brightness_step = -1 },
});

pub const PowerProfile = Mod(struct {
    /// Placeholders: icon, profile.
    format: []const u8 = "{icon:ember}",
    icon_performance: []const u8 = "\u{f140b}",
    icon_balanced: []const u8 = "\u{f0f85}",
    icon_power_saver: []const u8 = "\u{f032a}",
    /// Pill background while in performance mode.
    bg_performance: []const u8 = "raised",
}, .{ .padding = 9, .on_click = .cycle_power_profile });

pub const Cpu = Mod(struct {
    /// Placeholders: icon, usage.
    format: []const u8 = "{icon:sky}  {usage}%",
    icon: []const u8 = "\u{f035b}",
    /// Seconds between /proc/stat reads.
    interval: u32 = 10,
    states: States = .{ .warning = 70, .critical = 90 },
    color_warning: []const u8 = "gold",
    color_critical: []const u8 = "rose",
}, .{ .on_click = .{ .spawn = "footclient -e btop" } });

pub const Memory = Mod(struct {
    /// Placeholders: icon, percentage.
    format: []const u8 = "{icon:lilac}  {percentage}%",
    icon: []const u8 = "\u{f061a}",
    /// Seconds between /proc/meminfo reads.
    interval: u32 = 30,
    states: States = .{ .warning = 75, .critical = 90 },
    color_warning: []const u8 = "gold",
    color_critical: []const u8 = "rose",
}, .{ .on_click = .{ .spawn = "footclient -e btop" } });

pub const Disk = Mod(struct {
    /// Block device name ("nvme0n1", "sda", "dm-0", a partition like "sda2"); null =
    /// the physical disk under "/" (partitions and dm-crypt/LVM followed down).
    device: ?[]const u8 = null,
    /// Placeholders: icon, usage (% of time busy), read, write (bytes/s, e.g. "12M"),
    /// latency (average ms per read/write).
    format: []const u8 = "{icon:sage}  {usage}%",
    /// Shown while the pointer is over the module.
    format_hover: []const u8 = "{icon:sage}  {usage}%  r {read}/s  w {write}/s  {latency} ms",
    icon: []const u8 = "\u{f02ca}",
    /// Seconds between stat reads (values are averages over this window).
    interval: u32 = 10,
    /// Seconds between reads while hovered (0 = keep `interval`).
    interval_hover: u32 = 2,
    states: States = .{ .warning = 70, .critical = 90 },
    color_warning: []const u8 = "gold",
    color_critical: []const u8 = "rose",
}, .{ .on_click = .{ .spawn = "footclient -e btop" } });

pub const FlashTierCfg = struct {
    /// Applies when capacity <= below (the tightest matching tier wins).
    below: u8,
    tone: []const u8,
    /// One full on/off cycle.
    cycle_ms: u32,
    /// Icon override; null = the level icon.
    icon: ?[]const u8 = null,
};

pub const Battery = Mod(struct {
    bat: []const u8 = "BAT0",
    adapter: []const u8 = "AC",
    /// Seconds between battery reads. Each uncached read makes ACPI query the battery
    /// firmware (~10 ms CPU, ~250 ms wait), so keep this long; uevents cover changes.
    interval: u32 = 60,
    /// Placeholders: icon, capacity.
    format: []const u8 = "{icon:sage}  {capacity}%",
    format_charging: []const u8 = "{icon:sage}  {capacity}%",
    format_plugged: []const u8 = "{icon:sage}  {capacity}%",
    format_full: []const u8 = "{icon:sage}  full",
    icons: []const []const u8 = &.{ "\u{f007a}", "\u{f007c}", "\u{f007e}", "\u{f0080}", "\u{f0079}" },
    icon_charging: []const u8 = "\u{f0084}",
    icon_plugged: []const u8 = "\u{f06a5}",
    icon_full: []const u8 = "\u{f0079}",
    flash: struct {
        enabled: bool = true,
        /// Also flash while charging / plugged in.
        ignore_charging: bool = false,
        /// Flash when the adapter is online but the battery still reports discharging
        /// (status lag after plugging in, or a charger too weak for the load).
        discharging_on_ac: bool = true,
        /// Fade length at each flip, as a fraction of half a cycle...
        fade_fraction: f32 = 0.25,
        /// ...capped at this many ms.
        fade_max_ms: u32 = 180,
        tiers: []const FlashTierCfg = &.{
            .{ .below = 25, .tone = "gold", .cycle_ms = 3000 },
            .{ .below = 20, .tone = "gold", .cycle_ms = 2000 },
            .{ .below = 15, .tone = "rose", .cycle_ms = 1200 },
            .{ .below = 10, .tone = "rose", .cycle_ms = 700, .icon = "\u{f0083}" },
            .{ .below = 5, .tone = "rose", .cycle_ms = 400, .icon = "\u{f0083}" },
        },
    } = .{},
}, .{});

/// An extra named module instance ("cpu#fast"). The kind comes from the part before '#';
/// set the matching field to configure it.
pub const Instance = struct {
    name: []const u8,
    workspaces: ?Workspaces = null,
    submap: ?Submap = null,
    clock: ?Clock = null,
    network: ?Network = null,
    volume: ?Volume = null,
    backlight: ?Backlight = null,
    power_profile: ?PowerProfile = null,
    cpu: ?Cpu = null,
    memory: ?Memory = null,
    disk: ?Disk = null,
    battery: ?Battery = null,
};

pub const Config = struct {
    bar: Bar = .{},
    font: Font = .{},
    colors: Colors = .{},
    pill: Pill = .{},
    layout: Layout = .{},
    animation: Animation = .{},
    workspaces: Workspaces = .{},
    submap: Submap = .{},
    clock: Clock = .{},
    @"network#vpn": Network = vpn_default,
    network: Network = .{},
    volume: Volume = .{},
    backlight: Backlight = .{},
    power_profile: PowerProfile = .{},
    cpu: Cpu = .{},
    memory: Memory = .{},
    disk: Disk = .{},
    battery: Battery = .{},
    instances: []const Instance = &.{},
    /// Watch the config directory (one inotify watch) and reload on change.
    watch: bool = false,
    /// Apply this file on top of the global config (/etc/xdg/bar/config.zon or
    /// $XDG_CONFIG_DIRS) instead of replacing it. Lists are replaced, not appended.
    /// Ignored in the global file itself.
    merge_global: bool = false,
};

// =============================================================== resolved form

/// Layout arrays and scheduler job slots are fixed-size; the last slots are reserved.
pub const max_modules = 48;

pub const Kind = enum { workspaces, submap, clock, network, volume, backlight, power_profile, cpu, memory, disk, battery };

pub fn placeholders(kind: Kind) []const []const u8 {
    return switch (kind) {
        .workspaces => &.{},
        .submap => &.{"name"},
        .clock => &.{ "weekday", "day", "month", "mon", "year", "hour", "minute" },
        .network => &.{ "icon", "essid", "ifname", "signal", "ipaddr" },
        .volume => &.{ "icon", "volume" },
        .backlight => &.{ "icon", "percent" },
        .power_profile => &.{ "icon", "profile" },
        .cpu => &.{ "icon", "usage" },
        .memory => &.{ "icon", "percentage" },
        .disk => &.{ "icon", "usage", "read", "write", "latency" },
        .battery => &.{ "icon", "capacity" },
    };
}

pub const Side = enum { left, center, right };

pub const ResolvedAction = union(enum) {
    none,
    spawn: [:null]const ?[*:0]const u8,
    volume_step: i8,
    brightness_step: i8,
    toggle_mute,
    cycle_power_profile,
    workspace: []const u8,
    toggle_format,
};

pub const Style = struct {
    bg: Argb,
    fg: Argb,
    hover_bg: Argb,
    radius: u16,
    height: u16,
    padding: u16,
    pill: bool,
    bold: bool,
    hover: bool,
};

pub const StatSpec = struct { format: format.Format, icon: u21, interval: u32, warning: ?u8, critical: ?u8, color_warning: Argb, color_critical: Argb };

pub const Spec = union(Kind) {
    workspaces: struct {
        persistent: u8,
        show_special: bool,
        icons: [4]u21, // active, occupied, empty, urgent
        colors: [4]Argb,
        color_hover: Argb,
        dot_padding: u16,
        hover_radius: u16,
    },
    submap: struct { format: format.Format },
    clock: struct { format: format.Format, format_alt: format.Format },
    network: struct {
        interface: ?[]const u8,
        formats: [4]format.Format, // wifi, ethernet, linked, disconnected
        icons_wifi: []const u21,
        icons: [3]u21, // ethernet, linked, disconnected
        interval: u32,
    },
    volume: struct { format: format.Format, format_muted: format.Format, icons: []const u21, icon_muted: u21, max_volume: u8 },
    backlight: struct { device: []const u8, format: format.Format, icons: []const u21 },
    power_profile: struct { format: format.Format, icons: [3]u21, bg_performance: Argb },
    cpu: StatSpec,
    memory: StatSpec,
    disk: struct {
        device: ?[]const u8,
        format: format.Format,
        format_hover: format.Format,
        icon: u21,
        interval: u32,
        interval_hover: u32,
        warning: ?u8,
        critical: ?u8,
        color_warning: Argb,
        color_critical: Argb,
    },
    battery: struct {
        bat: []const u8,
        adapter: []const u8,
        interval: u32,
        formats: [4]format.Format, // discharging, charging, plugged, full
        icons: []const u21,
        icon_charging: u21,
        icon_plugged: u21,
        icon_full: u21,
        flash_enabled: bool,
        ignore_charging: bool,
        discharging_on_ac: bool,
        fade_permille: u32,
        fade_max_ms: u32,
        tiers: []const anim.FlashTier,
        /// Text color of the flash "on" phase (palette ink).
        ink: Argb,
    },
};

pub const ModuleSpec = struct {
    name: []const u8,
    kind: Kind,
    side: Side,
    style: Style,
    max_length: u16,
    hide_when_empty: bool,
    /// click, right, middle, scroll up, scroll down
    actions: [5]ResolvedAction,
    spec: Spec,
};

pub const Palette = struct {
    names: []const []const u8,
    values: []const Argb,

    pub fn get(self: *const Palette, name: []const u8) ?Argb {
        for (self.names, self.values) |n, v| if (std.mem.eql(u8, n, name)) return v;
        return null;
    }

    fn resolveErased(ctx: *const anyopaque, name: []const u8) ?Argb {
        const self: *const Palette = @ptrCast(@alignCast(ctx));
        return self.get(name);
    }

    pub fn resolver(self: *const Palette) format.ColorResolver {
        return .{ .ctx = self, .resolveFn = resolveErased };
    }

    pub fn resolve(self: *const Palette, s: []const u8) ?Argb {
        return self.resolver().resolve(s);
    }
};

pub const Loaded = struct {
    raw: Config,
    palette: Palette,
    bar_bg: Argb,
    border_color: Argb,
    modules: []const ModuleSpec,
    /// Every codepoint the bar can show from config (formats, icons, labels).
    glyphs: []const u21,
    font_regular: [:0]const u8,
    font_bold: [:0]const u8,
    font_fallbacks: []const [:0]const u8,
    /// Total vertical layout: y of pills inside the bar.
    pill_y: u16,
    warnings: []const []const u8,
    /// The global config this file was merged onto (`.merge_global = true`), if any.
    merged_onto: ?[]const u8 = null,
};

pub const LoadError = error{ ParseZon, Invalid, OutOfMemory };

pub const Diag = struct {
    buf: [512]u8 = undefined,
    msg: []const u8 = "",

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        self.msg = std.fmt.bufPrint(&self.buf, fmt, args) catch self.buf[0..];
    }
};

/// Parse ZON source into a Config (defaults filled in). `path` is used in messages.
///
/// The root struct is walked by hand and each top-level field is parsed with
/// `std.zon.parse.updateFromZoir`, starting from that field's built-in default. This keeps
/// per-field defaults (e.g. `network#vpn`) when a file overrides only part of a section,
/// and keeps each std.zon instantiation small enough for its comptime branch quota.
pub fn parse(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, diag: *Diag) LoadError!Config {
    return parseOnto(gpa, arena, path, source, .{}, diag);
}

/// Like `parse`, but fields the file does not set keep their value in `base`.
pub fn parseOnto(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, base: Config, diag: *Diag) LoadError!Config {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(gpa);

    var p: ZonParser = .{ .arena = arena, .ast = &ast, .zoir = &zoir, .path = path, .diag = diag };
    var cfg: Config = base;

    if (zoir.hasCompileErrors()) {
        // Let std format the syntax error.
        var dummy: struct {} = .{};
        try p.update(@TypeOf(dummy), &dummy, .root, true);
        diag.set("{s}: invalid ZON", .{path});
        return error.ParseZon;
    }

    const fields = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |f| f,
        .empty_literal => return cfg,
        else => {
            diag.set("{s}:1:1: expected a struct literal '.{{ ... }}'", .{path});
            return error.ParseZon;
        },
    };

    for (0..fields.names.len) |i| {
        const name = fields.names[i].get(&zoir);
        const val = fields.vals.at(@intCast(i));
        var matched = false;
        inline for (@typeInfo(Config).@"struct".field_names) |fname| {
            if (std.mem.eql(u8, name, fname)) {
                matched = true;
                if (comptime std.mem.eql(u8, fname, "instances")) {
                    cfg.instances = try p.instances(&cfg, val);
                } else {
                    try p.update(@TypeOf(@field(cfg, fname)), &@field(cfg, fname), val, false);
                }
            }
        }
        if (!matched) {
            p.failAt(val, 2, "unknown field '{s}'", .{name});
            return error.ParseZon;
        }
    }
    return cfg;
}

const ZonParser = struct {
    arena: std.mem.Allocator,
    ast: *const std.zig.Ast,
    zoir: *const std.zig.Zoir,
    path: []const u8,
    diag: *Diag,

    fn update(self: *ZonParser, comptime T: type, value: *T, node: std.zig.Zoir.Node.Index, ignore_unknown: bool) LoadError!void {
        var zd: std.zon.parse.Diagnostics = undefined;
        std.zon.parse.updateFromZoir(T, value, .{
            .arena = self.arena,
            .ast = self.ast,
            .zoir = self.zoir,
            .node = node,
            .diagnostics = &zd,
            .ignore_unknown_fields = ignore_unknown,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                self.report(&zd);
                return error.ParseZon;
            },
        };
    }

    fn report(self: *ZonParser, zd: *const std.zon.parse.Diagnostics) void {
        if (zd.errors.len == 0) {
            self.diag.set("{s}: invalid config", .{self.path});
            return;
        }
        const first = zd.errors[0];
        var msg = first.msg;
        var tmp: [200]u8 = undefined;
        if (std.mem.startsWith(u8, msg, "unexpected field")) {
            msg = std.fmt.bufPrint(&tmp, "unknown field{s}", .{msg["unexpected field".len..]}) catch msg;
        }
        self.diag.set("{s}:{d}:{d}: {s}", .{ self.path, first.loc.line + 1, first.loc.column + 1, msg });
    }

    /// Error at a value node; `back` tokens before it (2 = the field name of `.name = value`).
    fn failAt(self: *ZonParser, node: std.zig.Zoir.Node.Index, back: u32, comptime fmt: []const u8, args: anytype) void {
        const ast_node = node.getAstNode(self.zoir);
        const tok = self.ast.firstToken(ast_node) -| back;
        const loc = self.ast.tokenLocation(0, tok);
        var mbuf: [300]u8 = undefined;
        const m = std.fmt.bufPrint(&mbuf, fmt, args) catch "invalid value";
        self.diag.set("{s}:{d}:{d}: {s}", .{ self.path, loc.line + 1, loc.column + 1, m });
    }

    fn instances(self: *ZonParser, cfg: *const Config, node: std.zig.Zoir.Node.Index) LoadError![]const Instance {
        const elems = switch (node.get(self.zoir)) {
            .array_literal => |r| r,
            .empty_literal => return &.{},
            else => {
                self.failAt(node, 0, "instances must be a list: .{{ .{{ .name = \"cpu#2\", .cpu = .{{}} }} }}", .{});
                return error.ParseZon;
            },
        };
        const out = try self.arena.alloc(Instance, elems.len);
        for (out, 0..) |*inst, ei| {
            const el = elems.at(@intCast(ei));
            inst.* = .{ .name = "" };
            const fl = switch (el.get(self.zoir)) {
                .struct_literal => |f| f,
                else => {
                    self.failAt(el, 0, "each instance must be .{{ .name = \"kind#name\", .kind = .{{ ... }} }}", .{});
                    return error.ParseZon;
                },
            };
            // Name first (the kind's base defaults depend on it).
            var have_name = false;
            for (0..fl.names.len) |i| {
                if (std.mem.eql(u8, fl.names[i].get(self.zoir), "name")) {
                    try self.update([]const u8, &inst.name, fl.vals.at(@intCast(i)), false);
                    have_name = true;
                }
            }
            if (!have_name) {
                self.failAt(el, 0, "instance is missing .name", .{});
                return error.ParseZon;
            }
            for (0..fl.names.len) |i| {
                const fname = fl.names[i].get(self.zoir);
                const val = fl.vals.at(@intCast(i));
                if (std.mem.eql(u8, fname, "name")) continue;
                var matched = false;
                inline for (@typeInfo(Instance).@"struct".field_names) |kname| {
                    if (comptime std.mem.eql(u8, kname, "name")) continue;
                    if (std.mem.eql(u8, fname, kname)) {
                        matched = true;
                        const T = @typeInfo(@FieldType(Instance, kname)).optional.child;
                        var v: T = if (comptime T == Network)
                            (if (std.mem.eql(u8, inst.name, "network#vpn")) cfg.@"network#vpn" else T{})
                        else
                            T{};
                        try self.update(T, &v, val, false);
                        @field(inst.*, kname) = v;
                    }
                }
                if (!matched) {
                    self.failAt(val, 2, "unknown field '{s}'", .{fname});
                    return error.ParseZon;
                }
            }
        }
        return out;
    }
};

/// Where resolved values came from: the file being loaded and, when it is merged onto
/// the global config, that file too. Semantic errors point at whichever contains the value.
pub const Origin = struct {
    path: []const u8,
    source: []const u8,
    base_path: []const u8 = "",
    base_source: []const u8 = "",

    const Where = struct { path: []const u8, line: usize, col: usize };

    fn find(self: Origin, needle: []const u8) Where {
        const own = locate(self.source, needle);
        if (own.line > 0 or self.base_source.len == 0) return .{ .path = self.path, .line = own.line, .col = own.col };
        const b = locate(self.base_source, needle);
        if (b.line > 0) return .{ .path = self.base_path, .line = b.line, .col = b.col };
        return .{ .path = self.path, .line = 0, .col = 0 };
    }

    /// "path:line:col: msg", or "path: msg" when the value is not found in either file.
    fn set(self: Origin, diag: *Diag, needle: []const u8, msg: []const u8) void {
        const w = self.find(needle);
        if (w.line > 0)
            diag.set("{s}:{d}:{d}: {s}", .{ w.path, w.line, w.col, msg })
        else
            diag.set("{s}: {s}", .{ w.path, msg });
    }
};

/// Find "needle" (quoted) in the source to give semantic errors a line:column.
fn locate(source: []const u8, needle: []const u8) struct { line: usize, col: usize } {
    var q_buf: [128]u8 = undefined;
    const quoted = std.fmt.bufPrint(&q_buf, "\"{s}\"", .{needle}) catch needle;
    const idx = std.mem.indexOf(u8, source, quoted) orelse return .{ .line = 0, .col = 0 };
    var line: usize = 1;
    var col: usize = 1;
    for (source[0..idx]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}

const Resolver = struct {
    arena: std.mem.Allocator,
    origin: Origin,
    diag: *Diag,
    palette: *const Palette,
    glyphs: std.ArrayList(u21) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,

    fn fail(self: *Resolver, needle: []const u8, comptime fmt: []const u8, args: anytype) LoadError {
        var mbuf: [400]u8 = undefined;
        const m = std.fmt.bufPrint(&mbuf, fmt, args) catch "invalid value";
        self.origin.set(self.diag, needle, m);
        return error.Invalid;
    }

    fn col(self: *Resolver, s: []const u8, what: []const u8) LoadError!Argb {
        return self.palette.resolve(s) orelse self.fail(s, "unknown color '{s}' for {s} (use a palette name or #rrggbb[aa])", .{ s, what });
    }

    fn fmtc(self: *Resolver, src: []const u8, kind: Kind, what: []const u8) LoadError!format.Format {
        var d: format.Diag = .{};
        const f = format.compile(self.arena, src, placeholders(kind), self.palette.resolver(), &d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(src, "{s}: {s}", .{ what, d.msg }),
        };
        try self.glyphs.appendSlice(self.arena, f.cps);
        return f;
    }

    fn icon(self: *Resolver, s: []const u8, what: []const u8) LoadError!u21 {
        const cp = format.decodeOne(s) catch return self.fail(s, "{s}: icon must be one character", .{what});
        try self.glyphs.append(self.arena, cp);
        return cp;
    }

    fn icons(self: *Resolver, list: []const []const u8, what: []const u8) LoadError![]const u21 {
        if (list.len == 0) return self.fail(what, "{s}: icon list is empty", .{what});
        const out = try self.arena.alloc(u21, list.len);
        for (list, out) |s, *o| o.* = try self.icon(s, what);
        return out;
    }

    fn action(self: *Resolver, a: Action, what: []const u8) LoadError!ResolvedAction {
        return switch (a) {
            .none => .none,
            .spawn => |cmd| .{ .spawn = try self.splitArgv(cmd, what) },
            .volume_step => |v| .{ .volume_step = v },
            .brightness_step => |v| .{ .brightness_step = v },
            .toggle_mute => .toggle_mute,
            .cycle_power_profile => .cycle_power_profile,
            .workspace => |w| blk: {
                if (w.len == 0 or std.mem.indexOfAny(u8, w, "\"\\\n") != null)
                    return self.fail(w, "{s}: invalid workspace selector '{s}'", .{ what, w });
                break :blk .{ .workspace = w };
            },
            .toggle_format => .toggle_format,
        };
    }

    fn splitArgv(self: *Resolver, cmd: []const u8, what: []const u8) LoadError![:null]const ?[*:0]const u8 {
        var args: std.ArrayList(?[*:0]const u8) = .empty;
        var cur: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        var in_arg = false;
        for (cmd) |ch| {
            if (quote != 0) {
                if (ch == quote) quote = 0 else try cur.append(self.arena, ch);
                continue;
            }
            switch (ch) {
                '"', '\'' => {
                    quote = ch;
                    in_arg = true;
                },
                ' ', '\t' => if (in_arg) {
                    try args.append(self.arena, (try self.arena.dupeSentinel(u8, cur.items, 0)).ptr);
                    cur.clearRetainingCapacity();
                    in_arg = false;
                },
                else => {
                    try cur.append(self.arena, ch);
                    in_arg = true;
                },
            }
        }
        if (quote != 0) return self.fail(cmd, "{s}: unterminated quote in command", .{what});
        if (in_arg) try args.append(self.arena, (try self.arena.dupeSentinel(u8, cur.items, 0)).ptr);
        if (args.items.len == 0) return self.fail(cmd, "{s}: empty command", .{what});
        return args.toOwnedSliceSentinel(self.arena, null);
    }

    fn style(self: *Resolver, cfg: *const Config, m: anytype) LoadError!Style {
        return .{
            .bg = try self.col(m.bg orelse cfg.pill.bg, "bg"),
            .fg = try self.col(m.fg orelse cfg.pill.fg, "fg"),
            .hover_bg = try self.col(m.hover_bg orelse cfg.pill.hover_bg, "hover_bg"),
            .radius = m.radius orelse cfg.pill.radius,
            .height = m.height orelse cfg.pill.height,
            .padding = m.padding orelse cfg.pill.padding,
            .pill = m.pill,
            .bold = m.bold,
            .hover = m.hover,
        };
    }

    fn actions(self: *Resolver, m: anytype, swap_scroll: bool) LoadError![5]ResolvedAction {
        const up = if (swap_scroll) m.on_scroll_down else m.on_scroll_up;
        const down = if (swap_scroll) m.on_scroll_up else m.on_scroll_down;
        return .{
            try self.action(m.on_click, "on_click"),
            try self.action(m.on_click_right, "on_click_right"),
            try self.action(m.on_click_middle, "on_click_middle"),
            try self.action(up, "on_scroll_up"),
            try self.action(down, "on_scroll_down"),
        };
    }

    fn states(self: *Resolver, s: States, name: []const u8) LoadError!void {
        if (s.warning) |w| if (w > 100) return self.fail(name, "{s}: states.warning must be 0..100", .{name});
        if (s.critical) |c| if (c > 100) return self.fail(name, "{s}: states.critical must be 0..100", .{name});
    }

    fn module(self: *Resolver, cfg: *const Config, name: []const u8, side: Side) LoadError!ModuleSpec {
        const hash = std.mem.indexOfScalar(u8, name, '#');
        const kind_str = if (hash) |h| name[0..h] else name;
        const kind = std.meta.stringToEnum(Kind, kind_str) orelse
            return self.fail(name, "unknown module '{s}' in layout (known: workspaces, submap, clock, network, volume, backlight, power_profile, cpu, memory, disk, battery)", .{name});

        // Find the config: a top-level field with this exact name, else an instance.
        var inst: ?*const Instance = null;
        for (cfg.instances) |*i| if (std.mem.eql(u8, i.name, name)) {
            inst = i;
        };

        switch (kind) {
            inline else => |k| {
                const field = @tagName(k);
                const T = @TypeOf(@field(cfg.*, field));
                const base: T = blk: {
                    if (comptime T == Network) {
                        if (std.mem.eql(u8, name, "network#vpn")) break :blk cfg.@"network#vpn";
                    }
                    if (hash == null) break :blk @field(cfg.*, field);
                    break :blk T{};
                };
                const m: T = if (inst) |i| (@field(i.*, field) orelse base) else base;
                return self.buildModule(cfg, name, side, k, &m);
            },
        }
    }

    fn buildModule(self: *Resolver, cfg: *const Config, name: []const u8, side: Side, comptime k: Kind, m: anytype) LoadError!ModuleSpec {
        var swap = false;
        const spec: Spec = switch (k) {
            .workspaces => blk: {
                swap = m.reverse_scroll;
                break :blk .{ .workspaces = .{
                    .persistent = m.persistent,
                    .show_special = m.show_special,
                    .icons = .{ try self.icon(m.icon_active, "icon_active"), try self.icon(m.icon_occupied, "icon_occupied"), try self.icon(m.icon_empty, "icon_empty"), try self.icon(m.icon_urgent, "icon_urgent") },
                    .colors = .{ try self.col(m.color_active, "color_active"), try self.col(m.color_occupied, "color_occupied"), try self.col(m.color_empty, "color_empty"), try self.col(m.color_urgent, "color_urgent") },
                    .color_hover = try self.col(m.color_hover, "color_hover"),
                    .dot_padding = m.dot_padding,
                    .hover_radius = m.hover_radius,
                } };
            },
            .submap => .{ .submap = .{ .format = try self.fmtc(m.format, k, "format") } },
            .clock => .{ .clock = .{ .format = try self.fmtc(m.format, k, "format"), .format_alt = try self.fmtc(m.format_alt, k, "format_alt") } },
            .network => .{ .network = .{
                .interface = m.interface,
                .formats = .{ try self.fmtc(m.format_wifi, k, "format_wifi"), try self.fmtc(m.format_ethernet, k, "format_ethernet"), try self.fmtc(m.format_linked, k, "format_linked"), try self.fmtc(m.format_disconnected, k, "format_disconnected") },
                .icons_wifi = try self.icons(m.icons_wifi, "icons_wifi"),
                .icons = .{ try self.icon(m.icon_ethernet, "icon_ethernet"), try self.icon(m.icon_linked, "icon_linked"), try self.icon(m.icon_disconnected, "icon_disconnected") },
                .interval = m.interval,
            } },
            .volume => .{ .volume = .{
                .format = try self.fmtc(m.format, k, "format"),
                .format_muted = try self.fmtc(m.format_muted, k, "format_muted"),
                .icons = try self.icons(m.icons, "icons"),
                .icon_muted = try self.icon(m.icon_muted, "icon_muted"),
                .max_volume = if (m.max_volume == 0 or m.max_volume > 150) return self.fail(name, "volume.max_volume must be 1..150", .{}) else m.max_volume,
            } },
            .backlight => .{ .backlight = .{
                .device = m.device,
                .format = try self.fmtc(m.format, k, "format"),
                .icons = try self.icons(m.icons, "icons"),
            } },
            .power_profile => .{ .power_profile = .{
                .format = try self.fmtc(m.format, k, "format"),
                .icons = .{ try self.icon(m.icon_performance, "icon_performance"), try self.icon(m.icon_balanced, "icon_balanced"), try self.icon(m.icon_power_saver, "icon_power_saver") },
                .bg_performance = try self.col(m.bg_performance, "bg_performance"),
            } },
            .cpu, .memory => blk: {
                try self.states(m.states, name);
                if (m.interval == 0) return self.fail(name, "{s}: interval must be > 0", .{name});
                const v: StatSpec = .{
                    .format = try self.fmtc(m.format, k, "format"),
                    .icon = try self.icon(m.icon, "icon"),
                    .interval = m.interval,
                    .warning = m.states.warning,
                    .critical = m.states.critical,
                    .color_warning = try self.col(m.color_warning, "color_warning"),
                    .color_critical = try self.col(m.color_critical, "color_critical"),
                };
                break :blk if (k == .cpu) .{ .cpu = v } else .{ .memory = v };
            },
            .disk => blk: {
                try self.states(m.states, name);
                if (m.interval == 0) return self.fail(name, "{s}: interval must be > 0", .{name});
                const dev: ?[]const u8 = if (m.device) |d| (if (std.mem.startsWith(u8, d, "/dev/")) d[5..] else d) else null;
                if (dev) |d| if (d.len == 0 or d.len > 63 or std.mem.indexOfScalar(u8, d, '/') != null)
                    return self.fail(m.device.?, "{s}: device must be a block device name like \"nvme0n1\"", .{name});
                break :blk .{ .disk = .{
                    .device = dev,
                    .format = try self.fmtc(m.format, k, "format"),
                    .format_hover = try self.fmtc(m.format_hover, k, "format_hover"),
                    .icon = try self.icon(m.icon, "icon"),
                    .interval = m.interval,
                    .interval_hover = m.interval_hover,
                    .warning = m.states.warning,
                    .critical = m.states.critical,
                    .color_warning = try self.col(m.color_warning, "color_warning"),
                    .color_critical = try self.col(m.color_critical, "color_critical"),
                } };
            },
            .battery => blk: {
                if (m.interval == 0) return self.fail(name, "battery.interval must be > 0", .{});
                if (!(m.flash.fade_fraction >= 0 and m.flash.fade_fraction <= 1))
                    return self.fail("fade_fraction", "battery.flash.fade_fraction must be 0..1", .{});
                const tiers = try self.arena.alloc(anim.FlashTier, m.flash.tiers.len);
                for (m.flash.tiers, tiers) |t, *o| {
                    if (t.cycle_ms < 100) return self.fail(t.tone, "battery.flash tier below={d}: cycle_ms must be >= 100", .{t.below});
                    if (t.below > 100) return self.fail(t.tone, "battery.flash tier: below must be 0..100", .{});
                    o.* = .{
                        .below = t.below,
                        .cycle_ms = t.cycle_ms,
                        .tone = try self.col(t.tone, "flash tier tone"),
                        .icon = if (t.icon) |ic| try self.icon(ic, "flash tier icon") else 0,
                    };
                }
                break :blk .{ .battery = .{
                    .bat = m.bat,
                    .adapter = m.adapter,
                    .interval = m.interval,
                    .formats = .{ try self.fmtc(m.format, k, "format"), try self.fmtc(m.format_charging, k, "format_charging"), try self.fmtc(m.format_plugged, k, "format_plugged"), try self.fmtc(m.format_full, k, "format_full") },
                    .icons = try self.icons(m.icons, "icons"),
                    .icon_charging = try self.icon(m.icon_charging, "icon_charging"),
                    .icon_plugged = try self.icon(m.icon_plugged, "icon_plugged"),
                    .icon_full = try self.icon(m.icon_full, "icon_full"),
                    .flash_enabled = m.flash.enabled,
                    .ignore_charging = m.flash.ignore_charging,
                    .discharging_on_ac = m.flash.discharging_on_ac,
                    .fade_permille = @intFromFloat(m.flash.fade_fraction * 1000),
                    .fade_max_ms = @min(m.flash.fade_max_ms, cfg.animation.flash_edge.ms),
                    .tiers = tiers,
                    .ink = self.palette.get("ink") orelse 0xff000000,
                } };
            },
        };
        const st = try self.style(cfg, m);
        if (st.height > cfg.bar.height) return self.fail(name, "{s}: pill height {d} exceeds bar height {d}", .{ name, st.height, cfg.bar.height });
        if (st.radius * 2 > st.height) return self.fail(name, "{s}: radius {d} is more than half the pill height", .{ name, st.radius });
        return .{
            .name = name,
            .kind = k,
            .side = side,
            .style = st,
            .max_length = m.max_length,
            .hide_when_empty = m.hide_when_empty,
            .actions = try self.actions(m, swap),
            .spec = spec,
        };
    }
};

/// Resolve a parsed Config: palette, colors, formats, actions, glyph set.
pub fn resolve(arena: std.mem.Allocator, cfg: Config, origin: Origin, diag: *Diag) LoadError!Loaded {
    // Palette: fixed names first, then extras (which may also reference palette names).
    var names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList(Argb) = .empty;
    var palette: Palette = .{ .names = &.{}, .values = &.{} };
    inline for (@typeInfo(Colors).@"struct".field_names) |fname| {
        if (comptime std.mem.eql(u8, fname, "extra")) continue;
        const hex = @field(cfg.colors, fname);
        const v = color.parseHex(hex) catch {
            var mbuf: [300]u8 = undefined;
            origin.set(diag, hex, std.fmt.bufPrint(&mbuf, "colors.{s}: '{s}' is not #rrggbb or #rrggbbaa", .{ fname, hex }) catch "invalid color");
            return error.Invalid;
        };
        try names.append(arena, fname);
        try values.append(arena, v);
    }
    for (cfg.colors.extra) |e| {
        palette = .{ .names = names.items, .values = values.items };
        const v = palette.resolve(e.value) orelse {
            var mbuf: [300]u8 = undefined;
            origin.set(diag, e.value, std.fmt.bufPrint(&mbuf, "colors.extra '{s}': unknown color '{s}'", .{ e.name, e.value }) catch "unknown color");
            return error.Invalid;
        };
        try names.append(arena, e.name);
        try values.append(arena, v);
    }
    const pal = try arena.create(Palette);
    pal.* = .{ .names = names.items, .values = values.items };

    var r: Resolver = .{ .arena = arena, .origin = origin, .diag = diag, .palette = pal };

    // Bar sanity.
    const b = cfg.bar;
    if (b.height < 8 or b.height > 200) return r.fail("height", "bar.height must be 8..200", .{});
    if (b.border.width >= b.height) return r.fail("border", "bar.border.width must be smaller than bar.height", .{});
    if (cfg.pill.margin + cfg.pill.height + b.border.width > b.height)
        return r.fail("margin", "pill.margin + pill.height + border width exceed bar.height", .{});
    const bar_bg = try r.col(b.background, "bar.background");
    if (!color.isOpaque(bar_bg)) try r.warnings.append(arena, "bar.background is not opaque: the opaque region is disabled and Hyprland must blend the bar");
    const border = try r.col(b.border.color, "bar.border.color");

    // Modules from the layout.
    var mods: std.ArrayList(ModuleSpec) = .empty;
    const sides = .{ .{ cfg.layout.left, Side.left }, .{ cfg.layout.center, Side.center }, .{ cfg.layout.right, Side.right } };
    inline for (sides) |pair| {
        for (pair[0]) |name| {
            for (mods.items) |existing| if (std.mem.eql(u8, existing.name, name))
                return r.fail(name, "module '{s}' appears twice in the layout (use a named instance like '{s}#2')", .{ name, name });
            try mods.append(arena, try r.module(&cfg, name, pair[1]));
        }
    }
    if (mods.items.len > max_modules) return r.fail("layout", "too many modules in the layout ({d}, max {d})", .{ mods.items.len, max_modules });
    for (cfg.instances) |inst| {
        const hash = std.mem.indexOfScalar(u8, inst.name, '#') orelse
            return r.fail(inst.name, "instance name '{s}' must look like 'kind#name'", .{inst.name});
        _ = std.meta.stringToEnum(Kind, inst.name[0..hash]) orelse
            return r.fail(inst.name, "instance '{s}': unknown module kind '{s}'", .{ inst.name, inst.name[0..hash] });
    }

    // Glyphs: digits, punctuation and printable ASCII for dynamic text (SSIDs, submap
    // names), plus the ellipsis.
    var cp: u21 = 0x20;
    while (cp < 0x7f) : (cp += 1) try r.glyphs.append(arena, cp);
    try r.glyphs.append(arena, 0x2026);
    // Weekday/month names come from the literal ASCII set above.
    std.mem.sort(u21, r.glyphs.items, {}, std.sort.asc(u21));
    var n_uniq: usize = 0;
    for (r.glyphs.items) |g| {
        if (n_uniq > 0 and r.glyphs.items[n_uniq - 1] == g) continue;
        r.glyphs.items[n_uniq] = g;
        n_uniq += 1;
    }
    const uniq = r.glyphs.items[0..n_uniq];

    return .{
        .raw = cfg,
        .palette = pal.*,
        .bar_bg = bar_bg,
        .border_color = border,
        .modules = mods.items,
        .glyphs = uniq,
        .font_regular = try arena.dupeSentinel(u8, cfg.font.regular, 0),
        .font_bold = try arena.dupeSentinel(u8, cfg.font.bold, 0),
        .font_fallbacks = blk: {
            const fb = try arena.alloc([:0]const u8, cfg.font.fallbacks.len);
            for (cfg.font.fallbacks, fb) |s, *o| o.* = try arena.dupeSentinel(u8, s, 0);
            break :blk fb;
        },
        .pill_y = cfg.pill.margin,
        .warnings = r.warnings.items,
    };
}

/// The global (system-wide) config a file with `.merge_global = true` is applied onto.
pub const Global = struct {
    path: []const u8,
    /// The file's contents, or null if it cannot be read. Called only when merging.
    read: *const fn (arena: std.mem.Allocator, path: []const u8) ?[:0]const u8,
};

/// Parse + resolve in one go. With `.merge_global = true` the file is applied on top of
/// `global` (when there is one and it is not this same file).
pub fn load(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, global: ?Global, diag: *Diag) LoadError!Loaded {
    const own = try parse(gpa, arena, path, source, diag);
    if (!own.merge_global) return resolve(arena, own, .{ .path = path, .source = source }, diag);

    const g = global orelse
        return withWarning(arena, try resolve(arena, own, .{ .path = path, .source = source }, diag), "merge_global: no global config found; using this file alone", .{});
    if (std.mem.eql(u8, g.path, path)) return resolve(arena, own, .{ .path = path, .source = source }, diag);
    const gsrc = g.read(arena, g.path) orelse
        return withWarning(arena, try resolve(arena, own, .{ .path = path, .source = source }, diag), "merge_global: cannot read {s}; using this file alone", .{g.path});

    const base = try parse(gpa, arena, g.path, gsrc, diag);
    const merged = try parseOnto(gpa, arena, path, source, base, diag);
    var l = try resolve(arena, merged, .{ .path = path, .source = source, .base_path = g.path, .base_source = gsrc }, diag);
    l.merged_onto = g.path;
    return l;
}

fn withWarning(arena: std.mem.Allocator, l: Loaded, comptime fmt: []const u8, args: anytype) LoadError!Loaded {
    var out = l;
    const w = try arena.alloc([]const u8, l.warnings.len + 1);
    @memcpy(w[0..l.warnings.len], l.warnings);
    w[l.warnings.len] = try std.fmt.allocPrint(arena, fmt, args);
    out.warnings = w;
    return out;
}

pub fn defaults(arena: std.mem.Allocator, diag: *Diag) LoadError!Loaded {
    return resolve(arena, .{}, .{ .path = "<defaults>", .source = "" }, diag);
}

// =============================================================== tests

const testing = std.testing;

fn testLoad(src: [:0]const u8, diag: *Diag, arena: std.mem.Allocator) LoadError!Loaded {
    return load(testing.allocator, arena, "config.zon", src, null, diag);
}

const TestGlobal = struct {
    var source: ?[:0]const u8 = null;
    fn read(_: std.mem.Allocator, _: []const u8) ?[:0]const u8 {
        return source;
    }
    const global: Global = .{ .path = "/etc/xdg/bar/config.zon", .read = read };
};

fn testLoadMerged(src: [:0]const u8, global_src: ?[:0]const u8, diag: *Diag, arena: std.mem.Allocator) LoadError!Loaded {
    TestGlobal.source = global_src;
    return load(testing.allocator, arena, "config.zon", src, TestGlobal.global, diag);
}

test "merge_global: the user file is applied on top of the global one" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const global =
        \\.{ .bar = .{ .height = 32, .layer = .overlay, .border = .{ .width = 2 } },
        \\   .layout = .{ .left = .{ "clock", "cpu" }, .center = .{}, .right = .{} } }
    ;
    const l = try testLoadMerged(
        \\.{ .merge_global = true, .bar = .{ .height = 30, .border = .{ .color = "#ffffff" } },
        \\   .layout = .{ .left = .{"memory"} } }
    , global, &d, a.allocator());
    // User wins where it sets a field, nested ones included...
    try testing.expectEqual(@as(u16, 30), l.raw.bar.height);
    try testing.expectEqual(@as(Argb, 0xffffffff), l.border_color);
    // ...the global value stays where it does not...
    try testing.expectEqual(.overlay, l.raw.bar.layer);
    try testing.expectEqual(@as(u16, 2), l.raw.bar.border.width);
    try testing.expectEqual(@as(usize, 0), l.raw.layout.center.len);
    // ...lists are replaced, not appended, and built-in defaults fill the rest.
    try testing.expectEqual(@as(usize, 1), l.modules.len);
    try testing.expectEqualStrings("memory", l.modules[0].name);
    try testing.expectEqual(.bottom, l.raw.bar.position);
    try testing.expectEqualStrings("/etc/xdg/bar/config.zon", l.merged_onto.?);
    try testing.expectEqual(@as(usize, 0), l.warnings.len);
}

test "merge_global: off by default, missing or unreadable global warns" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    // Not opted in: the global file is ignored.
    const off = try testLoadMerged(".{ .bar = .{ .height = 30 } }", ".{ .bar = .{ .layer = .overlay } }", &d, a.allocator());
    try testing.expectEqual(.top, off.raw.bar.layer);
    try testing.expect(off.merged_onto == null);
    // Opted in, global unreadable: this file alone, with a warning.
    const unread = try testLoadMerged(".{ .merge_global = true }", null, &d, a.allocator());
    try testing.expect(unread.merged_onto == null);
    try testing.expectEqual(@as(usize, 1), unread.warnings.len);
    // Opted in, no global config at all.
    const none = try load(testing.allocator, a.allocator(), "config.zon", ".{ .merge_global = true }", null, &d);
    try testing.expectEqual(@as(usize, 1), none.warnings.len);
    // The global file itself setting merge_global merges nothing.
    TestGlobal.source = ".{ .merge_global = true }";
    const self_ = try load(testing.allocator, a.allocator(), TestGlobal.global.path, ".{ .merge_global = true }", TestGlobal.global, &d);
    try testing.expect(self_.merged_onto == null);
    try testing.expectEqual(@as(usize, 0), self_.warnings.len);
}

test "merge_global: errors point at the file holding the bad value" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    // Syntax/schema errors in the global file name the global file.
    try testing.expectError(error.ParseZon, testLoadMerged(".{ .merge_global = true }", ".{ .colour = 1 }", &d, a.allocator()));
    try testing.expectEqualStrings("/etc/xdg/bar/config.zon:1:5: unknown field 'colour'", d.msg);
    // A bad value inherited from the global file is located there.
    try testing.expectError(error.Invalid, testLoadMerged(
        \\.{ .merge_global = true }
    ,
        \\.{
        \\  .colors = .{ .ember = "nope" } }
    , &d, a.allocator()));
    try testing.expect(std.mem.startsWith(u8, d.msg, "/etc/xdg/bar/config.zon:2:"));
}

test "defaults resolve and match the Ember theme" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const l = try defaults(a.allocator(), &d);
    try testing.expectEqual(@as(Argb, 0xff14141b), l.bar_bg);
    try testing.expectEqual(@as(Argb, 0xff2a2a3a), l.border_color);
    try testing.expectEqual(@as(usize, 12), l.modules.len);
    try testing.expectEqualStrings("workspaces", l.modules[0].name);
    try testing.expectEqual(Side.center, l.modules[2].side);
    const vpn = l.modules[3];
    try testing.expectEqualStrings("network#vpn", vpn.name);
    try testing.expectEqual(Kind.network, vpn.kind);
    try testing.expectEqualStrings("wg0-mullvad", vpn.spec.network.interface.?);
    try testing.expectEqual(@as(u16, 9), vpn.style.padding);
    try testing.expectEqualStrings("mullvad", std.mem.span(vpn.actions[0].spawn[0].?));
    try testing.expectEqualStrings("reconnect", std.mem.span(vpn.actions[0].spawn[1].?));
    try testing.expect(vpn.actions[0].spawn[2] == null);
    const clock = l.modules[2];
    try testing.expect(!clock.style.pill);
    try testing.expect(clock.style.bold);
    try testing.expectEqual(ResolvedAction.toggle_format, clock.actions[0]);
    const bat = l.modules[11].spec.battery;
    try testing.expectEqual(@as(usize, 5), bat.tiers.len);
    try testing.expectEqual(@as(Argb, 0xffe7c787), bat.tiers[0].tone);
    try testing.expectEqual(@as(u21, 0xf0083), bat.tiers[3].icon);
    try testing.expect(!bat.ignore_charging);
    try testing.expect(bat.discharging_on_ac);
    try testing.expectEqual(@as(u32, 250), bat.fade_permille);
    const vol = l.modules[5];
    try testing.expectEqual(@as(i8, 1), vol.actions[3].volume_step);
    try testing.expectEqual(@as(i8, -1), vol.actions[4].volume_step);
    // Glyph set has digits, '%' and every icon.
    for ([_]u21{ '0', '9', '%', 0xf111, 0xf10c, 0xf0928, 0xf0083, 0xf075f }) |cp|
        try testing.expect(std.mem.indexOfScalar(u21, l.glyphs, cp) != null);
}

test "partial override keeps other defaults" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const l = try testLoad(
        \\.{ .battery = .{ .flash = .{ .ignore_charging = true } }, .colors = .{ .ember = "#ff0000" } }
    , &d, a.allocator());
    const bat = l.modules[11].spec.battery;
    try testing.expect(bat.ignore_charging);
    try testing.expectEqual(@as(usize, 5), bat.tiers.len); // tiers still default
    try testing.expectEqual(@as(u32, 60), bat.interval);
    try testing.expectEqual(@as(Argb, 0xffff0000), l.palette.get("ember").?);
    try testing.expectEqual(@as(Argb, 0xffff0000), l.modules[1].style.bg); // submap uses ember
}

test "unknown field is rejected with location" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    try testing.expectError(error.ParseZon, testLoad(
        \\.{
        \\    .bar = .{ .height = 30 },
        \\    .colour = .{},
        \\}
    , &d, a.allocator()));
    try testing.expectEqualStrings("config.zon:3:6: unknown field 'colour'", d.msg);
}

test "bad values are rejected" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    try testing.expectError(error.Invalid, testLoad(
        \\.{ .cpu = .{ .format = "{icon:mauve} {usage}%" } }
    , &d, a.allocator()));
    try testing.expect(std.mem.indexOf(u8, d.msg, "unknown color 'mauve'") != null);
    try testing.expect(std.mem.startsWith(u8, d.msg, "config.zon:1:"));

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .cpu = .{ .format = "{icon} {load}%" } }
    , &d, a.allocator()));
    try testing.expect(std.mem.indexOf(u8, d.msg, "unknown placeholder '{load}'") != null);

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .colors = .{ .ink = "#12345" } }
    , &d, a.allocator()));
    try testing.expect(std.mem.indexOf(u8, d.msg, "colors.ink") != null);

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .layout = .{ .left = .{"tray"} } }
    , &d, a.allocator()));
    try testing.expect(std.mem.indexOf(u8, d.msg, "unknown module 'tray'") != null);

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .layout = .{ .left = .{ "cpu", "cpu" } } }
    , &d, a.allocator()));

    try testing.expectError(error.ParseZon, testLoad(
        \\.{ .bar = .{ .height = "tall" } }
    , &d, a.allocator()));

    try testing.expectError(error.ParseZon, testLoad(
        \\.{ .bar = .{ .position = .left } }
    , &d, a.allocator()));

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .pill = .{ .radius = 12 } }
    , &d, a.allocator()));

    try testing.expectError(error.Invalid, testLoad(
        \\.{ .cpu = .{ .on_click = .{ .spawn = "foo 'bar" } } }
    , &d, a.allocator()));
}

test "fps accepts 0 (uncapped) and has no upper limit" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const zero = try testLoad(".{ .animation = .{ .fps = 0 } }", &d, a.allocator());
    try testing.expectEqual(@as(u32, 0), zero.raw.animation.fps);
    const big = try testLoad(".{ .animation = .{ .fps = 100000 } }", &d, a.allocator());
    try testing.expectEqual(@as(u32, 100000), big.raw.animation.fps);
    try testing.expectError(error.ParseZon, testLoad(".{ .animation = .{ .fps = -1 } }", &d, a.allocator()));
}

test "named instances and actions" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const l = try testLoad(
        \\.{
        \\    .layout = .{ .left = .{}, .center = .{}, .right = .{ "network#eth", "cpu", "clock" } },
        \\    .instances = .{ .{ .name = "network#eth", .network = .{ .interface = "enp2s0" } } },
        \\    .cpu = .{ .on_click = .toggle_mute, .on_scroll_up = .{ .spawn = "a 'b c' d" } },
        \\    .colors = .{ .extra = .{ .{ .name = "orange", .value = "#ffa500" }, .{ .name = "accent", .value = "orange" } } },
        \\    .clock = .{ .fg = "accent" },
        \\}
    , &d, a.allocator());
    try testing.expectEqual(@as(usize, 3), l.modules.len);
    try testing.expectEqualStrings("enp2s0", l.modules[0].spec.network.interface.?);
    try testing.expectEqual(ResolvedAction.toggle_mute, l.modules[1].actions[0]);
    const argv = l.modules[1].actions[3].spawn;
    try testing.expectEqualStrings("b c", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("d", std.mem.span(argv[2].?));
    try testing.expectEqual(@as(Argb, 0xffffa500), l.modules[2].style.fg);
}

test "non-opaque background warns" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diag = .{};
    const l = try testLoad(
        \\.{ .bar = .{ .background = "#14141b80" } }
    , &d, a.allocator());
    try testing.expectEqual(@as(usize, 1), l.warnings.len);
}

test "config.example.zon lists exactly the defaults" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    // Imported as ZON at compile time with Config as the result type: any unknown field
    // or bad value in the example is a compile error, and every value must equal the
    // built-in default.
    _ = &a;
    const parsed: Config = @import("example_zon");
    try testing.expectEqualDeep(Config{}, parsed);
}

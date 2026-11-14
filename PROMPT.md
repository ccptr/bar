# Build `bar`: a tiny, event-driven Wayland status bar in Zig

Build a status bar for Hyprland in Zig, in this directory (`~/p/bar`). It replaces my
Waybar setup on a slow laptop, so **efficiency is the main requirement**, with looks a
close second. It must look like my current Waybar theme ("Ember", spec below) and use
far fewer resources.

## The machine

- Intel i3-7130U (2 cores / 4 threads, Kaby Lake, AVX2), Intel HD 620, 7.6 GB RAM, CachyOS
- One display: eDP-1, 1366×768, scale 1
- Hyprland **0.57.2 with the Lua config** (`~/.config/hypr/sys/*.lua`). Waybar is
  started from `~/.config/hypr/sys/common.lua` (`hl.exec_cmd("exec waybar")`).
  Dispatchers use Lua syntax, e.g. `hyprctl dispatch 'hl.dsp.exec_cmd("foo")'`. Check
  the exact syntax over the IPC socket yourself rather than assuming the old
  `dispatch workspace 3` form.
- **Zig 0.17.1.** The std library has changed a lot recently (`std.Io`, the new
  Reader/Writer interfaces, build-system APIs, and `@cImport` moving to
  `b.addTranslateC`). Read the std source under `zig env`'s `lib_dir` instead of
  relying on memory, and make sure it builds with this exact version.
- Available system libraries: wayland-client, wayland-scanner, pixman, fcft, freetype2,
  harfbuzz, fontconfig, libsystemd (sd-bus), libpipewire-0.3, xkbcommon. `perf` and
  `strace` are available for profiling. If something you need is missing, stop and
  tell me what to install. Don't work around it.
- **Copy every protocol XML the bar uses into `protocols/`** and build only from those
  copies, never from `/usr/share`, so the build is pinned and works on a machine
  without the protocol packages. Copy `wlr-layer-shell-unstable-v1.xml` from
  `/usr/share/wlr-protocols/unstable/`, and `xdg-shell.xml` (layer-shell refers to
  `xdg_popup`) plus any others you use (viewporter, etc.) from
  `/usr/share/wayland-protocols/`. Keep their license headers, and note each file's
  source and version in `protocols/README`. `build.zig` runs `wayland-scanner`
  (`client-header` + `private-code`) on them as build steps; don't commit generated code.
- Font: `/usr/share/fonts/TTF/FantasqueSansMNerdFontPropo-Regular.ttf` (plus the Bold
  file if present), 14px. Icons are Nerd Font glyphs, mostly in the U+F0000+ range.

## Hard performance rules

These come from profiling the Waybar setup on this laptop:

1. **No toolkit, no GPU.** Use raw `wayland-client` + `zwlr_layer_shell_v1` + `wl_shm`,
   rendering in software with pixman. Draw text with **fcft**: it rasterizes straight
   into pixman images and caches glyphs. Pre-warm the cache at startup for every glyph
   the bar can show (digits, the format strings, every icon), so steady-state rendering
   never rasterizes. Use plain per-codepoint rasterization; reach for
   `fcft_rasterize_text_run` / HarfBuzz shaping only if the result visibly needs it.
2. **A single thread with one `poll`/`epoll` loop** over every fd: the Wayland display,
   the Hyprland event socket (`$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock`),
   timerfds, netlink, sd-bus, and the PipeWire loop fd (`pw_loop_get_fd`). No helper
   threads, and no busy or periodic wakeups when nothing changes.
3. **Never fork, except to run a command on click** (posix_spawn plus setsid,
   reaped). No shell, `sleep`, `hyprctl` or `brightnessctl` processes. Talk to
   Hyprland over its socket directly.
4. **Redraw only what changed.** Each module keeps its last rendered string and state.
   On an update, re-render only the modules whose output changed, `damage_buffer` only
   their rectangles, and commit only when something changed. Use two shm buffers from
   one pool. Don't request frame callbacks while idle.
5. **Smooth transitions, but only while something is changing.** See the "Animation
   engine" section. When nothing is moving, the bar requests no frame callbacks and
   sets no timers. GTK's continuous CSS fade cost Waybar about 3,900 ms and Hyprland
   about 5,900 ms of CPU per minute, roughly 1.6 ms of compositor work per frame at
   60 fps. Frames are the expensive part, so fade only at the edges of a change rather
   than continuously.
6. **Battery reads are expensive here.** Each uncached read of
   `/sys/class/power_supply/BAT0/*` makes ACPI query the battery firmware (about 10 ms
   CPU and 250 ms of waiting; the kernel caches for only about 1 s). Read the battery at
   most every 60 s, plus on power_supply uevents (`NETLINK_KOBJECT_UEVENT`). Never read
   it on the flash timer.
7. **One-time costs are fine; recurring costs are not.** Do the expensive work at
   load time: parse config, compile format strings, lay out what's static, warm the
   glyph cache, precompute corner masks and easing tables, and allocate buffers. After
   a (re)load, the steady-state loop must not allocate. In Debug builds, wrap the
   allocator to count allocations and assert that none happen between loads.
8. **Runtime configuration, loaded once.** See the "Configuration" section. It's read
   at startup and on an explicit reload, never polled or watched by default.
9. Build in ReleaseFast or ReleaseSmall (measure both and pick one) with
   `-Dcpu=native` as an option. Keep dependencies to the system C libraries above.
   No zig package fetches unless clearly worth it; if you use `zig-wayland`, vendor it.

### Targets (measure them and report the real numbers)

| Metric | Waybar today | Target |
|---|---|---|
| Idle CPU (sum of `/proc/<pid>/stat` fields 14+15, over 60 s) | ~90–330 ms/min | **< 20 ms/min** |
| Bar CPU while the low-battery flash runs (smooth edges, default settings) | ~3,900 ms/min (CSS smooth fade) | **< 300 ms/min** |
| Hyprland CPU added by the flash (smooth edges, default settings) | ~+5,800 ms/min (CSS smooth fade) | **< 1,000 ms/min**; report the real number |
| Bar and Hyprland CPU added by one hover fade or workspace switch | — | measure and report per transition |
| Frame callbacks or timers while nothing is animating | — | **0** |
| RSS | ~57 MB | **< 10 MB** |
| Processes spawned while idle | 0 | 0 |
| Time from start to first frame | — | < 50 ms |

## Animation engine

Transitions should look smooth and cost almost nothing when idle. How it works:

- **Time-based, driven by the compositor.** An animation starts by requesting a
  `wl_surface.frame` callback. Each callback computes progress from the callback's
  timestamp, not by counting frames, renders, commits, and requests another frame
  only if some animation is still running. When the last one ends, stop asking. No
  timerfd while animating, so no frames are drawn that the compositor won't show.
- **A frame-rate cap** (`animation.fps`, default 30; try 60 too): if a callback
  arrives sooner than 1/fps after the last rendered frame, request another callback
  without rendering. Report how 30 and 60 fps compare in both cost and feel.
- **Separate subsurfaces for anything that animates.** Each animated pill (battery,
  the workspace pill, hovered pills) gets its own small desynchronized `wl_subsurface`
  with its own small shm buffers. An animation frame then repaints and sends only that
  pill (roughly 100×22×4 bytes), never the whole 1366×28 bar. Damage only what changed
  within it. Static content stays on the main surface and is never re-sent. Measure
  whether this beats a single surface with tight damage, and keep whichever is cheaper.
- **Cheap per-frame math.** Easing comes from a precomputed lookup table (ease-out
  cubic and ease-in-out). Blend colors as integer lerps in premultiplied ARGB. Glyphs
  come from fcft's pre-warmed cache, and rounded-corner masks are precomputed. Text is never
  re-shaped while animating, only recolored or composited. No allocation per frame.
- **Interruptible.** If the target changes mid-animation, start the new transition
  from the *current* interpolated value instead of jumping.
- **A global switch** `animation.mode` (`.smooth` / `.instant`). With `.instant`,
  everything changes immediately and no frame callbacks are ever requested.

Transitions to implement (durations are configurable):

| What | Transition | Duration |
|---|---|---|
| **Low-battery flash** | Each on/off flip *fades* between the two colors, then **holds** the color with no frames until the next flip, which a timerfd triggers. Fade length = 25% of half a cycle, capped at 180 ms. So it's smooth, but frames only run during the edges. | 25% of half-cycle (max 180 ms) |
| Workspace switch | The active highlight (a small ember pill behind the active dot, or the dot's color) **slides** to the new position with ease-out | 160 ms |
| Workspace dot state changes (empty, occupied, urgent) | Color fade | 120 ms |
| Pill hover | Background fades from base to raised and back | 100 ms |
| Module value change (volume or brightness while scrolling, etc.) | Change the text immediately; if the pill's width changes, animate the width. Never animate the number itself. | 120 ms |
| Warning state changes (cpu, memory turning gold or rose) | Color fade | 200 ms |
| VPN or network going up or down | Icon color fade | 200 ms |

In the README, compare how the flash costs for three settings, all with numbers:
**hard flips** (`.instant`), **smooth edges** (default), and **continuous sine-like
pulse** (implement it as a test-only mode). Also report the cost of one workspace
switch and one hover in bar and Hyprland CPU ticks.

## Configuration

The defaults built into the binary *are* the Ember theme and module layout described
below, so it works with no config file. A user config overrides any part of them.

- **File:** `$XDG_CONFIG_HOME/bar/config.zon` (falling back to `~/.config/bar/config.zon`),
  or a path given with `-c`. Use ZON parsed with `std.zon.parse` into a config struct
  whose fields have defaults, so a file only needs the fields it changes. Check
  `std.zon` in the 0.17.1 std source for the exact API. Reject unknown fields with a
  clear message (`config.zon:12:5: unknown field 'colour'`).
- **Reload:** on `SIGUSR2` (through the signalfd), re-parse and rebuild everything:
  fonts, glyph cache, layout, module sources. If the new config is invalid, log the
  error and **keep running on the old config**. Add an optional `watch = true` that
  uses one inotify watch on the config directory; it's off by default.
- **Format strings** use `{placeholder}` syntax plus inline color spans, for example
  `"{icon:sky}  {volume}%"` or `"{icon}  {essid}"`. **Compile them at load time** into
  a small token list (literal / placeholder / color change), so formatting at runtime
  is copying into a fixed buffer with no parsing. Check placeholder names per module
  when loading.
- **Collect every glyph** that formats, icon lists and labels can produce, plus digits,
  `%` and the like, and pre-warm the fcft cache with them at load.

What's configurable, grouped:

- **bar:** position (top/bottom), layer, height, exclusive zone, which outputs (all,
  or by name), margins, bottom/top border width and color.
- **font:** fontconfig pattern for fcft (default
  `"FantasqueSansM Nerd Font Propo:size=14"`), a bold variant, and optional fallbacks.
- **colors:** the named palette (ink, base, raised, line, text, subtle, dim, ember,
  gold, rose, sage, sky, lilac), plus any extra names the user adds. Everywhere a color
  is used, it can be a palette name or `#rrggbb` / `#rrggbbaa`. Warn if the bar
  background isn't opaque, because that disables the opaque region.
- **pill:** radius, height, horizontal padding, gap, vertical margin, and default
  background and foreground colors; each module can override them.
- **layout:** module lists for `left`, `center` and `right`. Allow multiple instances of
  one module type with names (`"network#vpn"`, like Waybar).
- **per module:** formats (per state where relevant, for example `format_muted`,
  `format_disconnected`, `format_charging`), icon lists, colors, polling interval
  (only for modules that actually poll), thresholds (`states = .{ .warning = 70,
  .critical = 90 }`), device or interface names, `max_length`, `hide_when_empty`, and
  actions.
- **actions:** `on_click`, `on_click_right`, `on_click_middle`, `on_scroll_up`, and
  `on_scroll_down`. Each is either a command (`.{ .spawn = "footclient -e btop" }`) or
  a built-in action that needs no process (`.volume_step = 1`, `.brightness_step = -1`,
  `.toggle_mute`, `.cycle_power_profile`, `.workspace = "e+1"`, `.toggle_format`).
  Volume and brightness scrolling default to built-ins with step 1.
- **workspaces:** how many persistent workspaces to show, per-state icons and colors,
  whether to show special workspaces, and the scroll direction.
- **battery:** device and adapter names, reading interval (default 60 s, with a note
  in the docs about the ACPI cost), and the **flash tiers** as a list of
  `.{ .below = 25, .tone = "gold", .cycle_ms = 3000, .icon = null }`. Also
  `flash.ignore_charging`, and `flash.fade_fraction` / `flash.fade_max_ms`.
- **animation:** `mode` (`.smooth` / `.instant`), `fps` cap, and per-transition
  duration and easing (`workspace_slide`, `hover`, `state_color`, `width`,
  `flash_edge`). Setting a duration to 0 turns that transition off.

Ship `config.example.zon` that lists **every** option with its default value and a
one-line comment, with the defaults reproducing exactly what's described in this
prompt. Install my config to `~/.config/bar/config.zon` with only the overrides I need
(`battery.flash.ignore_charging = true`). Document reloading (`pkill -USR2 -x bar`)
in the README.

## Look: the "Ember" theme (the built-in defaults)

A solid full-width bar along the top, 28 px tall, with a 1 px bottom border. It's
opaque, so no alpha and no blur. Modules sit in rounded "pills" (radius 8, height 22,
3 px vertical margin, 10 px horizontal padding, 4 px gap). Rounded corners must be
anti-aliased: use pixman with a precomputed corner coverage mask, or similar.
The icon is colored and the text is neutral, with two spaces between them.

```
ink    #14141b  bar background        base   #1d1d27  pill background
raised #282836  hover / emphasized    line   #2a2a3a  bottom border
text   #ddd8c4  normal text           subtle #8a8799  secondary text
dim    #4a4858  empty/inactive
ember  #e9a26b  accent                gold   #e7c787  warning
rose   #e5707e  critical / urgent     sage   #9fc27a  good / battery
sky    #82b8d0  network / cpu         lilac  #a99ad6  audio / memory
```

**Left:**
- **Workspaces**: a single pill with workspaces 1–5 always shown (more appear if they
  exist), as dots with 6 px padding each. Active is a filled dot (U+F111) in ember,
  occupied is a filled dot in subtle, empty is a hollow dot (U+F10C) in dim, and
  urgent is rose. Hovering gives a `raised` background with radius 6. Click switches
  workspace; scrolling moves to the previous or next existing workspace. Updates come
  only from socket2 events (`workspace`, `focusedmon`, `openwindow`, `closewindow`,
  `movewindow`, `urgent`, `createworkspace`, `destroyworkspace` and their v2 forms).
- **Submap**: an ember pill with ink bold text (`󰌌  name`), shown only while a submap
  is active (the `submap` event).

**Center:**
- **Clock**: bold, no pill, `Sat 14 Nov   13:31`. Use a timerfd aligned to the start of
  each minute (`CLOCK_REALTIME` + `TFD_TIMER_ABSTIME` + `TFD_TIMER_CANCEL_ON_SET` so it
  survives suspend and clock changes). Click toggles to `2026-11-14   13:31`.

**Right, in this order:**
1. **VPN** (`wg0-mullvad`): a lock icon, sage when the interface is up with an
   address, rose `󰿆` when it's down. Driven by netlink route events (RTMGRP_LINK and
   IPv4/IPv6 address groups); no polling. Click runs `mullvad reconnect`.
2. **Network**: Wi-Fi signal icon (`󰤟 󰤢 󰤥 󰤨`) in sky, then the SSID, truncated to
   about 18 characters. Wired shows `󰈀  wired`; offline shows a rose `󰤮  offline`.
   Link and address state come from netlink. Get the SSID and signal from nl80211
   (generic netlink); refresh the signal at most every 30 s. Click runs `footclient -e nmtui`.
3. **Volume**: lilac `󰕿 󰖀 󰕾` and `NN%`; when muted, a dim `󰝟  muted`. Use the
   PipeWire native API with its loop fd in our poll. Track the default sink's volume
   and mute. Scroll changes it by **1%** (capped at 100%), right-click toggles mute,
   and left-click runs `pavucontrol`. If PipeWire's API turns out to be too heavy,
   say so with numbers before falling back to anything else.
4. **Brightness** (`intel_backlight`): gold `󰃞 󰃟 󰃠` and `NN%`. Changes arrive as
   backlight uevents (sysfs brightness files don't reliably support inotify). Scroll
   changes it by **1%** using logind's `org.freedesktop.login1.Session.SetBrightness`
   over sd-bus, with no helper process.
5. **Power profile**: an ember icon only (`󱐋` performance, `󰾅` balanced, `󰌪`
   power-saver). Use the `raised` pill background when in performance. Read it over
   D-Bus (`org.freedesktop.UPower.PowerProfiles`, or `net.hadess.PowerProfiles`) and
   listen for PropertiesChanged. Click cycles through the profiles.
6. **CPU**: sky `󰍛` and `NN%` from `/proc/stat` every 10 s. Text turns gold at 70% or
   more and rose at 90% or more. Click runs `footclient -e btop`.
7. **Memory**: lilac `󰘚` and `NN%` from `/proc/meminfo` every 30 s (MemAvailable-based).
   Gold at 75% or more, rose at 90% or more.
8. **Battery** (BAT0 / AC): sage icon (`󰁺 󰁼 󰁾 󰂀 󰁹`), `󰂄` when charging, `󰚥`
   when plugged in, `full` when full. **Low-battery flash:** below a threshold the whole
   pill alternates between "off" (base background, text in the tone color, bold) and
   "on" (tone-color background, ink text). Each color is held for half the cycle, with
   a short smooth fade at each flip (see "Animation engine"):

   | Capacity | Tone | Full on/off cycle | Icon |
   |---|---|---|---|
   | ≤25% | gold | 3 s | level icon |
   | ≤20% | gold | 2 s | level icon |
   | ≤15% | rose | 1.2 s | level icon |
   | ≤10% | rose | 0.7 s | `󰂃` |
   | ≤5% | rose | 0.4 s | `󰂃` |

   By default it flashes only while discharging. Add a
   `battery.flash.ignore_charging` option. Set it to `true` in my config for now.

Leave out the system tray for now. If you get to it, implement StatusNotifierItem over
sd-bus as a separate, optional module, and report its idle cost on its own.

## Behavior and robustness

- Use `zwlr_layer_shell_v1`: top layer, anchored top, left and right, with an exclusive
  zone equal to the height. Put an opaque region on the surface so Hyprland can skip
  blending.
- Handle outputs being added or removed, `closed` events, and the compositor going
  away (exit cleanly). Handle a `wl_output` scale change even though it's 1 today.
- Pointer handling: track enter, motion and leave for hover, button clicks, and
  `axis_discrete`/`axis_value120` for scrolling. Hit-test against the module rectangles
  from the last layout.
- Watch for `SIGCHLD` (or reap spawned processes) and `SIGTERM`/`SIGINT`/`SIGUSR2` (reload) via a
  `signalfd` in the poll set, and exit cleanly.
- If a source is unavailable (no wg0-mullvad, no backlight, no PipeWire), hide that
  module. Don't spin or spam the log.

## How to work

1. Start by writing a short plan in `PLAN.md`: the architecture, how the event loop
   is laid out, the order you'll build modules in, and the risks (nl80211 and PipeWire
   are the hardest). Then build in phases. After each phase, launch the bar and take a
   screenshot to confirm it works (`grim -g "0,0 1366x28" out.png`).
   - Phase 1: a layer-shell surface, shm double-buffering, fcft text with a pre-warmed
     cache, pills, the clock, and loading the config (ZON + format compilation) from the start.
   - Phase 2: workspaces and submap through Hyprland IPC, plus pointer input.
   - Phase 3: netlink (VPN and network), battery with the flash, cpu, and memory.
   - Phase 4: PipeWire volume, backlight with logind, and power profiles over D-Bus.
   - Phase 5: the animation engine (frame callbacks, subsurfaces, easing tables) and
     every transition. Measure before and after.
   - Phase 6: measurements, cleanup, and the README.
2. While developing, run it *alongside* Waybar. Use `-Dlayer=overlay` or an env var to
   put it at the bottom with no exclusive zone. **Don't kill Waybar or edit my Hyprland
   config.** At the end, tell me the one line to change in `common.lua`.
3. Measure honestly, the same way the Waybar numbers were measured: CPU ticks from
   `/proc/<pid>/stat` over 60 s, while idle and while the flash runs; RSS from
   `/proc/<pid>/status`; and Hyprland's own ticks (`pgrep -x Hyprland`, using the
   instance for *my* session) with and without the bar. Note: `pgrep -f` matches your
   own shell, so use exact process names or PIDs. Put a results table in the README,
   with the Waybar baseline beside it.
4. Write tests for the pure logic (config parsing including defaults, unknown fields
   and bad values, format-string compilation and placeholder validation, layout, number formatting, the flash tier/phase
   machine, animation interpolation and interruption, frame-cap pacing, `/proc` parsers, Hyprland event-line parsing) and run them with `zig build test`.
5. Commit after each phase. This directory isn't a git repo yet, so run `git init` first.

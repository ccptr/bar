# bar

A small, event-driven Wayland status bar for Hyprland, written in Zig 0.17.1. It
replaces a Waybar setup on a slow laptop (i3-7130U, HD 620) and reproduces its "Ember"
theme pixel for pixel, at a fraction of the cost.

![bar, top: Waybar; bottom: bar](docs/compare.png)

## Build, install, run

```sh
zig build -Doptimize=small -Dcpu=native        # ReleaseSmall (see "Build mode")
install -Dm755 zig-out/bin/bar ~/.local/bin/bar
zig build test                                   # unit tests
```

Runtime dependencies are the system libraries only: wayland-client, pixman, fcft
(with fontconfig/freetype/harfbuzz), libsystemd (sd-bus), and libpipewire-0.3.
Protocol XML files are pinned in `protocols/` (see `protocols/README`), and
`wayland-scanner` runs on those copies at build time.

To switch from Waybar, change one line in `~/.config/hypr/sys/common.lua`:

```lua
  hl.exec_cmd("exec waybar")      -- before
  hl.exec_cmd("exec bar")         -- after (bar installed in ~/.local/bin, which is on Hyprland's PATH)
```

## Configuration

The built-in defaults *are* the Ember theme and layout, so bar works with no config
file. A config overrides only what it lists:

* file: `$XDG_CONFIG_HOME/bar/config.zon` (else `~/.config/bar/config.zon`), or `-c PATH`
* global (system-wide) file: `/etc/xdg/bar/config.zon`, or `bar/config.zon` in each
  directory of `$XDG_CONFIG_DIRS` (the first one that exists). It is used when there is
  no user file. A user file replaces it, unless the user file sets
  `.merge_global = true`: then the user file is applied on top of the global one
  (fields it sets win, nested ones included; lists such as `layout.left` are
  replaced, not appended). `bar --check` reports what it merged onto.
* every option, with its default value and a one-line comment: [`config.example.zon`](config.example.zon)
  (a unit test asserts that this file equals the built-in defaults)
* validate a file without starting a bar: `bar --check -c PATH`
* **reload a running bar: `pkill -USR2 -x bar`**. The file is re-parsed and fonts,
  glyph cache, layout, and module sources are rebuilt. If the new config is invalid,
  the error is logged and the bar keeps running on the old one.
* `watch = true` adds one inotify watch on the config directory and reloads on save.
  It's off by default; nothing is polled.

Errors point at the file position:

```
bar: error: /home/dev/.config/bar/config.zon:3:6: unknown field 'colour'
bar: error: config.zon:1:16: format: unknown placeholder '{load}' in format "{icon} {load}%" (available: icon, usage)
```

By default the battery flashes only while it reports discharging: once it reports charging, plugged or full it stops and shows that icon. If the adapter is online but the battery still reports discharging, it shows the plugged icon and keeps flashing; `battery.flash.discharging_on_ac = false` stops the flash in that case. `battery.flash.ignore_charging = true` flashes on AC regardless.

**Format strings**: `{name}` inserts a value, `{name:color}` colors it, `{:color}…{:}`
is a color span, and `{{`/`}}` are literal braces. Colors are palette names or
`#rrggbb[aa]`. Formats are compiled at load into token lists (literal / placeholder /
color), and placeholder names are checked per module then. At runtime, formatting is
copying codepoints into a fixed buffer.

**Actions**: `.{ .spawn = "footclient -e btop" }` (posix_spawn + setsid, no shell),
`.{ .volume_step = 1 }`, `.{ .brightness_step = -1 }`, `.toggle_mute`,
`.cycle_power_profile`, `.{ .workspace = "e+1" }`, `.toggle_format`.

**Battery reads**: each uncached read of `/sys/class/power_supply/BAT0/*` makes ACPI
query the battery firmware (about 10 ms CPU and 250 ms of waiting on this laptop). bar
reads the battery once per `battery.interval` (60 s). Changes in between come from
power_supply uevents, whose payload already carries the values. The flash timer never
reads the battery.

## How it works

**One thread, one `epoll` loop.** Every source is a file descriptor in one epoll set:
the Wayland display, Hyprland's socket2, a signalfd (TERM/INT/HUP exit, USR2 reload,
USR1 logs stats, CHLD reaps spawned commands), three timerfds (clock, polling
scheduler, flash), rtnetlink, the kernel uevent socket, sd-bus, and PipeWire's loop
fd (`pw_loop_get_fd`, iterated non-blocking). `main` takes `std.process.Init.Minimal`,
so Zig's threaded `std.Io` is never created, and syscalls go through `std.os.linux`.
PipeWire runs with `context.num-data-loops = 0` and without module-rt.
`/proc/<pid>/task` holds exactly one thread.

**No periodic wakeups unless a module polls.**
* The clock uses a `CLOCK_REALTIME` timerfd armed at each minute boundary
  (`TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET`, so suspend and clock changes re-arm it).
* cpu (10 s), memory (30 s), disk (10 s; 2 s while hovered), Wi-Fi signal (30 s,
  only on Wi-Fi) and battery (60 s)
  share one monotonic scheduler timerfd. Deadlines align to multiples of their
  interval, so they coalesce: 6 wakeups a minute instead of 11.
* Hyprland: socket2 events (`workspacev2`, `focusedmonv2`, `openwindow`,
  `closewindow`, `movewindowv2`, `createworkspacev2`, `destroyworkspacev2`, `urgent`,
  `submap`, …). The frequent `windowtitle` lines are rejected on their first byte.
  Structural events coalesce into one `j/workspaces` query per read. Dispatches use
  the Lua syntax over the request socket: `dispatch hl.dsp.focus({ workspace = 3 })`.
* Network/VPN: rtnetlink link, address (v4/v6) and route events. SSID and signal
  come from nl80211 (generic netlink), queried on link changes and every 30 s on Wi-Fi.
* Battery/backlight: `NETLINK_KOBJECT_UEVENT`. Brightness is set with logind's
  `Session.SetBrightness` over sd-bus. Power profile: `ActiveProfile` and
  `PropertiesChanged` on `org.freedesktop.UPower.PowerProfiles`.
* Volume: PipeWire's native API through a ~400-line C shim (`src/pw.c`). PipeWire's
  client API is `static inline` vtable macros that translate-c can't handle. It
  tracks the default sink from the `default` metadata and reads
  `channelVolumes`/`mute` from its Props (cubic scale, like wpctl). Setting them goes
  through the card's active Route when the sink belongs to a card (as wpctl and
  pipewire-pulse do): on ALSA the volume lives on the route, and a Props write on the
  node changes only the node's copy. Sinks without a card get node Props.

**Rendering**: pixman + fcft in software.
* Every glyph a format, icon list or label can produce is rasterized once at load
  (both weights). After that, text drawing only composites cached glyph images.
* Rounded corners use precomputed anti-aliased A8 coverage masks. Colors are blended
  as integer lerps of premultiplied ARGB.
* A single 1×1 repeating pixman image serves as the solid source, and recoloring
  writes its one pixel. No pixman objects are created after load.
* In Debug builds a counting allocator asserts that nothing allocates between loads.

**Surfaces**: one layer surface per output. Its background and border are drawn
once.
* By default all pills draw into the layer surface's own two buffers with tight
  damage. That measured cheapest; see below. With `animation.subsurfaces = true`,
  every module is its own desync `wl_subsurface` with two fixed-size shm buffers
  (one memfd pool per bar), cropped to the live width by `wp_viewport`. A width
  change never reallocates or creates a `wl_buffer`.
* Subsurfaces have an empty input region, so pointer events arrive in bar
  coordinates.
* Drawing reuses the last-committed buffer when the compositor has released it.
  Otherwise it uses the other buffer and first copies forward the region that went
  stale. Only drawn rectangles are passed to `damage_buffer`.
* The opaque region is set on every surface, and buffers are XRGB.

**Animation engine**: time-based and driven by the compositor.
* A transition is an interruptible tween: retargeting starts from the current
  interpolated value. Easing uses compile-time LUTs (ease-out cubic, ease-in-out).
* Starting a tween requests a `wl_surface.frame` callback on that pill's surface
  only. Each callback computes progress from its timestamp (Hyprland's timestamps
  are `CLOCK_MONOTONIC` ms), renders the pills that are still moving, commits, and
  requests another callback only while something is still moving.
* The fps cap (`animation.fps`). The default, 0, means no cap: every frame callback
  renders, at the display's refresh rate. With a cap, a callback that arrives sooner
  than 1/fps after the last rendered frame re-requests a callback without rendering.
  There is no upper limit, and any value above the refresh rate acts like 0.
* `animation.mode = .instant` never requests a frame callback.

Transitions (durations and easings are configurable under `animation`; a duration of 0
turns one off):

| What | Transition | Default |
|---|---|---|
| Low-battery flash | fade at each flip, then hold (no frames) until the next timerfd flip | 25% of half-cycle, max 180 ms |
| Workspace switch | ember highlight dot slides to the new position (ease-out) | 160 ms |
| Workspace dot state | color fade (empty / occupied / urgent / hover) | 120 ms |
| Pill hover | background base → raised and back | 100 ms |
| Value change | text changes at once; the pill width animates if it changes | 120 ms |
| cpu/memory/disk warning | text color fade | 200 ms |
| Disk hover | pill widens to `format_hover` (read/write speed, latency) | 120 ms |
| VPN / network up/down | icon color fade (the icon itself swaps immediately) | 200 ms |

**Low-battery flash**: a phase machine on a periodic timerfd at half the tier's
cycle. Each flip fades for `min(25% of the half-cycle, 180 ms)` and then holds,
with no frames and no timers until the next flip.

**Memory**: after startup (and after each reload) bar calls `malloc_trim(0)` and
`madvise(MADV_DONTNEED)` on file mappings whose pages are all clean. That covers the
2.4 MB font files, fontconfig caches, and library code that only ran while fonts
loaded. This is lossless: anything touched again faults back in from the page cache.
RSS then reflects the steady-state working set.

## Measurements

All numbers come from the ReleaseSmall build (`-Dcpu=native`) on the target laptop
(i3-7130U, HD 620, 1366×768, Hyprland 0.57.2), measured with
[`tools/measure.py`](tools/measure.py). That's the same method as the Waybar baseline:
CPU time from `/proc/<pid>/stat` fields 14+15 over 60 s windows, plus the sum of
`/proc/<pid>/task/*/schedstat` run time, which has ns resolution where ticks have
10 ms. Hyprland's cost is measured on this user's instance in a "with bar" window
next to a "without bar" window; the difference is what the bar adds. Each scenario
ran 2 pairs (60 s each; transitions 30 s each). The bar ran next to Waybar, docked at
the bottom (`dev.zon`). The low-battery flash was forced with `BAR_TEST_BATTERY`
(18%: the ≤20% tier, 2 s cycle, unless noted). Transitions were triggered once per
second by test signals that run the same code path as a real hover or a `workspacev2`
event, without moving the pointer or switching Hyprland's workspace.

### Results

| Metric | Waybar today | Target | bar |
|---|---|---|---|
| Idle CPU (60 s) | ~90–330 ms/min | < 20 ms/min | **0 ms/min** in ticks (0 ticks in 2×60 s); 4.9 ms/min by schedstat |
| Bar CPU, low-battery flash (smooth edges, 30 fps cap) | ~3,900 ms/min | < 300 ms/min | **51 ms/min** (60 by ticks) |
| Hyprland CPU added by the flash (smooth edges, 30 fps cap) | ~+5,800 ms/min | < 1,000 ms/min | **+550 ms/min** |
| One hover fade, 30 fps cap (bar / Hyprland) | — | measure | **0.5 ms / 5.6 ms** |
| One workspace switch, 30 fps cap (bar / Hyprland) | — | measure | **0.6 ms / 7.8 ms** (slide + dot fades) |
| Frame callbacks or timers while nothing animates | — | 0 | **0** frame callbacks; only the scheduled timers (below) |
| RSS (VmRSS) | ~57 MB | < 10 MB | **6.4–6.9 MB** (16–20 MB before the post-startup trim) |
| Processes spawned while idle | 0 | 0 | **0** |
| Time from start to first frame | — | < 50 ms | **33–39 ms**, complete (every module already filled) |
| Hyprland CPU added while idle | — | — | **≈0** (−1 to +12 ms/min, within noise) |
| Threads | many | 1 | **1** |

The flash and transition rows were measured with `fps = 30`, the default at the time.
The default is now 0 (uncapped, which is 60 fps on this 60 Hz display). See "30 fps vs
60 fps" below for what that costs: a little more bar CPU, about the same for Hyprland.

Idle wakeups, from `strace` over 60 s: 7 of the bar's own timer expiries (clock 1;
cpu/memory/Wi-Fi signal/battery coalesced into 6), plus one wakeup per socket2 batch
from Hyprland. During the trace those were window-title changes from a terminal's
spinner; Waybar receives the same stream, and each line is rejected after one
byte-compare. 4 Wayland commits happened (cpu/memory text changes). No frame callbacks.

### The low-battery flash, three ways

| Flash mode | Tier | Bar CPU | Hyprland added |
|---|---|---|---|
| **Hard flips** (`.instant`) | ≤20% (2 s) | 6 ms/min | ≈ +50 ms/min (one baseline window was disturbed; the quiet pair gave +52) |
| **Smooth edges** (default mode, 30 fps) | ≤20% (2 s) | 51 ms/min | **+550 ms/min** |
| **Continuous sine pulse** (test-only, 30 fps) | ≤20% (2 s) | 212 ms/min | +2,880 ms/min |
| Continuous pulse, 60 fps | ≤20% (2 s) | 270 ms/min | +2,964 ms/min |
| Hard flips | ≤5% (0.4 s) | 25 ms/min | +265 ms/min |
| Smooth edges | ≤5% (0.4 s) | 112 ms/min | +1,561 ms/min |

Smooth edges cost about a fifth of a continuous fade. Most of the remaining cost is
Hyprland compositing each fade frame (≈1.5 ms per frame on this GPU, matching the
Waybar profile). The ≤5% tier flips 300 times a minute, so even its 50 ms fades add
up. If that tier matters, `animation.flash_edge.ms = 0` gives hard flips. The
pulse mode exists only for this comparison (`BAR_TEST_PULSE=1`).

![flash: on, off, off, on](docs/flash.png)

### 30 fps vs 60 fps

| Scenario | 30 fps (bar / Hyprland) | 60 fps (bar / Hyprland) |
|---|---|---|
| Flash, smooth edges (subsurfaces) | 52 / +689 ms/min | 59 / +635 ms/min |
| Continuous pulse | 212 / +2,880 ms/min | 270 / +2,964 ms/min |
| Hover, per fade | 0.46 / 5.7 ms | 0.60 / 6.8 ms |
| Workspace slide, per switch | 0.71 / 9.6 ms | 0.85 / 10.2 ms |

The cap saves the bar 15–25% of its own CPU but saves Hyprland almost nothing.
Hyprland's cost is per vsync wakeup: a skipped callback still means an (empty)
commit and a compositor wakeup at 60 Hz. In feel, the 100–200 ms fades look smooth
at 30 fps (3–6 frames each); 60 fps is slightly silkier on the workspace slide. The
default is 0 (uncapped, 60 fps here) for that smoothness; `fps = 30` saves some bar
CPU.

### Subsurfaces vs one surface with tight damage

| Scenario | Subsurfaces (bar / Hyprland) | Single surface (bar / Hyprland) |
|---|---|---|
| Flash, smooth edges | 52 / +689 ms/min | **51 / +550 ms/min** |
| Hover, per fade | 0.46 / 5.7 ms | 0.53 / 5.6 ms |
| Workspace slide, per switch | 0.71 / 9.6 ms | **0.64 / 7.8 ms** |
| Idle | 5.3 / +12 ms/min | **4.9 / ≈0 ms/min** |

Per-pill subsurfaces do keep each animation frame's upload to one ~100×22 pill. But
on Hyprland 0.57, a commit on any of 12 surfaces costs more compositor bookkeeping
than the full-surface path saves, because the damage rectangle is already that small.
Following the rule to keep the cheaper option, the single surface is the default.
Subsurfaces remain available as `animation.subsurfaces = true`.

### Build mode

ReleaseFast and ReleaseSmall cost the same CPU under the heaviest flash (115.8 vs
114.6 ms/min bar, within noise), because the time goes into syscalls and pixman, not
bar's own code. ReleaseSmall is 623 KB instead of 1.05 MB (stripped) and has
slightly lower RSS, so it is the recommended build.

### PipeWire

The native API costs about 330 KB of anonymous memory, 4 fds and about 3 ms of
startup. It adds no thread: the loop fd is in bar's epoll set,
`context.num-data-loops = 0`, and module-rt is off. It costs nothing while idle. No
fallback was needed.

### Startup (first frame at 33–39 ms)

Time is mostly fontconfig initialization inside `fcft_init` (~10 ms), opening two
fonts (~9 ms), warming the glyph cache (~5 ms), and the first battery read (~6 ms,
ACPI). PipeWire's three round trips take ~3 ms, and the first frame waits for them
so the volume is already shown.

## Limitations

* Workspaces show all of Hyprland's workspaces on every bar. There is no per-monitor
  filtering yet (one display today).
* No system tray (StatusNotifierItem); it's optional in the spec and not implemented.
* An output scale change triggers a full rebuild (fonts at the new scale). Mixed-scale
  multi-monitor setups render at the largest scale.

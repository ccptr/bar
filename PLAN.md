# bar — plan

A single-threaded, event-driven Wayland status bar for Hyprland, written in Zig 0.17.1.
It replaces Waybar ("Ember" theme) on a 2-core Kaby Lake laptop. Efficiency comes first,
looks second.

## Architecture

```
            +-------------------------- one epoll loop (main thread only) ----------------------+
 fds:       | wayland | hypr socket2 | signalfd | clock timerfd | sched timerfd | flash timerfd   |
            | rtnetlink | genl(nl80211, on demand) | uevent netlink | sd-bus (system) | pw loop fd   |
            +----------------------------------------------------------------------------------+
                  |                          |
             sources update ---> module state (last string + state per module)
                                       |
                              changed? -> mark dirty -> flush():
                                  layout (only if a width changed)
                                  render dirty pills into their own surface buffer
                                  damage_buffer(rect) + commit, once per surface per flush
                                       |
                           animations? -> wl_surface.frame callback chain, stops when idle
```

* `src/main.zig`: argument parsing, the epoll loop, signal handling (SIGTERM/SIGINT exit,
  SIGUSR2 reload, SIGCHLD reaping), and the reload sequence.
* `src/config.zig`: the `Config` struct. Its defaults are the Ember theme. It is parsed
  from ZON with `std.zon.parse.fromSlice`, then the colors and format strings are
  resolved and compiled. This file is pure logic and is tested.
* `src/format.zig`: compiles format strings into tokens (literal, placeholder, color
  span). At runtime, formatting copies tokens into a fixed codepoint buffer.
* `src/render.zig`: pixman canvas, the fcft glyph table (pre-warmed codepoint to
  glyph pointer), precomputed A8 corner masks, pill and text drawing, and solid colors
  as 1×1 repeating bits images. Changing a color only rewrites one pixel, with no
  allocation.
* `src/wl.zig`: registry, outputs, layer surface, subsurfaces, viewporter, shm pool with
  two buffers per surface, the pointer (enter/motion/leave/button/axis_value120), and
  cursor-shape.
* `src/anim.zig`: easing LUTs, integer premultiplied ARGB lerp, interruptible tweens,
  frame pacing (fps cap), and the flash phase machine. Pure logic, tested.
* `src/modules/*.zig`: workspaces and submap (Hyprland IPC), clock, network and vpn
  (rtnetlink and nl80211), battery (uevent plus a slow read), cpu and memory (`/proc`),
  volume (PipeWire), backlight (uevent plus logind over sd-bus), and power profile
  (sd-bus).
* `src/pw.c`: a thin C shim over libpipewire. PipeWire's API is `static inline` vtable
  macros that translate-c can't handle. It exposes `bar_pw_*` functions plus one
  callback.

### Surfaces

Each output has one layer surface (the main surface: ink background, bottom border,
non-pill modules such as the clock). Each pill is a desync `wl_subsurface` with two
fixed-size shm buffers (allocated at load at the maximum width) cropped by
`wp_viewport`. A width change then never reallocates a buffer or creates a wl_buffer.
A pill update sends only that pill's buffer. The main surface is sent once, plus clock
ticks.
A config switch (`animation.subsurfaces`) chooses between this and drawing everything
into the main surface with tight damage, so the two approaches can be measured against
each other. **Outcome (phase 5):** the single surface measured cheaper on Hyprland 0.57
(flash +550 vs +689 ms/min, workspace slide 7.8 vs 9.6 ms), so it is the default. See
the README.

### Buffers

Each surface has two buffers from one memfd pool. The renderer uses the most recent
buffer if the compositor has released it, so no copy is needed. Otherwise it uses the
other buffer and first copies forward the stale bounding box. Only the rectangles drawn
are passed to `damage_buffer`.

### Timers

* The clock uses a timerfd on `CLOCK_REALTIME` with `TFD_TIMER_ABSTIME |
  TFD_TIMER_CANCEL_ON_SET`, armed for the next minute boundary.
* One scheduler timerfd on `CLOCK_MONOTONIC` serves every polling module (cpu 10 s,
  memory 30 s, wifi signal 30 s, battery 60 s). Deadlines are aligned to multiples of
  their interval, so they coalesce into shared wakeups.
* The flash timerfd fires every half-cycle while a flash tier is active and is
  disarmed otherwise.
* Frame callbacks drive animations only while a tween is running.

## Build order (phases, a commit after each)

1. Layer surface, shm double-buffering, fcft with a warm cache, pills, the clock, and
   ZON config with format compilation.
2. Hyprland IPC (workspaces, submap) and pointer input (hover hit-test, clicks, scroll,
   spawning).
3. Netlink: rtnetlink for vpn/network and generic netlink for nl80211, plus uevent
   battery with the flash, cpu, and memory.
4. PipeWire volume, backlight (uevent plus logind SetBrightness), and power profiles
   over D-Bus.
5. The animation engine (frame callbacks, subsurfaces, easing LUTs) and all transitions.
   Measured before and after.
6. Measurements (idle, flash in three modes, transitions, RSS, startup), cleanup, and
   the README.

During development, the bar runs next to Waybar with `-c dev.zon`, which sets
`position = .bottom` and `exclusive = false`. Waybar and the Hyprland config are not
touched.

## Risks

* **PipeWire**: `pw_context` may start a data-loop thread and load modules that cost
  RSS. Mitigations: a minimal context (no `module-rt`), checking `/proc/<pid>/task`,
  and measuring RSS. If it's too heavy, report numbers before falling back.
* **nl80211**: generic netlink family resolution and the nested `STA_INFO`
  attributes. The SSID comes from `NL80211_CMD_GET_INTERFACE` (`NL80211_ATTR_SSID`),
  and the signal from `GET_STATION`. Queries are on demand (link change, 30 s), and the
  socket is opened per query, so no fd sits in the poll set.
* **The ACPI battery cost**: never read sysfs on the flash timer. The values come from
  the uevent payload where possible (the kernel has already read them), plus one read
  every 60 s.
* **Allocation discipline**: libwayland, fcft, and sd-bus allocate internally (proxies,
  messages). The Debug counting allocator covers our own allocations. Third-party
  allocations are kept off the per-frame path: no new wl_buffers, no new solid images,
  no rasterizing.
* **Frame callbacks without damage**: the fps cap re-requests a callback with an empty
  commit. Hyprland must still deliver it. This needs to be verified.
* **Zig 0.17 std churn**: `main(std.process.Init.Minimal)` avoids `Io.Threaded`. Syscalls
  go through `std.os.linux` directly.

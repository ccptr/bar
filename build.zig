const std = @import("std");

/// Protocols compiled into the bar. Every XML comes from ./protocols (pinned copies),
/// never from /usr/share.
const protocols = [_][]const u8{
    "wlr-layer-shell-unstable-v1",
    "xdg-shell",
    "viewporter",
    "cursor-shape-v1",
    "tablet-v2",
};

const system_libs = [_][]const u8{
    "wayland-client",
    "pixman-1",
    "fcft",
    "libsystemd",
    "libpipewire-0.3",
};

pub fn build(b: *std.Build) void {
    // `-Dtarget` / `-Dcpu=native` come from standardTargetOptions.
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const count_allocs = b.option(bool, "count-allocs", "Count allocations and assert none happen between loads (default: on in Debug)") orelse (optimize == .debug);

    const options = b.addOptions();
    options.addOption(bool, "count_allocs", count_allocs);

    // ---- wayland-scanner: client-header + private-code for each protocol ----
    const c_header = b.addWriteFiles();
    var includes: std.ArrayList(u8) = .empty;
    includes.appendSlice(b.allocator,
        \\#define _GNU_SOURCE
        \\#include <time.h>
        \\#include <signal.h>
        \\#include <wayland-client.h>
        \\#include <pixman.h>
        \\#include <fcft/fcft.h>
        \\#include <systemd/sd-bus.h>
        \\#include <spawn.h>
        \\#include <malloc.h>
        \\#include "pw.h"
        \\
    ) catch @panic("OOM");

    var gen_dirs: [protocols.len]std.Build.LazyPath = undefined;
    var gen_code: [protocols.len]std.Build.LazyPath = undefined;
    for (protocols, 0..) |name, i| {
        const xml = b.path(b.fmt("protocols/{s}.xml", .{name}));

        const hdr = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        hdr.addFileArg(xml);
        const h = hdr.addOutputFileArg(b.fmt("{s}-client-protocol.h", .{name}));
        gen_dirs[i] = h.dirname();

        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        gen_code[i] = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{name}));

        includes.appendSlice(b.allocator, b.fmt("#include \"{s}-client-protocol.h\"\n", .{name})) catch @panic("OOM");
    }
    const c_h = c_header.add("c.h", includes.items);

    const translate = b.addTranslateC(.{
        .root_source_file = c_h,
        .target = target,
        .optimize = optimize,
    });
    for (gen_dirs) |d| translate.addIncludePath(d);
    translate.addIncludePath(b.path("src"));
    for (system_libs) |lib| translate.linkSystemLibrary(lib, .{});

    const c_mod = translate.createModule();

    const strip = b.option(bool, "strip", "Strip debug info (default: on in release builds)") orelse (optimize != .debug);
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    root.addOptions("build_options", options);
    root.addAnonymousImport("example_zon", .{ .root_source_file = b.path("config.example.zon") });
    for (system_libs) |lib| root.linkSystemLibrary(lib, .{});
    for (gen_code) |code| root.addCSourceFile(.{ .file = code, .flags = &.{"-std=c11"} });
    for (gen_dirs) |d| root.addIncludePath(d);
    root.addIncludePath(b.path("src"));
    root.addCSourceFile(.{ .file = b.path("src/pw.c"), .flags = &.{ "-std=gnu11", "-O2", "-Wall" } });

    const exe = b.addExecutable(.{ .name = "bar", .root_module = root });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the bar").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = root });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}

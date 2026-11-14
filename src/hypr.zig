//! Hyprland IPC. socket2 delivers events (one per line); the request socket answers
//! queries (`j/workspaces`) and dispatches (`dispatch hl.dsp.focus({ workspace = 3 })`).
//! No hyprctl processes.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const json = @import("json.zig");

pub const Event = union(enum) {
    /// Active workspace changed (workspacev2 / focusedmonv2): id.
    active: i32,
    /// Something structural changed (windows, workspaces): re-query j/workspaces.
    refresh,
    /// A window wants attention: address (hex without 0x).
    urgent: []const u8,
    /// Submap entered ("" = left).
    submap: []const u8,
    ignore,
};

fn parseId(s: []const u8) ?i32 {
    return std.fmt.parseInt(i32, s, 10) catch null;
}

/// Parse one socket2 line ("event>>data"). Pure; allocation-free.
pub fn parseEvent(line: []const u8) Event {
    const sep = std.mem.indexOf(u8, line, ">>") orelse return .ignore;
    const name = line[0..sep];
    const data = line[sep + 2 ..];
    const eq = std.mem.eql;
    // Hot path: the most frequent events are window titles; reject on the first byte.
    if (name.len == 0) return .ignore;
    switch (name[0]) {
        'w' => {
            if (eq(u8, name, "workspacev2")) {
                const comma = std.mem.indexOfScalar(u8, data, ',') orelse return .ignore;
                return .{ .active = parseId(data[0..comma]) orelse return .ignore };
            }
            return .ignore; // workspace (v1), windowtitle, windowtitlev2
        },
        'f' => {
            if (eq(u8, name, "focusedmonv2")) {
                const comma = std.mem.indexOfScalar(u8, data, ',') orelse return .ignore;
                return .{ .active = parseId(data[comma + 1 ..]) orelse return .ignore };
            }
            return .ignore;
        },
        'o' => return if (eq(u8, name, "openwindow")) .refresh else .ignore,
        'c' => {
            if (eq(u8, name, "closewindow") or eq(u8, name, "createworkspacev2")) return .refresh;
            return .ignore;
        },
        'd' => return if (eq(u8, name, "destroyworkspacev2")) .refresh else .ignore,
        'm' => {
            if (eq(u8, name, "movewindowv2") or eq(u8, name, "moveworkspacev2")) return .refresh;
            return .ignore;
        },
        'r' => return if (eq(u8, name, "renameworkspace")) .refresh else .ignore,
        'u' => return if (eq(u8, name, "urgent")) .{ .urgent = data } else .ignore,
        's' => return if (eq(u8, name, "submap")) .{ .submap = data } else .ignore,
        else => return .ignore,
    }
}

pub fn socketDir(buf: []u8) ?[]const u8 {
    const rt = sys.env("XDG_RUNTIME_DIR") orelse return null;
    const sig = sys.env("HYPRLAND_INSTANCE_SIGNATURE") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/hypr/{s}", .{ rt, sig }) catch null;
}

fn connectUnix(path: []const u8, nonblock: bool) !sys.fd_t {
    var flags: u32 = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    if (nonblock) flags |= linux.SOCK.NONBLOCK;
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, flags, 0)));
    errdefer sys.close(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    const rc = linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un));
    switch (sys.errnoOf(rc)) {
        .SUCCESS, .INPROGRESS => {},
        else => return error.Connect,
    }
    return fd;
}

/// Request-socket round trip into `out`. Blocking with a short receive timeout:
/// Hyprland replies in well under a millisecond.
pub fn request(dir: []const u8, cmd: []const u8, out: []u8) ![]u8 {
    var pbuf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/.socket.sock", .{dir});
    const fd = try connectUnix(path, false);
    defer sys.close(fd);
    const tv: linux.timeval = .{ .sec = 0, .usec = 300_000 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
    try sys.writeAll(fd, cmd);
    var n: usize = 0;
    while (n < out.len) {
        const rc = linux.read(fd, out.ptr + n, out.len - n);
        switch (sys.errnoOf(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    return out[0..n];
}

/// socket2 reader: accumulates bytes and yields complete lines.
pub const Reader = struct {
    fd: sys.fd_t = -1,
    buf: [16384]u8 = undefined,
    len: usize = 0,

    pub fn connect(self: *Reader, dir: []const u8) !void {
        var pbuf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, "{s}/.socket2.sock", .{dir});
        self.fd = try connectUnix(path, true);
        self.len = 0;
    }

    pub fn close(self: *Reader) void {
        sys.close(self.fd);
        self.fd = -1;
    }

    /// Read what is available. Returns false on EOF (Hyprland went away).
    pub fn fill(self: *Reader) bool {
        while (true) {
            if (self.len == self.buf.len) self.len = 0; // a line longer than 16 KiB: drop it
            const rc = linux.read(self.fd, self.buf[self.len..].ptr, self.buf.len - self.len);
            switch (sys.errnoOf(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    self.len += rc;
                },
                .INTR => continue,
                else => return true, // EAGAIN
            }
        }
    }

    /// Iterate complete lines, then compact the remainder.
    pub fn lines(self: *Reader, ctx: anytype, comptime onLine: fn (@TypeOf(ctx), []const u8) void) void {
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.buf[0..self.len], start, '\n')) |nl| {
            onLine(ctx, self.buf[start..nl]);
            start = nl + 1;
        }
        const rest = self.len - start;
        if (rest > 0 and start > 0) std.mem.copyForwards(u8, self.buf[0..rest], self.buf[start..self.len]);
        self.len = rest;
    }
};

pub const WsInfo = struct {
    id: i32,
    windows: u16,
};

/// Parse `j/workspaces` into `out`; returns the count.
pub fn parseWorkspaces(reply: []const u8, out: []WsInfo) usize {
    var it = json.ArrayIter.init(reply);
    var n: usize = 0;
    while (it.next()) |o| {
        if (n == out.len) break;
        const id = o.int("id") orelse continue;
        out[n] = .{ .id = @intCast(id), .windows = @intCast(@max(0, @min(o.int("windows") orelse 0, 65535))) };
        n += 1;
    }
    return n;
}

/// Find the workspace id of a window address in `j/clients`.
pub fn workspaceOfWindow(reply: []const u8, addr: []const u8) ?i32 {
    var it = json.ArrayIter.init(reply);
    while (it.next()) |o| {
        const a = o.str("address") orelse continue;
        const hex = if (std.mem.startsWith(u8, a, "0x")) a[2..] else a;
        const want = if (std.mem.startsWith(u8, addr, "0x")) addr[2..] else addr;
        if (std.mem.eql(u8, hex, want)) {
            const ws = o.obj("workspace") orelse return null;
            return @intCast(ws.int("id") orelse return null);
        }
    }
    return null;
}

test "parse socket2 events" {
    try std.testing.expectEqual(Event{ .active = 3 }, parseEvent("workspacev2>>3,3"));
    try std.testing.expectEqual(Event.ignore, parseEvent("workspace>>3"));
    try std.testing.expectEqual(Event{ .active = 2 }, parseEvent("focusedmonv2>>eDP-1,2"));
    try std.testing.expectEqual(Event.refresh, parseEvent("openwindow>>55eff3a89d70,1,foot,~"));
    try std.testing.expectEqual(Event.refresh, parseEvent("closewindow>>55eff3a89d70"));
    try std.testing.expectEqual(Event.refresh, parseEvent("movewindowv2>>55eff3a89d70,4,4"));
    try std.testing.expectEqual(Event.refresh, parseEvent("createworkspacev2>>6,6"));
    try std.testing.expectEqual(Event.refresh, parseEvent("destroyworkspacev2>>6,6"));
    try std.testing.expectEqual(Event.ignore, parseEvent("windowtitlev2>>55eff3a89d70,◐ PROMPT.md"));
    try std.testing.expectEqual(Event.ignore, parseEvent("activewindow>>Alacritty,x"));
    try std.testing.expectEqual(Event.ignore, parseEvent("garbage"));
    try std.testing.expectEqualStrings("resize", parseEvent("submap>>resize").submap);
    try std.testing.expectEqualStrings("", parseEvent("submap>>").submap);
    try std.testing.expectEqualStrings("55eff3a89d70", parseEvent("urgent>>55eff3a89d70").urgent);
    try std.testing.expectEqual(Event.ignore, parseEvent("workspacev2>>x,y"));
}

test "parse workspaces and clients" {
    var out: [8]WsInfo = undefined;
    const n = parseWorkspaces(
        \\[{"id": 1, "name": "1", "windows": 2}, {"id": 4, "name": "4", "windows": 0}]
    , &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(WsInfo{ .id = 4, .windows = 0 }, out[1]);
    const clients =
        \\[{"address": "0x55eff3ab8ae0", "workspace": {"id": 3, "name": "3"}},
        \\ {"address": "0x55eff3a89d70", "workspace": {"id": 1, "name": "1"}}]
    ;
    try std.testing.expectEqual(@as(?i32, 1), workspaceOfWindow(clients, "55eff3a89d70"));
    try std.testing.expectEqual(@as(?i32, null), workspaceOfWindow(clients, "deadbeef"));
}

test "line reader splits and keeps partial lines" {
    var r: Reader = .{};
    const Ctx = struct {
        got: [4][]const u8 = undefined,
        n: usize = 0,
        fn on(self: *@This(), l: []const u8) void {
            self.got[self.n] = l;
            self.n += 1;
        }
    };
    var cx: Ctx = .{};
    const data = "a>>1\nb>>2\nc>>";
    @memcpy(r.buf[0..data.len], data);
    r.len = data.len;
    r.lines(&cx, Ctx.on);
    try std.testing.expectEqual(@as(usize, 2), cx.n);
    try std.testing.expectEqualStrings("b>>2", cx.got[1]);
    try std.testing.expectEqualStrings("c>>", r.buf[0..r.len]);
}

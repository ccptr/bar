//! Disk activity from /sys/class/block/<dev>/stat (fd kept open, pread per poll).
//! The pill shows utilization (share of wall time the device had I/O in flight, like
//! iostat's %util); while hovered it switches to `format_hover`, which adds read/write
//! throughput and the average I/O latency (await) over the last interval.
const std = @import("std");
const linux = std.os.linux;
const format = @import("../format.zig");
const sys = @import("../sys.zig");
const M = @import("../module.zig");
const stat = @import("stat.zig");

pub const State = struct {
    fd: sys.fd_t = -1,
    prev: Sample = .{},
    prev_ms: u64 = 0,
    has_prev: bool = false,
    rates: Rates = .{},
    /// Pointer is over the module: render `format_hover`.
    hovered: bool = false,
};

/// Cumulative counters from the stat file (Documentation/block/stat.rst).
pub const Sample = struct {
    rd_ios: u64 = 0,
    rd_sectors: u64 = 0,
    rd_ticks: u64 = 0,
    wr_ios: u64 = 0,
    wr_sectors: u64 = 0,
    wr_ticks: u64 = 0,
    io_ticks: u64 = 0,
};

pub const Rates = struct {
    usage: u8 = 0,
    read_bps: u64 = 0,
    write_bps: u64 = 0,
    /// Average time per completed read/write, in microseconds (0 when idle).
    latency_us: u64 = 0,
};

/// "rd_ios rd_merges rd_sectors rd_ticks wr_ios wr_merges wr_sectors wr_ticks
/// in_flight io_ticks time_in_queue [discard... flush...]".
pub fn parse(buf: []const u8) ?Sample {
    var it = std.mem.tokenizeAny(u8, buf, " \t\n");
    var v: [10]u64 = undefined;
    for (&v) |*x| x.* = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    return .{
        .rd_ios = v[0],
        .rd_sectors = v[2],
        .rd_ticks = v[3],
        .wr_ios = v[4],
        .wr_sectors = v[6],
        .wr_ticks = v[7],
        .io_ticks = v[9],
    };
}

/// Rates between two samples `dt_ms` apart. Counter wraps read as zero for one interval.
pub fn rates(prev: Sample, cur: Sample, dt_ms: u64) Rates {
    if (dt_ms == 0) return .{};
    const busy = cur.io_ticks -| prev.io_ticks;
    const ios = (cur.rd_ios -| prev.rd_ios) + (cur.wr_ios -| prev.wr_ios);
    const ticks = (cur.rd_ticks -| prev.rd_ticks) + (cur.wr_ticks -| prev.wr_ticks);
    return .{
        .usage = @intCast(@min(100, (busy * 100 + dt_ms / 2) / dt_ms)),
        // Sectors are always 512 bytes in this file, whatever the device's block size.
        .read_bps = (cur.rd_sectors -| prev.rd_sectors) * 512 * 1000 / dt_ms,
        .write_bps = (cur.wr_sectors -| prev.wr_sectors) * 512 * 1000 / dt_ms,
        .latency_us = if (ios == 0) 0 else (ticks * 1000 + ios / 2) / ios,
    };
}

/// "0B", "512B", "9.5K", "120K", "1.0M", "3.4G": at most 4 cells (1024-based).
pub fn putBytes(out: *format.Text, bytes: u64, c: ?u32) void {
    const units = "BKMGT";
    // Smallest unit in which the value rounds to at most 999.
    var u: usize = 0;
    var div: u64 = 1;
    while (u + 1 < units.len and bytes * 10 >= 9995 * div) : (u += 1) div *= 1024;
    const tenths = (bytes * 10 + div / 2) / div;
    if (u > 0 and tenths < 100) {
        out.putInt(@intCast(tenths / 10), c);
        out.putColored('.', c);
        out.putColored(@intCast('0' + tenths % 10), c);
    } else {
        out.putInt(@intCast(@min((bytes + div / 2) / div, 999)), c);
    }
    out.putColored(units[u], c);
}

/// Milliseconds: "0", "0.08", "2.5", "14" (at most 4 cells; values over 9999 clamp).
pub fn putLatency(out: *format.Text, us: u64, c: ?u32) void {
    if (us == 0) return out.putInt(0, c);
    if (us < 995) {
        const h = (us + 5) / 10; // hundredths of a ms
        out.putColored('0', c);
        out.putColored('.', c);
        out.put2(@intCast(h), c);
    } else if (us < 9950) {
        const t = (us + 50) / 100; // tenths of a ms
        out.putInt(@intCast(t / 10), c);
        out.putColored('.', c);
        out.putColored(@intCast('0' + t % 10), c);
    } else {
        out.putInt(@intCast(@min((us + 500) / 1000, 9999)), c);
    }
}

// ---------------------------------------------------------------- device lookup

const max_name = 64;

/// Path buffer: "/sys/class/block/" ++ name ++ suffix, NUL-terminated.
fn sysPath(buf: []u8, name: []const u8, suffix: []const u8) ?[*:0]const u8 {
    const s = std.mem.printSentinel(buf, "/sys/class/block/{s}{s}", .{ name, suffix }, 0) catch return null;
    return s.ptr;
}

fn exists(path: [*:0]const u8) bool {
    return linux.errno(linux.faccessat(linux.AT.FDCWD, path, linux.F_OK, 0)) == .SUCCESS;
}

fn readlinkZ(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const rc = linux.readlink(path, buf.ptr, buf.len);
    if (linux.errno(rc) != .SUCCESS or rc == buf.len) return null;
    return buf[0..rc];
}

/// First directory entry (not "." / "..") accepted by `keep`, copied into `out`.
fn firstEntry(path: [*:0]const u8, out: []u8, keep: *const fn ([]const u8) bool) ?[]const u8 {
    const fd: sys.fd_t = @intCast(sys.check(linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0)) catch return null);
    defer sys.close(fd);
    var buf: [2048]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
        var off: usize = 0;
        while (off < rc) {
            const d: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
            const name_ptr: [*:0]const u8 = @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.span(name_ptr);
            off += d.reclen;
            if (name[0] == '.' or !keep(name) or name.len > out.len) continue;
            @memcpy(out[0..name.len], name);
            return out[0..name.len];
        }
    }
}

fn any(_: []const u8) bool {
    return true;
}

/// Whole disks worth showing when nothing better is known.
fn physical(name: []const u8) bool {
    for ([_][]const u8{ "loop", "ram", "zram", "sr", "fd", "dm-", "md", "nbd" }) |p|
        if (std.mem.startsWith(u8, name, p)) return false;
    return true;
}

/// Follow a partition to its disk and a stacked device (dm-crypt, LVM) to the first
/// device below it, until a whole physical disk is reached.
fn toDisk(name0: []const u8, out: *[max_name]u8) ?[]const u8 {
    if (name0.len > out.len) return null;
    std.mem.copyForwards(u8, out, name0);
    var name: []const u8 = out[0..name0.len];
    var pbuf: [256]u8 = undefined;
    var lbuf: [512]u8 = undefined;
    var tmp: [max_name]u8 = undefined;
    for (0..8) |_| {
        if (exists(sysPath(&pbuf, name, "/partition") orelse return null)) {
            // /sys/class/block/sda2 -> ../../devices/.../sda/sda2: the disk is the parent.
            const link = readlinkZ(sysPath(&pbuf, name, "") orelse return null, &lbuf) orelse return null;
            var it = std.mem.splitBackwardsScalar(u8, link, '/');
            _ = it.next();
            const parent = it.next() orelse return null;
            if (parent.len > out.len) return null;
            std.mem.copyForwards(u8, out, parent);
            name = out[0..parent.len];
            continue;
        }
        const slave = firstEntry(sysPath(&pbuf, name, "/slaves") orelse return null, &tmp, any) orelse return name;
        @memcpy(out[0..slave.len], slave);
        name = out[0..slave.len];
    }
    return name;
}

/// Block device name (e.g. "sda2", "dm-0") of the filesystem mounted on "/".
fn rootSource(out: *[max_name]u8) ?[]const u8 {
    const fd = sys.openRead("/proc/self/mounts") catch return null;
    defer sys.close(fd);
    // Stream lines; the last "/" entry is the one on top.
    var buf: [4096]u8 = undefined;
    var have: usize = 0;
    var found: ?[]const u8 = null;
    var src_buf: [256]u8 = undefined;
    while (true) {
        const n = sys.read(fd, buf[have..]) catch return null;
        const eof = n == 0;
        have += n;
        var line: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..have], line, '\n')) |nl| : (line = nl + 1) {
            var it = std.mem.tokenizeScalar(u8, buf[line..nl], ' ');
            const src = it.next() orelse continue;
            const mnt = it.next() orelse continue;
            if (!std.mem.eql(u8, mnt, "/") or src.len >= src_buf.len) continue;
            @memcpy(src_buf[0..src.len], src);
            found = src_buf[0..src.len];
        }
        if (line == 0 and have == buf.len) return null; // absurdly long line
        std.mem.copyForwards(u8, &buf, buf[line..have]);
        have -= line;
        if (eof) break;
    }
    const src = found orelse return null;
    if (!std.mem.startsWith(u8, src, "/dev/")) return null;
    // /dev/mapper/luks-… and /dev/disk/by-*/… are symlinks to ../dm-0, ../../sda2.
    var zbuf: [257]u8 = undefined;
    const z = std.mem.printSentinel(&zbuf, "{s}", .{src}, 0) catch return null;
    var lbuf: [256]u8 = undefined;
    const target = readlinkZ(z.ptr, &lbuf) orelse src;
    const base = target[(std.mem.lastIndexOfScalar(u8, target, '/') orelse return null) + 1 ..];
    if (base.len == 0 or base.len > out.len) return null;
    @memcpy(out[0..base.len], base);
    return out[0..base.len];
}

/// The configured device as given ("/dev/" already stripped), else the disk under "/", else the first physical disk.
fn resolveDevice(configured: ?[]const u8, out: *[max_name]u8) ?[]const u8 {
    if (configured) |d| {
        if (d.len > out.len) return null;
        @memcpy(out[0..d.len], d);
        return out[0..d.len];
    }
    var src: [max_name]u8 = undefined;
    if (rootSource(&src)) |s| if (toDisk(s, out)) |d| return d;
    return firstEntry("/sys/block", out, physical);
}

// ---------------------------------------------------------------- module

pub fn start(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.disk;
    var nbuf: [max_name]u8 = undefined;
    var pbuf: [256]u8 = undefined;
    const name = resolveDevice(m.spec.spec.disk.device, &nbuf) orelse {
        sys.warn("disk: no block device found (set disk.device)", .{});
        return m.setAvailable(ctx, false);
    };
    const path = sysPath(&pbuf, name, "/stat") orelse return m.setAvailable(ctx, false);
    s.fd = sys.openRead(path) catch {
        sys.warn("disk: cannot open {s}", .{std.mem.span(path)});
        return m.setAvailable(ctx, false);
    };
    sys.info("disk: watching {s}", .{name});
    poll(m, ctx);
}

pub fn stop(m: *M.Module) void {
    sys.close(m.st.disk.fd);
    m.st.disk.fd = -1;
}

pub fn poll(m: *M.Module, ctx: *const M.Ctx) void {
    const s = &m.st.disk;
    if (s.fd < 0) return;
    var buf: [256]u8 = undefined;
    const data = sys.preadAll(s.fd, &buf) catch return;
    const cur = parse(data) orelse return;
    const now = sys.monotonicMs();
    if (s.has_prev) s.rates = rates(s.prev, cur, now -| s.prev_ms);
    s.prev = cur;
    s.prev_ms = now;
    s.has_prev = true;
    render(m, ctx);
}

/// Pointer entered/left: switch formats with the last measured values.
pub fn hover(m: *M.Module, ctx: *const M.Ctx, h: bool) void {
    if (m.st.disk.hovered == h) return;
    m.st.disk.hovered = h;
    if (m.st.disk.fd >= 0) render(m, ctx);
}

const Fill = struct {
    icon: u21,
    r: Rates,
    pub fn placeholder(self: Fill, id: u8, out: *format.Text, col: ?u32) void {
        switch (id) {
            0 => out.putColored(self.icon, col),
            1 => out.putInt(self.r.usage, col),
            2 => putBytes(out, self.r.read_bps, col),
            3 => putBytes(out, self.r.write_bps, col),
            else => putLatency(out, self.r.latency_us, col),
        }
    }
};

pub fn render(m: *M.Module, ctx: *const M.Ctx) void {
    const sp = &m.spec.spec.disk;
    const s = &m.st.disk;
    var t: format.Text = .{};
    format.expand(if (s.hovered) sp.format_hover else sp.format, &t, Fill{ .icon = sp.icon, .r = s.rates });
    m.setText(ctx, &t);
    const fg = stat.stateColor(s.rates.usage, sp.warning, sp.critical, m.style().fg, sp.color_warning, sp.color_critical);
    m.setFg(ctx, fg, ctx.anim.state_color);
}

// ---------------------------------------------------------------- tests

fn expectText(expected: []const u8, comptime f: anytype, v: u64) !void {
    var t: format.Text = .{};
    f(&t, v, null);
    var got: [16]u8 = undefined;
    for (t.slice(), 0..) |cp, i| got[i] = @intCast(cp);
    try std.testing.expectEqualStrings(expected, got[0..t.len]);
}

test "parse block stat" {
    const s = "  294  174  2080  1051  10  3  80  40  0  1058  1051  0  0  0  0  0  0\n";
    const x = parse(s).?;
    try std.testing.expectEqual(@as(u64, 294), x.rd_ios);
    try std.testing.expectEqual(@as(u64, 2080), x.rd_sectors);
    try std.testing.expectEqual(@as(u64, 1051), x.rd_ticks);
    try std.testing.expectEqual(@as(u64, 10), x.wr_ios);
    try std.testing.expectEqual(@as(u64, 80), x.wr_sectors);
    try std.testing.expectEqual(@as(u64, 40), x.wr_ticks);
    try std.testing.expectEqual(@as(u64, 1058), x.io_ticks);
    try std.testing.expectEqual(@as(?Sample, null), parse("1 2 3"));
}

test "rates" {
    const a: Sample = .{ .rd_ios = 100, .rd_sectors = 1000, .rd_ticks = 50, .wr_ios = 10, .wr_sectors = 0, .wr_ticks = 5, .io_ticks = 1000 };
    const b: Sample = .{ .rd_ios = 300, .rd_sectors = 1000 + 2048 * 10, .rd_ticks = 70, .wr_ios = 210, .wr_sectors = 4096 * 10, .wr_ticks = 85, .io_ticks = 3500 };
    const r = rates(a, b, 10_000);
    try std.testing.expectEqual(@as(u8, 25), r.usage);
    try std.testing.expectEqual(@as(u64, 1024 * 1024), r.read_bps);
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), r.write_bps);
    try std.testing.expectEqual(@as(u64, 250), r.latency_us); // 100 ms over 400 I/Os
    try std.testing.expectEqual(Rates{}, rates(a, a, 0));
    try std.testing.expectEqual(@as(u64, 0), rates(a, a, 1000).latency_us);
    // Counter wrap: no underflow.
    try std.testing.expectEqual(@as(u8, 0), rates(b, a, 1000).usage);
}

test "byte and latency text" {
    try expectText("0B", putBytes, 0);
    try expectText("512B", putBytes, 512);
    try expectText("999B", putBytes, 999);
    try expectText("1.0K", putBytes, 1000);
    try expectText("9.5K", putBytes, 9728);
    try expectText("120K", putBytes, 120 * 1024);
    try expectText("999K", putBytes, 999 * 1024);
    try expectText("1.0M", putBytes, 1000 * 1024);
    try expectText("3.4G", putBytes, 3 * 1024 * 1024 * 1024 + 400 * 1024 * 1024);
    try expectText("0", putLatency, 0);
    try expectText("0.08", putLatency, 80);
    try expectText("0.99", putLatency, 994);
    try expectText("1.0", putLatency, 995);
    try expectText("2.5", putLatency, 2500);
    try expectText("14", putLatency, 14_200);
    try expectText("9999", putLatency, 50_000_000);
}

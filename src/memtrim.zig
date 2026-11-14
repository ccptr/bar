//! Drop memory that only startup needed (a one-time cost, run after each load):
//!   1. malloc_trim(0): return freed heap (fontconfig's config parsing) to the kernel.
//!   2. MADV_DONTNEED on file mappings whose pages are all clean (Private_Dirty and
//!      Anonymous both 0): font files, fontconfig caches, and library code that only
//!      ran while loading fonts. Their contents equal the file, so this is lossless;
//!      anything touched again faults back in from the page cache. RSS afterwards is
//!      the steady-state working set.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const sys = @import("sys.zig");

pub const Stats = struct { mappings: usize = 0, kb: usize = 0 };

const Map = struct {
    start: usize = 0,
    end: usize = 0,
    file: bool = false,
    rss: usize = 0,
    dirty: usize = 0,
    anon: usize = 0,
    valid: bool = false,
};

fn flush(m: *Map, st: *Stats) void {
    if (!m.valid or !m.file or m.rss == 0 or m.dirty != 0 or m.anon != 0) return;
    if (sys.errnoOf(linux.madvise(@ptrFromInt(m.start), m.end - m.start, linux.MADV.DONTNEED)) == .SUCCESS) {
        st.mappings += 1;
        st.kb += m.rss;
    }
}

/// Parse "start-end perms off dev inode   path" header lines.
fn header(line: []const u8) ?Map {
    const dash = std.mem.indexOfScalar(u8, line, '-') orelse return null;
    const sp = std.mem.indexOfScalarPos(u8, line, dash, ' ') orelse return null;
    const start = std.fmt.parseInt(usize, line[0..dash], 16) catch return null;
    const end = std.fmt.parseInt(usize, line[dash + 1 .. sp], 16) catch return null;
    // Path: after 5 whitespace-separated fields.
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = it.next() orelse return .{ .start = start, .end = end, .valid = true };
    const path = it.rest();
    const file = path.len > 0 and path[0] == '/' and !std.mem.startsWith(u8, path, "/memfd:") and std.mem.indexOf(u8, path, "(deleted)") == null;
    return .{ .start = start, .end = end, .file = file, .valid = true };
}

/// Mapping header lines start with "start-end"; field lines start with "Name:".
fn isHeader(line: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
    const tok = line[0..end];
    return tok.len > 0 and tok[tok.len - 1] != ':' and std.mem.indexOfScalar(u8, tok, '-') != null;
}

fn field(line: []const u8, name: []const u8) ?usize {
    if (!std.mem.startsWith(u8, line, name)) return null;
    var it = std.mem.tokenizeScalar(u8, line[name.len..], ' ');
    return std.fmt.parseInt(usize, it.next() orelse return null, 10) catch null;
}

pub fn trim() Stats {
    _ = c.malloc_trim(0);
    var st: Stats = .{};
    const fd = sys.openRead("/proc/self/smaps") catch return st;
    defer sys.close(fd);
    // Stream the file; smaps can be large, so parse line by line from a fixed buffer.
    var buf: [8192]u8 = undefined;
    var len: usize = 0;
    var cur: Map = .{};
    while (true) {
        const n = sys.read(fd, buf[len..]) catch break;
        len += n;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..len], start, '\n')) |nl| {
            const line = buf[start..nl];
            start = nl + 1;
            if (isHeader(line)) {
                flush(&cur, &st);
                cur = header(line) orelse .{};
            } else if (field(line, "Rss:")) |v| {
                cur.rss = v;
            } else if (field(line, "Private_Dirty:")) |v| {
                cur.dirty = v;
            } else if (field(line, "Anonymous:")) |v| {
                cur.anon = v;
            }
        }
        if (start < len) std.mem.copyForwards(u8, buf[0 .. len - start], buf[start..len]);
        len -= start;
        if (n == 0) break;
    }
    flush(&cur, &st);
    return st;
}

test "smaps header parsing" {
    const m = header("7f1c2a000000-7f1c2a1e4000 r--p 00000000 00:1f 1234   /usr/share/fonts/TTF/x.ttf").?;
    try std.testing.expect(m.file);
    try std.testing.expectEqual(@as(usize, 0x7f1c2a000000), m.start);
    try std.testing.expect(!header("7ffd1000-7ffd2000 rw-p 00000000 00:00 0                          [stack]").?.file);
    try std.testing.expect(!header("7f00-7f10 rw-s 00000000 00:01 5 /memfd:bar-shm (deleted)").?.file);
    try std.testing.expect(!header("7f00-7f10 rw-p 00000000 00:00 0").?.file);
    try std.testing.expectEqual(@as(?usize, 1128), field("Rss:                1128 kB", "Rss:"));
    try std.testing.expect(isHeader("7f1c2a000000-7f1c2a1e4000 r--p 00000000 00:1f 1234   /x"));
    try std.testing.expect(!isHeader("Rss:                1128 kB"));
    try std.testing.expect(!isHeader("VmFlags: rd mr mw me"));
}

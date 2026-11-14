//! A tiny allocation-free JSON scanner, just enough for Hyprland's IPC replies:
//! iterate the objects of a top-level array and read their scalar fields.
const std = @import("std");

/// Skip whitespace.
fn ws(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and (s[j] == ' ' or s[j] == '\n' or s[j] == '\r' or s[j] == '\t')) j += 1;
    return j;
}

/// Index just past the JSON value starting at `i` (string, number, literal, object, array).
pub fn skipValue(s: []const u8, start: usize) usize {
    var i = ws(s, start);
    if (i >= s.len) return s.len;
    switch (s[i]) {
        '"' => return skipString(s, i),
        '{', '[' => {
            var depth: usize = 0;
            while (i < s.len) {
                switch (s[i]) {
                    '"' => {
                        i = skipString(s, i);
                        continue;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
                i += 1;
            }
            return s.len;
        },
        else => {
            while (i < s.len and s[i] != ',' and s[i] != '}' and s[i] != ']' and s[i] != '\n') i += 1;
            return i;
        },
    }
}

fn skipString(s: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i + 1;
    }
    return s.len;
}

/// An object: s[start..end] including braces.
pub const Object = struct {
    s: []const u8,

    /// Raw value of a top-level key (strings keep their quotes; see `str`).
    pub fn raw(self: Object, key: []const u8) ?[]const u8 {
        const s = self.s;
        if (s.len < 2 or s[0] != '{') return null;
        var i: usize = 1;
        while (true) {
            i = ws(s, i);
            if (i >= s.len or s[i] == '}') return null;
            if (s[i] != '"') return null;
            const kend = skipString(s, i);
            const k = s[i + 1 .. kend - 1];
            i = ws(s, kend);
            if (i >= s.len or s[i] != ':') return null;
            const vstart = ws(s, i + 1);
            const vend = skipValue(s, vstart);
            if (std.mem.eql(u8, k, key)) return s[vstart..vend];
            i = ws(s, vend);
            if (i < s.len and s[i] == ',') i += 1;
        }
    }

    pub fn int(self: Object, key: []const u8) ?i64 {
        const r = self.raw(key) orelse return null;
        return std.fmt.parseInt(i64, std.mem.trim(u8, r, " \t\r\n"), 10) catch null;
    }

    /// String value without quotes (escapes are left as-is; Hyprland names rarely have them).
    pub fn str(self: Object, key: []const u8) ?[]const u8 {
        const r = self.raw(key) orelse return null;
        if (r.len < 2 or r[0] != '"') return null;
        return r[1 .. r.len - 1];
    }

    pub fn obj(self: Object, key: []const u8) ?Object {
        const r = self.raw(key) orelse return null;
        if (r.len < 2 or r[0] != '{') return null;
        return .{ .s = r };
    }
};

/// Iterate objects in a top-level array (or a single top-level object).
pub const ArrayIter = struct {
    s: []const u8,
    i: usize,
    single: bool,

    pub fn init(s: []const u8) ArrayIter {
        const i = ws(s, 0);
        if (i < s.len and s[i] == '{') return .{ .s = s, .i = i, .single = true };
        return .{ .s = s, .i = if (i < s.len and s[i] == '[') i + 1 else s.len, .single = false };
    }

    pub fn next(self: *ArrayIter) ?Object {
        self.i = ws(self.s, self.i);
        if (self.i < self.s.len and self.s[self.i] == ',') self.i = ws(self.s, self.i + 1);
        if (self.i >= self.s.len or self.s[self.i] != '{') return null;
        const end = skipValue(self.s, self.i);
        const o: Object = .{ .s = self.s[self.i..end] };
        self.i = if (self.single) self.s.len else end;
        return o;
    }
};

test "iterate hyprland workspaces" {
    const src =
        \\[{
        \\    "id": 1,
        \\    "name": "1",
        \\    "monitor": "eDP-1",
        \\    "windows": 2,
        \\    "lastwindowtitle": "a \"quoted\" {title} [x]",
        \\    "ispersistent": false
        \\},{
        \\    "id": -98,
        \\    "name": "special:magic",
        \\    "windows": 0
        \\}]
    ;
    var it = ArrayIter.init(src);
    const a = it.next().?;
    try std.testing.expectEqual(@as(?i64, 1), a.int("id"));
    try std.testing.expectEqualStrings("eDP-1", a.str("monitor").?);
    try std.testing.expectEqual(@as(?i64, 2), a.int("windows"));
    try std.testing.expectEqual(@as(?i64, null), a.int("missing"));
    const b = it.next().?;
    try std.testing.expectEqual(@as(?i64, -98), b.int("id"));
    try std.testing.expectEqualStrings("special:magic", b.str("name").?);
    try std.testing.expect(it.next() == null);
}

test "single object and nested" {
    const src =
        \\{
        \\    "address": "0x55eff3ab8ae0",
        \\    "workspace": {
        \\        "id": 3,
        \\        "name": "3"
        \\    },
        \\    "title": "x"
        \\}
    ;
    var it = ArrayIter.init(src);
    const o = it.next().?;
    try std.testing.expectEqual(@as(?i64, 3), o.obj("workspace").?.int("id"));
    try std.testing.expectEqualStrings("x", o.str("title").?);
    try std.testing.expect(it.next() == null);
    var empty = ArrayIter.init("[]");
    try std.testing.expect(empty.next() == null);
}

//! Allocation counting (Debug builds): wraps the backing allocator and counts every
//! alloc/resize/remap. The main loop asserts the count does not change between loads.
const std = @import("std");
const build_options = @import("build_options");

pub const enabled = build_options.count_allocs;

pub const Counting = struct {
    backing: std.mem.Allocator,
    count: usize = 0,

    pub fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.backing.rawAlloc(len, alignment, ret);
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) self.count += 1;
        return self.backing.rawResize(mem, alignment, new_len, ret);
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) self.count += 1;
        return self.backing.rawRemap(mem, alignment, new_len, ret);
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(mem, alignment, ret);
    }
};

test "counting allocator counts" {
    var c: Counting = .{ .backing = std.testing.allocator };
    const a = c.allocator();
    const m = try a.alloc(u8, 10);
    a.free(m);
    try std.testing.expectEqual(@as(usize, 1), c.count);
}

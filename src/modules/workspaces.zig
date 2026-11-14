//! Workspaces (phase 2).
const render = @import("../render.zig");
const M = @import("../module.zig");
pub const State = struct {};
pub fn width(m: *const M.Module) i32 {
    _ = m;
    return 0;
}
pub fn maxWidth(m: *const M.Module, fonts: *const render.Fonts) i32 {
    _ = m;
    _ = fonts;
    return 0;
}
pub fn animating(m: *const M.Module) bool {
    _ = m;
    return false;
}
pub fn step(m: *M.Module, now: u32) bool {
    _ = m;
    _ = now;
    return false;
}
pub fn draw(m: *M.Module, paint: *render.Paint, fonts: *const render.Fonts, cv: render.Canvas, x: i32, y: i32, w: i32, h: i32, now: u32) void {
    _ = .{ m, paint, fonts, cv, x, y, w, h, now };
}
pub fn hover(m: *M.Module, ctx: *const M.Ctx, rel_x: ?i32) void {
    _ = .{ m, ctx, rel_x };
}
pub fn click(m: *M.Module, rel_x: i32) ?i32 {
    _ = .{ m, rel_x };
    return null;
}

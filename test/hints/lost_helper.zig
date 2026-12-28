const std = @import("std");

const Renderer = struct {
    arena: std.mem.Allocator,
    used: std.ArrayList(u32) = .empty,

    pub fn link(r: *Renderer, id: u32) !void {
        r.note(id);
    }

    fn note(r: *Renderer, id: u32) void {
        r.used.append(r.arena, id) catch {};
    }
};

// hint
//
// -        r.note(id);
// +        try r.note(id);
//
// -    fn note(r: *Renderer, id: u32) void {
// -        r.used.append(r.arena, id) catch {};
// +    fn note(r: *Renderer, id: u32) std.mem.Allocator.Error!void {
// +        try r.used.append(r.arena, id);

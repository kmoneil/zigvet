// What a call was to add to a list or a map its caller keeps, dropped with
// the call's failure where a caller could have been told (#140).
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The shape as it was found: a renderer that returns which attachments a
/// post uses, and leaves one out when memory runs out.
const Renderer = struct {
    arena: Allocator,
    attachments: std.ArrayList(u32) = .empty,
    /// What was drawn, to draw it once.
    drawn_cache: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn link(r: *Renderer, url: []const u8) Allocator.Error!void {
        r.noteAttachment(url);
    }

    fn image(r: *Renderer, url: []const u8) Allocator.Error!void {
        r.noteAttachment(url);
        r.drawn_cache.put(r.arena, @intCast(url.len), {}) catch {};
    }

    fn noteAttachment(r: *Renderer, url: []const u8) void {
        const id = std.fmt.parseInt(u32, url, 10) catch return;
        for (r.attachments.items) |seen| if (seen == id) return;
        r.attachments.append(r.arena, id) catch {};
    }
};

pub fn attachments(arena: Allocator, urls: []const []const u8) Allocator.Error![]const u32 {
    var r: Renderer = .{ .arena = arena };
    for (urls) |url| {
        try r.link(url);
        try r.image(url);
    }
    return r.attachments.items;
}

/// Where one was, to go back to: one way drops what the other way keeps.
pub const History = struct {
    gpa: Allocator,
    back: std.ArrayList(u32) = .empty,
    forward: std.ArrayList(u32) = .empty,

    pub fn visit(h: *History, at: u32) !void {
        try h.back.append(h.gpa, at);
        h.forward.clearRetainingCapacity();
    }

    pub fn goBack(h: *History, from: u32) !?u32 {
        const to = h.back.pop() orelse return null;
        h.forward.append(h.gpa, from) catch {};
        return to;
    }

    /// The row is made and its count is not.
    pub fn count(h: *History, counts: *std.AutoHashMapUnmanaged(u32, u32), at: u32) !void {
        const row = counts.getOrPut(h.gpa, at) catch return;
        row.value_ptr.* = if (row.found_existing) row.value_ptr.* + 1 else 1;
    }
};

/// Meant, and it says so; and room made ahead, with a `try` where it counts.
pub fn sweepLater(gpa: Allocator, candidates: *std.ArrayList(u32), ids: []const u32) !void {
    candidates.ensureUnusedCapacity(gpa, ids.len) catch {};
    for (ids) |id| {
        // No room is one swept later, never one freed early.
        candidates.append(gpa, id) catch {};
    }
    try candidates.append(gpa, 0);
}

/// The caller has the name, stored or not: what is lost is not making it again.
pub fn nameOf(gpa: Allocator, names: *std.AutoHashMapUnmanaged(u32, []const u8), id: u32) ![]const u8 {
    if (names.get(id)) |name| return name;
    const name = try std.fmt.allocPrint(gpa, "#{d}", .{id});
    names.put(gpa, id, name) catch {};
    return name;
}

/// A callback, whose signature has no error: nothing could be told.
pub fn onKey(keys: *std.ArrayList(u8), gpa: Allocator, key: u8) void {
    keys.append(gpa, key) catch {};
}

test attachments {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, try attachments(arena_state.allocator(), &.{ "1", "2", "1" }));
}

// error
//
// :26:9: error: `r.attachments.append` can run out of memory, and `catch {}` drops that: `r.attachments` goes without what this was to add, and nothing says so, though `link`, which calls `noteAttachment` on line 15, can return the error
// :52:9: error: `h.forward.append` can run out of memory, and `catch {}` drops that: `h.forward` goes without what this was to add, and nothing says so, though `goBack` can return the error
// :58:21: error: `counts.getOrPut` can run out of memory, and `catch return` drops that: `counts` goes without what this was to add, and nothing says so, though `count` can return the error

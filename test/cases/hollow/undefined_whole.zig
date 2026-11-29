// The whole optional given `undefined`, then unwrapped (#258): its null is
// left undefined with the rest, whatever the payload. A `?u32` keeps a flag
// of its own, which Debug's 0xaa fill reads as null, so the `.?` panics.
const std = @import("std");

fn fill(dest: *u32) void {
    dest.* = 7;
}

fn set(slot: *?u32) void {
    if (slot.* == null) slot.* = undefined;
    fill(&slot.*.?);
}

// Generic code: one arm of the `if` is `.{}`, the other `undefined`.
fn reset(dest: *Message) void {
    dest.count = 0;
}

const Message = struct { count: u32 = 0 };

fn readInto(comptime T: type, slot: *?T, is_message: bool) void {
    if (slot.* == null) slot.* = if (is_message) .{} else undefined;
    if (T == Message) reset(&slot.*.?);
}

// Not reported: the payload given a defined value first.
fn setFixed(slot: *?u32) void {
    if (slot.* == null) slot.* = 0;
    fill(&slot.*.?);
}

// Not reported: `@as(u32, undefined)` sets a `?u32`'s flag of its own.
fn setPayload(slot: *?u32) void {
    if (slot.* == null) slot.* = @as(u32, undefined);
    fill(&slot.*.?);
}

// Not reported: the unwrap is in the other branch.
fn either(slot: *?u32, clear: bool) u32 {
    if (clear) {
        slot.* = undefined;
        return 0;
    } else return slot.*.?;
}

comptime {
    _ = &set;
    _ = &readInto;
    _ = &setFixed;
    _ = &setPayload;
    _ = &either;
}

// error
//
// :11:25: error: `slot.*` is given `undefined`, then unwrapped by `slot.*.?`: that leaves undefined whether the optional is null, whatever its payload: Debug's 0xaa fill reads as null in an optional with a flag of its own (`?u32`) and as set in one without, and a release build may drop the store and read what the bytes held before
// :23:25: error: `slot.*` is given `undefined`, then unwrapped by `slot.*.?`: that leaves undefined whether the optional is null, whatever its payload: Debug's 0xaa fill reads as null in an optional with a flag of its own (`?u32`) and as set in one without, and a release build may drop the store and read what the bytes held before

//! Rule twenty-seven, tail: `@call(.always_tail, ...)` with nothing that
//! tests the backend first.
//!
//!     return @call(.always_tail, rest, .{ xs, i });
//!
//! `.always_tail` asks for a tail call or a compile error. LLVM makes one,
//! and Zig's own x86_64 backend makes none, and that backend is the Debug
//! default on x86_64 Linux. So the code compiles in every build mode on
//! macOS and on aarch64, and in every release build on x86_64 Linux, and
//! every Debug build there fails: "unable to perform tail call: compiler
//! backend 'stage2_x86_64' does not support tail calls". In a library the
//! error lands on its consumers, one for each instantiation: a scanner
//! shipped two releases with one before a program that imports it ran its
//! tests on x86_64 Linux, 54 errors in one build (#219).
//!
//! What is reported is the `@call` whose modifier is written as
//! `.always_tail` (or `CallModifier.always_tail`) when nothing before it in
//! its function tests the backend (`backend.zig`): `builtin.zig_backend`,
//! by itself or through a declaration of the file that reads it.
//!
//! Not reported: a modifier held in a name or computed, which is the fix
//! (`const tail: std.lang.CallModifier = if (builtin.zig_backend ==
//! .stage2_llvm) .always_tail else .auto;`); a call in a branch on the
//! backend, or after a test of it in its function, such as `if
//! (builtin.zig_backend == .stage2_x86_64) @compileError(...);`; every call
//! in a file whose top level refuses a backend, a `comptime` block that
//! tests it and calls `@compileError` or `assert`; and a call in a function
//! that is not `pub` and is named only in branches on the backend (`const
//! run = if (llvm) runTail else runLoop;`).
//!
//! Reported though the build may be right: one that asks for LLVM for
//! every artifact (`.use_llvm = true`), which the file does not show and
//! a library's consumers do not inherit; and a test of the CPU or the build
//! mode, which says nothing of the backend that `-fno-llvm` or a later
//! default picks.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const backend = @import("backend.zig");
const expect = @import("expect.zig");
const report = @import("report.zig");
const Types = @import("types.zig").Types;
const Finding = report.Finding;

/// Appends a finding for every `@call(.always_tail, ...)` that nothing
/// tests the backend for. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    // Few files ask for a tail call: look before reading a node.
    if (std.mem.find(u8, tree.source, "always_tail") == null) return;
    var tests: ?backend.Tests = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const call = alwaysTail(tree, node) orelse continue;
        if (tests == null) tests = try .init(arena, t, &.{});
        if (try tests.?.guard(arena, node, tree.nodeMainToken(node))) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.nodeMainToken(node)),
            .hint = hint,
            .detail = .{ .tail = .{
                .modifier = tree.getNodeSource(call.modifier),
                .callee = try shown(arena, tree, call.callee),
            } },
        });
    }
}

const hint = "ask for it only where the backend has tail calls: `const tail: std.lang.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;`, then `@call(tail, ...)`";

/// The modifier and the callee of `node`, when it is a `@call` whose
/// modifier is written as `.always_tail` or `CallModifier.always_tail`.
fn alwaysTail(tree: *const Ast, node: Node.Index) ?struct { modifier: Node.Index, callee: Node.Index } {
    switch (tree.nodeTag(node)) {
        .builtin_call, .builtin_call_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@call")) return null;
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node).?;
    if (params.len != 3) return null;
    const modifier = params[0];
    const name = switch (tree.nodeTag(modifier)) {
        .enum_literal => tree.nodeMainToken(modifier),
        .field_access => tree.nodeData(modifier).node_and_token[1],
        else => return null,
    };
    if (!std.mem.eql(u8, tree.tokenSlice(name), "always_tail")) return null;
    return .{ .modifier = modifier, .callee = params[1] };
}

/// `node` as written when it is one short line, else what is indexed or
/// called with `[...]` or `(...)` for the rest: `handlers[...]`.
fn shown(arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error![]const u8 {
    const source = tree.getNodeSource(node);
    if (source.len <= 48 and std.mem.findScalar(u8, source, '\n') == null) return source;
    if (tree.nodeTag(node) == .array_access) return arena.print("{s}[...]", .{try shown(arena, tree, tree.nodeData(node).node_and_node[0])});
    var buffer: [1]Node.Index = undefined;
    if (tree.fullCall(&buffer, node)) |call| return arena.print("{s}(...)", .{try shown(arena, tree, call.ast.fn_expr)});
    return arena.print("...{s}", .{tree.tokenSlice(tree.lastToken(node))});
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col modifier callee`, in source order.
fn expectTail(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const t = finding.detail.tail;
        try out.writer.print("{d}:{d} {s} {s}\n", .{ loc.line + 1, loc.column + 1, t.modifier, t.callee });
    }
    try expect.findings(@src(), expected, out.written());
}

test "@call(.always_tail, ...) with nothing that tests the backend (#219)" {
    try expectTail(
        \\pub fn scan(xs: []const u8, start: usize) usize { var i = start; while (i + 4 <= xs.len) : (i += 4) {} return @call(.always_tail, rest, .{ xs, i }); }
        \\fn step(vm: *Vm, ip: usize) void { return @call(.always_tail, handlers[vm.code[ip]], .{ vm, ip + 1 }); }
        \\fn named(vm: *Vm) void { return @call(std.lang.CallModifier.always_tail, next, .{vm}); }
        \\fn old(vm: *Vm) void { return @call(std.builtin.CallModifier.always_tail, next, .{vm}); }
        \\fn recurse(i: c_uint) void { @call(.always_tail, recurse, .{i +% 1}); }
        \\test "tail" { try @call(.always_tail, check, .{}); }
        \\fn long(vm: *Vm) void { return @call(.always_tail, vm.dispatch_table.handlers[@intFromEnum(vm.code[vm.ip])], .{vm}); }
        \\fn unrelated(x: u8) void { if (builtin.mode == .Debug) return; if (builtin.cpu.arch == .x86_64) return; @call(.always_tail, f, .{x}); }
        \\fn made(vm: *Vm) void { return @call(.always_tail, vm.tables.dispatch.forOpcode(vm.code[vm.ip], vm.mode, vm.flags), .{vm}); }
    ,
        \\1:111 .always_tail rest
        \\2:43 .always_tail handlers[vm.code[ip]]
        \\3:33 std.lang.CallModifier.always_tail next
        \\4:31 std.builtin.CallModifier.always_tail next
        \\5:30 .always_tail recurse
        \\6:19 .always_tail check
        \\7:32 .always_tail vm.dispatch_table.handlers[...]
        \\8:105 .always_tail f
        \\9:32 .always_tail vm.tables.dispatch.forOpcode(...)
        \\
    );
}

test "not reported: a modifier held in a name, a test of the backend before the call, a file that refuses a backend" {
    try expectTail(
        \\const tail: std.lang.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;
        \\fn fixed(xs: []const u8, i: usize) usize { return @call(tail, rest, .{ xs, i }); }
        \\fn inPlace(vm: *Vm) void { return @call(if (@import("builtin").zig_backend == .stage2_llvm) .always_tail else .auto, next, .{vm}); }
        \\fn branch(vm: *Vm) void { if (builtin.zig_backend == .stage2_llvm) return @call(.always_tail, next, .{vm}); return next(vm); }
        \\fn orElse(vm: *Vm) void { if (builtin.zig_backend != .stage2_llvm) { return next(vm); } else { return @call(.always_tail, next, .{vm}); } }
        \\fn switched(vm: *Vm) void { switch (builtin.zig_backend) { .stage2_llvm => return @call(.always_tail, next, .{vm}), else => return next(vm) } }
        \\fn refused(vm: *Vm) void { if (builtin.zig_backend == .stage2_x86_64) { @compileError("needs LLVM for .always_tail"); } return @call(.always_tail, next, .{vm}); }
        \\const llvm = builtin.zig_backend == .stage2_llvm;
        \\const fast = llvm and !builtin.single_threaded;
        \\fn throughName(vm: *Vm) void { if (fast) return @call(.always_tail, next, .{vm}); return next(vm); }
        \\const quick = slow_ok and true;
        \\const slow_ok = builtin.zig_backend == .stage2_llvm;
        \\fn readFirst(vm: *Vm) void { if (quick) return @call(.always_tail, next, .{vm}); return next(vm); }
        \\fn other(vm: *Vm) void { return @call(.never_tail, next, .{vm}); }
        \\fn auto(vm: *Vm) void { return @call(.auto, next, .{vm}); }
        \\pub const run = if (llvm) runTail else runLoop;
        \\fn runTail(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
        \\fn chosen(vm: *Vm) void { switch (builtin.zig_backend) { .stage2_llvm => dispatchTail(vm), else => dispatchLoop(vm) } }
        \\fn dispatchTail(vm: *Vm) void { return @call(.always_tail, dispatchTail, .{vm}); }
    , "");
    try expectTail(
        \\comptime { if (builtin.zig_backend != .stage2_llvm) @compileError("this interpreter needs LLVM's tail calls"); }
        \\fn step(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
    , "");
    try expectTail(
        \\comptime { std.debug.assert(builtin.zig_backend == .stage2_llvm); }
        \\fn step(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
    , "");
    try expectTail(
        \\fn jumps() bool { return builtin.zig_backend == .stage2_llvm; }
        \\fn byFunction(vm: *Vm) void { if (comptime jumps()) return @call(.always_tail, next, .{vm}); return next(vm); }
        \\pub const run = if (jumps()) runTail else runLoop;
        \\fn runTail(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
    , "");
}

test "reported: a test of the backend somewhere in a type or in what a function does, which the call's function does not ask" {
    try expectTail(
        \\const Vm = struct { fn slow(vm: *Vm) void { if (builtin.zig_backend == .stage2_x86_64) vm.log(); } };
        \\fn step(any: *anyopaque) void { const vm: *Vm = @ptrCast(@alignCast(any)); return @call(.always_tail, next, .{vm}); }
        \\fn warn() void { if (builtin.zig_backend == .stage2_x86_64) log.warn("slow", .{}); }
        \\fn start(vm: *Vm) void { warn(); return @call(.always_tail, next, .{vm}); }
        \\fn inner(vm: *Vm) void { comptime { if (builtin.zig_backend == .stage2_llvm) {} } next(vm); }
        \\fn other(vm: *Vm) void { comptime { if (vm_size > 8) @compileError("too large"); } return @call(.always_tail, next, .{vm}); }
    ,
        \\2:83 .always_tail next
        \\4:41 .always_tail next
        \\6:91 .always_tail next
        \\
    );
}

test "reported: a function named once outside a branch on the backend, or pub" {
    try expectTail(
        \\const llvm = builtin.zig_backend == .stage2_llvm;
        \\pub const run = if (llvm) runTail else runLoop;
        \\fn runTail(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
        \\pub fn start(vm: *Vm) void { runTail(vm); }
        \\pub const go = if (llvm) goTail else goLoop;
        \\pub fn goTail(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
        \\fn unnamed(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
        \\comptime { if (llvm) _ = &unnamed; }
        \\comptime { _ = &unnamed; }
        \\comptime { if (builtin.zig_backend == .stage2_llvm) _ = &start; }
        \\fn after(vm: *Vm) void { @call(.always_tail, next, .{vm}); if (builtin.zig_backend == .stage2_llvm) {} }
        \\fn refusing(vm: *Vm) void { if (builtin.zig_backend == .stage2_x86_64) @compileError("needs LLVM"); return @call(.always_tail, next, .{vm}); }
        \\fn Outer() type { if (builtin.zig_backend == .stage2_llvm) {} return struct { fn go(vm: *Vm) void { return @call(.always_tail, next, .{vm}); } }; }
        \\fn alone(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
    ,
        \\3:35 .always_tail next
        \\6:38 .always_tail next
        \\7:35 .always_tail next
        \\11:26 .always_tail next
        \\13:108 .always_tail next
        \\14:33 .always_tail next
        \\
    );
}

test "reported: a comptime block that refuses something else, or that is in another function" {
    try expectTail(
        \\const llvm = builtin.zig_backend == .stage2_llvm;
        \\comptime { if (@sizeOf(Vm) > 64) @compileError("too large"); }
        \\fn fast(vm: *Vm) void { comptime { if (!llvm) @compileError("needs LLVM"); } next(vm); }
        \\fn step(vm: *Vm) void { return @call(.always_tail, next, .{vm}); }
    ,
        \\4:32 .always_tail next
        \\
    );
}

test "the message and the hint" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\pub fn scan(xs: []const u8, i: usize) usize { return @call(.always_tail, rest, .{ xs, i }); }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        try report.appendMessage(&out, finding);
        try out.writer.print("\n{s}\n", .{finding.hint});
    }
    try expect.findings(@src(),
        \\`@call(.always_tail, rest, ...)` is a tail call or a compile error, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, has no tail calls: every Debug build there fails, while LLVM's, on macOS and in every release mode, pass
        \\ask for it only where the backend has tail calls: `const tail: std.lang.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;`, then `@call(tail, ...)`
        \\
    , out.written());
}

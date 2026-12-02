//! Rule thirty-eight, unclosed: a file or directory opened into a local
//! and never closed.
//!
//!     for (names) |name| {
//!         const file = try dir.openFile(io, name, .{});
//!         total += try file.length(io);
//!     }
//!
//! Each turn of the loop opens a file and drops it, open. It compiles
//! clean in every build mode, and a test with a few files passes; a long
//! enough list fails with `error.ProcessFdQuotaExceeded`, at some later
//! open far from the one that leaked (#319: Zig 0.17.1's fuzzer loads each
//! corpus input this way, and panics past ten thousand on macOS).
//!
//! What is opened is a local whose initializer, under `try` or `catch` or
//! neither, calls a method named `openFile`, `createFile`, `openDir`,
//! `createDirPathOpen`, `openFileAbsolute`, `createFileAbsolute` or
//! `openDirAbsolute`, with a path and options at least, as std's take
//! (`createFile("a.txt")` is another API's, an archive writer's whose file
//! another call finishes). It is reported at its name when nothing after
//! it in its block closes it, in a `defer` or not, on any path, or hands
//! it on. What uses the handle and lets it go is a method called on it,
//! other than one that makes a value holding it (`file.length(io)`), a
//! field of it other than one holding the handle (`file.flags`), a
//! comparison, or `_ = file;`. What is made from it holding it, a reader
//! or writer (`file.reader(io, &buf)`), a directory's iterator or walker,
//! a memory map, and a local the handle is copied into, are followed the
//! same way, through their fields that hold the handle (`r.file`,
//! `it.reader.dir`); a walker's `deinit` leaves the directory it walks
//! open. Anything else settles it: the handle passed to a call, as
//! itself, its address or its `.handle`; returned; stored or assigned
//! anywhere; or put in a struct or array literal.
//!
//! Not reported: a handle closed on some path, which `leak` and `twice`
//! judge; one handed on, which only the code it went to can judge; and a
//! file locked, by a `lock` or `tryLock` on it or a `.lock` its opener is
//! given, as a lock lasts as long as the handle is open (the fuzzer's
//! coverage file). A test's is reported: its test binary runs on with it
//! open, and on Windows the temporary directory it is in cannot be
//! deleted.
//!
//! Sockets are left out: `connect`, `accept` and `listen` are as often
//! names for other things (a system call's status, an event loop's
//! completion), and a server's listener is often kept for the life of the
//! process.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const kept = @import("kept.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");

/// Appends a finding for every file or directory opened into a local and
/// never closed or handed on. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var parents: []const Node.OptionalIndex = &.{};
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            var call_buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&call_buffer, opener(tree, init) orelse continue).?;
            if (locksOnOpen(tree, call)) continue;
            if (parents.len == 0) parents = (try types.Types.init(arena, tree)).parents;
            const name = tree.tokenSlice(decl.ast.mut_token + 1);
            var nodes: std.ArrayList(Node.Index) = .empty;
            for (statements[at + 1 ..]) |next| try within(arena, tree, next, &nodes);
            if (try settled(arena, tree, parents, nodes.items, name)) continue;
            const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
            const io = ioOf(tree, call);
            try findings.append(arena, .{
                .offset = tree.tokenStart(decl.ast.mut_token + 1),
                .hint = try arena.print("close it straight after it is opened: `defer {s}.close({s});`", .{ name, io }),
                .detail = .{ .unclosed = .{
                    .local = name,
                    .opener = method,
                    .looped = inLoop(tree, parents, statement),
                } },
            });
        }
    }
}

/// The methods that open a file or directory, whose result is closed with
/// `close`.
const openers = [_][]const u8{
    "openFile",
    "createFile",
    "openDir",
    "createDirPathOpen",
    "openFileAbsolute",
    "createFileAbsolute",
    "openDirAbsolute",
};

/// The call that opens what `init` makes, when it is one, under `try`,
/// `catch` or parentheses: `dir.openFile(io, name, .{})` of
/// `try dir.openFile(io, name, .{})`.
fn opener(tree: *const Ast, init: Node.Index) ?Node.Index {
    var node = init;
    while (true) switch (tree.nodeTag(node)) {
        .@"try" => node = tree.nodeData(node).node,
        .@"catch" => node = tree.nodeData(node).node_and_node[0],
        .grouped_expression => node = tree.nodeData(node).node_and_token[0],
        else => break,
    };
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    // A path and options, after an `Io` since 0.16.
    if (call.ast.params.len < 2) return null;
    const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
    return if (isOneOf(method, &openers)) node else null;
}

/// The `Io` the opener was given, as written, for the hint: its first
/// argument when that names an `io`, or nothing, as the API before `Io`
/// closed with no argument.
fn ioOf(tree: *const Ast, call: Ast.full.Call) []const u8 {
    if (call.ast.params.len == 0) return "";
    const first = tree.getNodeSource(call.ast.params[0]);
    return if (std.ascii.endsWithIgnoreCase(first, "io")) first else "";
}

/// What is followed: the opened handle itself, or a value made from it
/// that holds it (a reader, an iterator), which closing does not reach.
const Kind = enum { handle, made };

/// What one use of the handle, or of a value holding it, does with it.
const Use = union(enum) {
    /// Uses it and lets it go: a method, a field, a comparison.
    lets_go,
    /// Closes it.
    closed,
    /// Hands it on: to a call, a `return`, a store, a literal.
    handed,
    /// Copies it, or what holds it, into another local to follow too.
    local: struct { name: []const u8, kind: Kind },
};

/// Methods that make a value holding the handle they are called on.
const makers = [_][]const u8{
    "reader",
    "readerStreaming",
    "writer",
    "writerStreaming",
    "readerWithControl",
    "iterate",
    "iterateAssumeFirstIteration",
    "walk",
    "walkSelectively",
    "createMemoryMap",
};

/// Methods that lock the file they are called on: a lock held through the
/// open handle, which closing would drop, so one left open is kept open.
const lockers = [_][]const u8{ "lock", "tryLock" };

/// Whether the opener asks for a lock (`.lock = .shared`), which lasts as
/// long as the handle is open.
fn locksOnOpen(tree: *const Ast, call: Ast.full.Call) bool {
    for (call.ast.params) |param| {
        var buffer: [2]Node.Index = undefined;
        const init = tree.fullStructInit(&buffer, param) orelse continue;
        for (init.ast.fields) |field| {
            const name = tree.firstToken(field) - 2;
            if (!std.mem.eql(u8, tree.tokenSlice(name), "lock")) continue;
            return !std.mem.eql(u8, tree.getNodeSource(field), ".none");
        }
    }
    return false;
}

/// Fields that hold the handle: a `File`'s or `Dir`'s own `handle`, and
/// what a reader, writer, iterator or walker keeps of it.
const holders = [_][]const u8{ "handle", "file", "dir", "stream", "socket", "reader", "inner" };

/// Whether the handle `name` is closed or handed on anywhere in `nodes`,
/// the rest of its block, following the locals that come to hold it.
fn settled(arena: Allocator, tree: *const Ast, parents: []const Node.OptionalIndex, nodes: []const Node.Index, name: []const u8) Allocator.Error!bool {
    const Followed = struct { name: []const u8, kind: Kind };
    var followed: std.ArrayList(Followed) = .empty;
    try followed.append(arena, .{ .name = name, .kind = .handle });
    var next: usize = 0;
    while (next < followed.items.len) : (next += 1) {
        const local = followed.items[next];
        for (nodes) |node| {
            if (!isNamed(tree, node, local.name)) continue;
            switch (use(tree, parents, node, local.kind)) {
                .lets_go => {},
                .closed, .handed => return true,
                .local => |l| {
                    for (followed.items) |f| {
                        if (std.mem.eql(u8, f.name, l.name)) break;
                    } else try followed.append(arena, .{ .name = l.name, .kind = l.kind });
                },
            }
        }
    }
    return false;
}

/// What the use of a handle, or a value holding it, at `node` does with
/// it, climbing through what keeps it the same value: `try`, parentheses,
/// `&`, a field holding the handle, a method that makes a value holding
/// it.
fn use(tree: *const Ast, parents: []const Node.OptionalIndex, start: Node.Index, kind: Kind) Use {
    var at: Step = .{ .up = .{ .node = start, .kind = kind } };
    while (true) switch (at) {
        .ends => |u| return u,
        .up => |up| at = stepUp(tree, parents, up.node, up.kind),
    };
}

/// One step of `use`: what the use ends in, or the node above to go on
/// from, holding the handle as `kind`.
const Step = union(enum) {
    ends: Use,
    up: struct { node: Node.Index, kind: Kind },
};

/// What the node above `node`, which holds the handle as `kind`, does with
/// it.
fn stepUp(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index, kind: Kind) Step {
    const parent = parents[@backingInt(node)].unwrap() orelse return .{ .ends = .handed };
    return switch (tree.nodeTag(parent)) {
        .@"try", .address_of, .grouped_expression => .{ .up = .{ .node = parent, .kind = kind } },
        .field_access => throughField(tree, parents, parent, kind),
        .simple_var_decl, .local_var_decl, .aligned_var_decl => {
            const decl = tree.fullVarDecl(parent).?;
            if (decl.ast.init_node.unwrap() != node) return .{ .ends = .handed };
            return .{ .ends = .{ .local = .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .kind = kind } } };
        },
        .assign => {
            const target, const value = tree.nodeData(parent).node_and_node;
            return .{ .ends = if (value == node and isNamed(tree, target, "_")) .lets_go else .handed };
        },
        .equal_equal, .bang_equal => .{ .ends = .lets_go },
        else => .{ .ends = .handed },
    };
}

/// What `access`, a field of what holds the handle as `kind`, does with
/// it: a method that closes or locks it, or makes a value holding it; a
/// field holding the handle; or anything else, which lets it go.
fn throughField(tree: *const Ast, parents: []const Node.OptionalIndex, access: Node.Index, kind: Kind) Step {
    const field = tree.tokenSlice(tree.nodeData(access).node_and_token[1]);
    if (methodCall(tree, parents, access)) |call| {
        // A walker's `deinit` leaves the directory it walks open.
        if (kind == .handle and (isRelease(field) or isOneOf(field, &lockers))) return .{ .ends = .closed };
        if (isOneOf(field, &makers)) return .{ .up = .{ .node = call, .kind = .made } };
        return .{ .ends = .lets_go };
    }
    if (isOneOf(field, &holders)) return .{ .up = .{ .node = access, .kind = .handle } };
    return .{ .ends = .lets_go };
}

/// The call `access` is the callee of, when it is a method call
/// (`file.length(io)` for `file.length`).
fn methodCall(tree: *const Ast, parents: []const Node.OptionalIndex, access: Node.Index) ?Node.Index {
    const parent = parents[@backingInt(access)].unwrap() orelse return null;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return null;
    return if (call.ast.fn_expr == access) parent else null;
}

/// Whether a method by this name releases what it is called on.
fn isRelease(method: []const u8) bool {
    if (std.mem.eql(u8, method, "deinit")) return true;
    return std.mem.find(u8, method, "close") != null or std.mem.find(u8, method, "Close") != null;
}

fn isOneOf(name: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, name, item)) return true;
    return false;
}

fn isNamed(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

/// Whether `statement` runs once a turn of a loop in its function.
fn inLoop(tree: *const Ast, parents: []const Node.OptionalIndex, statement: Node.Index) bool {
    var up = parents[@backingInt(statement)].unwrap();
    while (up) |parent| : (up = parents[@backingInt(parent)].unwrap()) {
        switch (tree.nodeTag(parent)) {
            .while_simple, .while_cont, .@"while", .for_simple, .@"for" => return true,
            .fn_decl, .test_decl => return false,
            else => {},
        }
    }
    return false;
}

/// Appends `node` and every node under it, `defer`s included, but not what
/// nested functions and types hold.
fn within(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    if (kept.isNested(tree.nodeTag(node))) return;
    try out.append(arena, node);
    var nodes: std.ArrayList(Node.Index) = .empty;
    try children.append(arena, tree, node, &nodes);
    for (nodes.items) |child| try within(arena, tree, child, out);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col local opener`, with ` looped` for one in a loop, in source
/// order.
fn expectUnclosed(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    std.mem.sort(Finding, findings.items, {}, struct {
        fn before(_: void, a: Finding, b: Finding) bool {
            return a.offset < b.offset;
        }
    }.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const u = finding.detail.unclosed;
        try out.writer.print("{d}:{d} {s} {s}{s}\n", .{ loc.line + 1, loc.column + 1, u.local, u.opener, if (u.looped) " looped" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a file or directory opened into a local and never closed (#319)" {
    try expectUnclosed(
        \\fn total(io: Io, dir: Dir, names: []const []const u8) !u64 { var n: u64 = 0; for (names) |name| { const file = try dir.openFile(io, name, .{}); n += try file.length(io); } return n; }
        \\fn caught(io: Io, dir: Dir) !void { while (true) { const f = dir.openFile(io, "x", .{}) catch |e| switch (e) { error.FileNotFound => break, else => return e }; var r = f.readerStreaming(io, &.{}); r.interface.readSliceAll(buf) catch return r.err.?; } }
        \\fn made(io: Io) !void { const out = try std.Io.Dir.cwd().createFile(io, "out", .{}); var buf: [64]u8 = undefined; var w = out.writer(io, &buf); try w.interface.writeAll("x"); try w.interface.flush(); }
        \\fn listed(io: Io, dir: Dir) !void { var sub = try dir.openDir(io, "sub", .{ .iterate = true }); var it = sub.iterate(); while (try it.next(io)) |entry| use(entry.name); }
        \\fn walked(io: Io, gpa: Allocator) !void { var root = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }); var walker = try root.walk(gpa); defer walker.deinit(); while (try walker.next(io)) |e| use(e.path); }
        \\fn absolute(io: Io) !void { const f = try std.Io.Dir.openFileAbsolute(io, "/etc/hosts", .{}); _ = f; }
        \\fn copied(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); const g = f; if (g.handle == 0) return; }
        \\fn old() !void { const f = try std.fs.cwd().openFile("a", .{}); _ = try f.getEndPos(); }
        \\test "opened in a test" { const f = try std.testing.tmpDir(.{}).dir.openFile(io, "a", .{}); _ = f; }
        \\fn mapped(io: Io, dir: Dir) ![]u8 { const f = try dir.openFile(io, "a", .{}); var m = try f.createMemoryMap(io, .{ .len = 8 }); return m.memory; }
        \\fn unlocked(io: Io, dir: Dir) !void { const f = try dir.createFile(io, "a", .{ .lock = .none }); _ = f; }
    ,
        \\1:105 file openFile looped
        \\2:58 f openFile looped
        \\3:31 out createFile
        \\4:41 sub openDir
        \\5:47 root openDir
        \\6:35 f openFileAbsolute
        \\7:43 f openFile
        \\8:24 f openFile
        \\9:33 f openFile
        \\10:43 f openFile
        \\11:45 f createFile
        \\
    );
}

test "not reported: closed on some path, handed on, returned, stored, or locked" {
    try expectUnclosed(
        \\fn deferred(io: Io, dir: Dir) !u64 { const f = try dir.openFile(io, "a", .{}); defer f.close(io); return f.length(io); }
        \\fn errdeferred(io: Io, dir: Dir) !File { const f = try dir.openFile(io, "a", .{}); errdefer f.close(io); try check(io); return f; }
        \\fn byHand(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); if (bad) { f.close(io); return; } f.close(io); }
        \\fn returned(io: Io, dir: Dir) !File { const f = try dir.openFile(io, "a", .{}); return f; }
        \\fn stored(self: *S, io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); self.file = f; }
        \\fn literal(io: Io, dir: Dir) !S { const f = try dir.openFile(io, "a", .{}); return .{ .file = f }; }
        \\fn passed(io: Io, dir: Dir, list: *List) !void { const f = try dir.openFile(io, "a", .{}); try list.append(f); }
        \\fn address(io: Io, dir: Dir) !void { var f = try dir.openFile(io, "a", .{}); try keep(&f); }
        \\fn raw(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); std.posix.close(f.handle); }
        \\fn rawLocal(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); const fd = f.handle; give(fd); }
        \\fn viaReader(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); var r = f.reader(io, &.{}); r.file.close(io); }
        \\fn readerOut(io: Io, dir: Dir) !File.Reader { const f = try dir.openFile(io, "a", .{}); return f.reader(io, &.{}); }
        \\fn readerHanded(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); var r = f.reader(io, &.{}); try take(&r); }
        \\fn copyClosed(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); const g = f; g.close(io); }
        \\fn iterClosed(io: Io, dir: Dir) !void { var d = try dir.openDir(io, "a", .{}); var it = d.iterate(); it.reader.dir.close(io); }
        \\fn global(io: Io, dir: Dir) !void { const f = try dir.openFile(io, "a", .{}); log_file = f; }
        \\fn cwd() !void { const d = std.Io.Dir.cwd(); _ = d; }
        \\fn notOpened(io: Io, dir: Dir) !void { const st = try dir.statFile(io, "a", .{}); _ = st; }
        \\fn mapOut(io: Io, dir: Dir) !File.MemoryMap { const f = try dir.openFile(io, "a", .{}); return f.createMemoryMap(io, .{ .len = 8 }); }
        \\fn locked(io: Io, dir: Dir) !void { const f = try dir.createFile(io, "a", .{ .read = true }); if (!try f.tryLock(io, .exclusive)) try f.lock(io, .shared); }
        \\fn lockOpen(io: Io, dir: Dir) !void { const f = try dir.createFile(io, "lock", .{ .lock = .exclusive }); _ = f; }
        \\fn ifInit(io: Io, dir: Dir, sub: ?[]const u8) !void { const d = if (sub) |s| try dir.openDir(io, s, .{}) else dir; _ = d; }
        \\fn archive(w: *Writer) !void { const f = try w.extractWriter().createFile("a.txt"); try f.writeAll("x"); try w.extractWriter().finishFile(); }
    , "");
}

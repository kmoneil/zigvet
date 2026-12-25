//! Rule eighteen, unrun: a file whose tests never run, because nothing the
//! test build analyses refers to it.
//!
//!     // storage.zig: its own tests run, from `test { _ = storage; }` above it
//!     pub const s3 = @import("storage/s3.zig");
//!     pub const S3 = s3.S3;
//!     test "storage: a key that could leave the store is refused" { ... }
//!
//! Zig analyses a declaration only when something it analyses refers to it,
//! and runs a file's tests only when it analyses the file. None of
//! storage.zig's tests names `s3` or `S3`, so s3.zig is never analysed, and
//! `zig build test` passes without building or running a test of it. It
//! compiles clean in every build mode; `test { _ = s3; }` in storage.zig
//! runs them. A module the test build imports by name never runs its tests
//! in it, however much of it the build uses, so that is no way in.
//!
//! The only rule that reads more than one file: it asks which of the files
//! checked the tests reach. It starts from the roots, the files whose tests
//! the build runs without anything referring to them: a `.zig` path a build
//! script names (a `build.zig`, or a file with a `*std.Build` parameter),
//! every file under a directory one opens, and, as nothing shows where else
//! the roots are, of an import cycle that nothing outside it imports, such
//! as a file nothing imports, the files whose tests name another file, as a
//! test root's do (`test { _ = forum; }`, `refAllDecls(@This())`), or
//! every file of it when none does. That finds a root the build hides, an
//! app's root a framework's build names, which the app's files import
//! back. Where a build script may name a root unseen, as it hands its `b`
//! to another package's function (`framework.addApp(b, .{ ... })`) or
//! works a path out that a file of the cycle fits, such a cycle has its
//! root hidden whatever imports it, a module made of a part of the app for
//! a fuzz target, say (#535): unless it is a lone file, or a root whose
//! tests name other files is in it or above it. A root's tests reach what
//! they name, and a declaration reached reaches what it names, all of it: a
//! function's body, a type's members and their tests. `alias.Name`, with
//! `alias` a constant `@import("x.zig")`, reaches `Name` in x.zig; `_ =
//! alias;` reaches x.zig alone, its tests; and an import used as a value,
//! as an argument (`refAllDecls(alias)`, `@typeInfo(alias)`), a type or a
//! local constant, reaches every pub declaration of x.zig, as reflection
//! over it may, and every declaration if x.zig is its own file.
//! `refAllDecls(@This())` reaches the pub ones of its own file, and
//! `refAllDeclsRecursive` those of the files they import too. In the
//! standard library, `@import("std")` is the std.zig above the file.
//!
//! Reported, at its first test: a file with tests that something checked
//! imports by path and nothing reached refers to. Every guess errs toward
//! reached, so the rule misses rather than reports: a name is taken to mean
//! the file's declaration of it wherever it is used, and code a comptime
//! condition rules out is counted. Not seen: a root only the build's own
//! logic names (`b.path(b.fmt(...))`), unless it is found as above, a file
//! outside those checked, a
//! test run some other way (`zig test` in a script), and a module that
//! names itself, `@import("mylib")` inside mylib, which only the build maps
//! to a file. Name the project's directory, build.zig with it, for the
//! build's roots to be seen; `_ = b.path("src/app.zig");` in it is enough to
//! name one that is not.
//!
//! Reported too, in a build script, the other way round (#432): a test
//! step whose root file holds no test.
//!
//!     const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }) });
//!     test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tool.root_module })).step);
//!
//! A test binary's root is the test runner, so with no test in tool.zig
//! nothing of the file is analysed: the step says "All 0 tests passed",
//! and a type error in its `main` passes `zig build test`. It is read
//! only where the script writes the root out: a module made by
//! `b.createModule` or `b.addModule` with a `root_source_file` of
//! `b.path("...")`, given to `addTest` there, through a local of the same
//! function, or as `x.root_module` of a local made with one. The file is
//! one of those checked, with no test and nothing else a test binary
//! analyses unasked: a `comptime` block, a field, an export.
//!
//! A directory given is read as all there is. A file named by itself is
//! not: `zigvet $(git diff --name-only)` gives the files a change touched
//! and not the root that runs their tests, nor what else refers to them.
//! So a file named by itself, and not also found under a directory given,
//! is taken as reached, every declaration of it, and neither it nor a
//! file it imports is reported (#215). A build script named so is still
//! read as one, since no file imports it.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const cached = @import("cached.zig");
const children = @import("children.zig");
const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const Types = @import("types.zig").Types;

/// What one file holds that the rule asks about. It outlives the file's
/// tree: every string is copied.
pub const Summary = struct {
    /// As zigvet prints it.
    path: []const u8,
    /// Its tests at the top level, and where the first one's `test` is.
    tests: usize = 0,
    first_test: usize = 0,
    /// Whether it has something else that is analysed with it, unnamed:
    /// a `comptime` block, a field, an exported declaration.
    unasked: bool = false,
    decls: []const Decl = &.{},
    /// What is analysed with the file: its tests, `comptime` blocks,
    /// fields and exported declarations.
    always: []const Chain = &.{},
    /// What its tests name, of `always`.
    tested: []const Chain = &.{},
    /// Every file it imports by path, anywhere in it.
    imports: []const Import = &.{},
    /// Whether it imports `std`, which is a file checked here too when the
    /// standard library is: std.zig, in a directory above it.
    imports_std: bool = false,
    /// As a build script: the `.zig` paths it names, and the directories
    /// it opens, as written. Null when it is not one.
    build: ?Build = null,
    /// It could not be parsed: all that is known of it is what it may
    /// import (`imports`), and whose reach it `hides`.
    unparsed: bool = false,
    hides: Hides = .nothing,
    /// Named on the command line by itself, not found under a directory
    /// given: files that were not given may refer to it.
    named: bool = false,
};

/// The files whose tests may run by way of one that could not be parsed,
/// and that it does not show: none, when it writes each path it imports;
/// those in its directory and below, for a build script, which may open a
/// directory as well; or any, for a file that could not be read at all.
pub const Hides = enum { nothing, below, anything };

pub const Import = struct {
    /// Resolved against the importing file's directory, as walk cleans a
    /// path.
    path: []const u8,
    /// The string literal's contents, for the hint.
    written: []const u8,
};

pub const Build = struct {
    /// As written, with braces around what the script works out (#535):
    /// `src/{s}.zig`, which `b.fmt` fills in; `src/{}.zig` for
    /// `"src/" ++ name ++ ".zig"`; and `{}`, any file at all, where it
    /// hands its `b` to another package's function, which may name one as
    /// a framework's does an app's root: `framework.addApp(b, .{ ... })`.
    paths: []const []const u8,
    dirs: []const []const u8,
    /// The root file of each `addTest` it makes, where the script writes
    /// it out (#432).
    tests: []const TestRoot = &.{},
};

/// An `addTest` of a build script, and the file its tests are.
pub const TestRoot = struct {
    /// The module's root source file, as `b.path` is given it.
    path: []const u8,
    /// Where the `addTest` is, in the script.
    offset: usize,
};

/// A top-level declaration with a name.
pub const Decl = struct {
    name: []const u8,
    public: bool,
    /// Its initializer, when that is a chain: what it stands for, should it
    /// name a file.
    init: ?Chain,
    /// What it names, its initializer included.
    refs: []const Chain,
};

/// A name, an `@import`, or `@This()` of the file, and the fields after it:
/// `s3.S3.init` is the name `s3` and the fields `S3` and `init`.
pub const Chain = struct {
    root: Root,
    fields: []const []const u8,
    use: Use,

    pub const Root = union(enum) {
        name: []const u8,
        /// A path, resolved as `Import.path`.
        file: []const u8,
        /// `@This()` outside any type the file declares.
        self,
        /// `@import("std")`.
        std,
    };

    /// What a chain that ends on a file does with it.
    pub const Use = enum {
        /// Names it: `_ = alias;`, a top-level constant's initializer, a
        /// callee. Its tests run, and nothing in it is reached.
        plain,
        /// Uses it as a value, which reflection over it may turn into a
        /// reference to every declaration in it another file can name, or,
        /// in its own file, every one.
        whole,
        /// `refAllDecls`'s argument: every pub declaration in it.
        public,
        /// `refAllDeclsRecursive`'s argument: every pub declaration in it,
        /// and in every file those import.
        deep,
    };

    /// `node`, written as a name and the fields after it (`lib.sock.Sock`,
    /// `pool.release`), as a chain used plainly. Null for anything else.
    /// The fields are allocated with `arena`.
    pub fn of(arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error!?Chain {
        var fields: std.ArrayList([]const u8) = .empty;
        var root = node;
        while (tree.nodeTag(root) == .field_access) {
            const lhs, const field = tree.nodeData(root).node_and_token;
            try fields.insert(arena, 0, tree.tokenSlice(field));
            root = lhs;
        }
        if (tree.nodeTag(root) != .identifier) return null;
        return .{ .root = .{ .name = tree.tokenSlice(tree.nodeMainToken(root)) }, .fields = fields.items, .use = .plain };
    }
};

/// What is known of the file at `path`, which cannot be parsed: each path
/// of a `.zig` file `source`, its text, writes in quotes, which it may
/// import. A null `source` is one that could not be read. Allocated with
/// `arena`.
pub fn unparsed(arena: Allocator, path: []const u8, source: ?[]const u8) Allocator.Error!Summary {
    const text = source orelse return .{ .path = path, .unparsed = true, .hides = .anything };
    const dir = std.Io.Dir.path.dirname(path) orelse ".";
    var imports: std.ArrayList(Import) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // One path at most for each quote or line, so what is kept is no
    // longer than the text, whatever it holds. A string that never ends
    // stops at its line's end.
    var pieces = std.mem.splitAny(u8, text, "\"\n");
    _ = pieces.next();
    while (pieces.next()) |piece| {
        const before = @intFromPtr(piece.ptr) - @intFromPtr(text.ptr) - 1;
        if (text[before] != '"') continue;
        const dot = std.mem.findLast(u8, piece, ".zig") orelse continue;
        const written = piece[0 .. dot + ".zig".len];
        if ((try seen.getOrPut(arena, written)).found_existing) continue;
        try imports.append(arena, .{ .path = try std.Io.Dir.path.resolveAlloc(arena, &.{ dir, written }), .written = try arena.dupe(u8, written) });
    }
    return .{
        .path = try arena.dupe(u8, path),
        .unparsed = true,
        .imports = imports.items,
        .hides = if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "build.zig")) .below else .nothing,
    };
}

/// Reads what `tree`, the file at `path`, declares, tests and refers to.
/// The summary is allocated with `arena`, and the scan's working memory
/// with `gpa`, freed before it returns.
pub fn summarize(gpa: Allocator, arena: Allocator, path: []const u8, tree: *const Ast) Allocator.Error!Summary {
    if (tree.errors.len > 0) return unparsed(arena, path, tree.source);
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    var scan: Scan = .{
        .arena = arena,
        .scratch = scratch_state.allocator(),
        .tree = tree,
        .dir = std.Io.Dir.path.dirname(path) orelse ".",
        .build = std.mem.eql(u8, std.Io.Dir.path.basename(path), "build.zig") or hasBuildParam(tree),
    };
    for (tree.rootDecls()) |member| if (declName(tree, member)) |name| try scan.names.put(scan.scratch, name, {});
    var summary: Summary = .{ .path = try arena.dupe(u8, path) };
    var decls: std.ArrayList(Decl) = .empty;
    var always: Set = .{};
    var tested: Set = .{};
    for (tree.rootDecls()) |member| {
        switch (tree.nodeTag(member)) {
            .test_decl => {
                if (summary.tests == 0) summary.first_test = tree.tokenStart(tree.nodeMainToken(member));
                summary.tests += 1;
                try scan.walk(&tested, member, .whole, false);
                continue;
            },
            .fn_decl => {
                var buffer: [1]Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, member).?;
                if (proto.extern_export_inline_token) |t| if (tree.tokenTag(t) == .keyword_export) {
                    summary.unasked = true;
                    try scan.walk(&always, member, .whole, false);
                    continue;
                };
                if (proto.name_token) |name| {
                    var refs: Set = .{};
                    try scan.walk(&refs, member, .whole, false);
                    try decls.append(arena, .{
                        .name = try arena.dupe(u8, identifier(tree, name)),
                        .public = proto.visib_token != null,
                        .init = null,
                        .refs = refs.list.items,
                    });
                    continue;
                }
            },
            else => if (tree.fullVarDecl(member)) |decl| {
                if (decl.extern_export_token) |t| if (tree.tokenTag(t) == .keyword_export) {
                    summary.unasked = true;
                    try scan.walk(&always, member, .whole, false);
                    continue;
                };
                var refs: Set = .{};
                if (decl.ast.type_node.unwrap()) |t| try scan.walk(&refs, t, .whole, false);
                var init: ?Chain = null;
                if (decl.ast.init_node.unwrap()) |node| {
                    if (try scan.chain(node, .plain, false)) |c| init = try scan.keep(c);
                    try scan.walk(&refs, node, .plain, false);
                }
                try decls.append(arena, .{
                    .name = try arena.dupe(u8, identifier(tree, decl.ast.mut_token + 1)),
                    .public = decl.visib_token != null,
                    .init = init,
                    .refs = refs.list.items,
                });
                continue;
            },
        }
        // A field, a `comptime` block, an extern function.
        summary.unasked = true;
        try scan.walk(&always, member, .whole, false);
    }
    summary.decls = decls.items;
    summary.tested = tested.list.items;
    try always.list.appendSlice(arena, tested.list.items);
    summary.always = always.list.items;
    summary.imports = scan.imports.items;
    summary.imports_std = scan.imports_std;
    if (scan.build) summary.build = try scan.script();
    return summary;
}

/// How many of one build script's `addTest`s have their root looked for.
/// Each looks its names up among every local of the script, so the
/// number bounds what a script made of nothing but test steps costs, and
/// no script anybody wrote writes out more than this.
const test_roots = 64;

/// What says which local a name in a build script is, and whose path one is.
const Locals = struct {
    types: Types,
    /// The name of each function's `*std.Build` parameter: `b`.
    builders: std.StringHashMapUnmanaged(void),

    fn init(scratch: Allocator, tree: *const Ast) Allocator.Error!Locals {
        var builders: std.StringHashMapUnmanaged(void) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node) orelse continue;
            if (cached.buildParam(tree, proto)) |b| try builders.put(scratch, b, {});
        }
        return .{ .types = try .init(scratch, tree), .builders = builders };
    }

    fn isBuilder(locals: Locals, tree: *const Ast, node: Node.Index) bool {
        return tree.nodeTag(node) == .identifier and locals.builders.contains(tree.tokenSlice(tree.nodeMainToken(node)));
    }

    /// Whether `callee` is `b.path`, `b` a `*std.Build` parameter of the
    /// script. A dependency's `path` is relative to its own root, which
    /// is not a directory read here.
    fn ownPath(locals: Locals, tree: *const Ast, callee: Node.Index) bool {
        if (tree.nodeTag(callee) != .field_access) return false;
        const receiver, const name = tree.nodeData(callee).node_and_token;
        return std.mem.eql(u8, tree.tokenSlice(name), "path") and locals.isBuilder(tree, receiver);
    }

    /// Whether the script hands a `*std.Build` parameter of its own to
    /// another package's function.
    fn lends(locals: Locals, tree: *const Ast) bool {
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (!locals.isBuilder(tree, node)) continue;
            if (locals.elsewhere(tree, locals.handedTo(tree, node) orelse continue)) return true;
        }
        return false;
    }

    /// The callee of the call `value` is an argument of, or a field of one
    /// (`.{ .owner = b }`).
    fn handedTo(locals: Locals, tree: *const Ast, value: Node.Index) ?Node.Index {
        var argument = value;
        for (0..8) |_| {
            const around = locals.types.parents[@backingInt(argument)].unwrap() orelse return null;
            var buffer: [2]Node.Index = undefined;
            if (tree.fullCall(buffer[0..1], around)) |call| return call.ast.fn_expr;
            if (tree.nodeTag(around) != .address_of and tree.fullStructInit(&buffer, around) == null) return null;
            argument = around;
        }
        return null;
    }

    /// Whether `function` is another package's: a field of what the script
    /// imports by a name of its own, `@import("framework")`, through the
    /// constants it is given to, or of what a function of it returns.
    fn elsewhere(locals: Locals, tree: *const Ast, function: Node.Index) bool {
        var at = function;
        for (0..16) |_| {
            var buffer: [1]Node.Index = undefined;
            if (tree.fullCall(&buffer, at)) |call| {
                at = call.ast.fn_expr;
            } else switch (tree.nodeTag(at)) {
                .field_access => at = tree.nodeData(at).node_and_token[0],
                .identifier => at = locals.types.constInit(at) orelse return false,
                else => return importsPackage(tree, at),
            }
        }
        return false;
    }

    /// The value of the local `name` names, an identifier. None for a
    /// parameter or a capture, and a local of another function or of a
    /// block that has ended is not it (#495).
    fn of(locals: Locals, tree: *const Ast, name: Node.Index) ?Node.Index {
        if (tree.nodeTag(name) != .identifier) return null;
        return locals.types.localInit(name);
    }
};

/// Whether `node` is the `@import` of another package: by a name, which
/// is not one Zig gives every file.
fn importsPackage(tree: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node) orelse return false;
    if (params.len != 1 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return false;
    const name = literal(tree, params[0]) orelse return false;
    if (std.mem.endsWith(u8, name, ".zig")) return false;
    for ([_][]const u8{ "std", "builtin", "root" }) |own| {
        if (std.mem.eql(u8, name, own)) return false;
    }
    return true;
}

/// The path the concatenation `node` works out, should it end as a `.zig`
/// file's does, as `Build.paths` writes one: `src/{}.zig` for
/// `"src/" ++ name ++ ".zig"`. Allocated with `arena`.
fn joined(arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error!?[]const u8 {
    if (tree.nodeTag(node) != .array_cat) return null;
    var first, const last = tree.nodeData(node).node_and_node;
    const end = literal(tree, last) orelse return null;
    if (!std.mem.endsWith(u8, end, ".zig")) return null;
    for (0..8) |_| {
        if (tree.nodeTag(first) != .array_cat) break;
        first = tree.nodeData(first).node_and_node[0];
    }
    return try arena.print("{s}{{}}{s}", .{ literal(tree, first) orelse "", end });
}

/// The root file of each `addTest` the build script `tree` makes, where
/// the script writes it out (`rootOf`), copied into `arena`. `scratch`
/// holds the script's `locals`, which are made at the first `addTest`:
/// most files read as build scripts for their `*std.Build` parameter have
/// none.
fn testRoots(arena: Allocator, scratch: Allocator, tree: *const Ast, locals: *?Locals) Allocator.Error![]const TestRoot {
    var found: std.ArrayList(TestRoot) = .empty;
    var read: usize = 0;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (call.ast.params.len != 1 or !syntax.lastNameIs(tree, call.ast.fn_expr, "addTest")) continue;
        const module = fieldOf(tree, call.ast.params[0], "root_module") orelse continue;
        if (read == test_roots) break;
        read += 1;
        if (locals.* == null) locals.* = try .init(scratch, tree);
        const path = rootOf(tree, locals.*.?, module, 0) orelse continue;
        try found.append(arena, .{ .path = try arena.dupe(u8, path), .offset = tree.tokenStart(tree.firstToken(node)) });
    }
    return found.items;
}

/// The root source file of the module `value` is, as `b.path` is given
/// it: of a module written out (`writtenRoot`), of a local declared as one,
/// or of `tool.root_module` where `tool` is a local made with one
/// (`made`). Null for a path the script works out (`b.path(b.fmt(...))`),
/// a module from a dependency or a parameter, and anything more than a
/// few names away.
fn rootOf(tree: *const Ast, locals: Locals, value: Node.Index, depth: u8) ?[]const u8 {
    if (depth == 4) return null;
    return switch (tree.nodeTag(value)) {
        .identifier => rootOf(tree, locals, locals.of(tree, value) orelse return null, depth + 1),
        .field_access => rootOf(tree, locals, made(tree, locals, value) orelse return null, depth + 1),
        else => writtenRoot(tree, locals, value),
    };
}

/// The module `tool.root_module`, `access`, is: what the local `tool` was
/// made with, as in `b.addExecutable(.{ .root_module = ... })`.
fn made(tree: *const Ast, locals: Locals, access: Node.Index) ?Node.Index {
    const artifact, const field = tree.nodeData(access).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "root_module")) return null;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, locals.of(tree, artifact) orelse return null) orelse return null;
    if (call.ast.params.len != 1) return null;
    return fieldOf(tree, call.ast.params[0], "root_module");
}

/// The root source file `module` is made with, as `b.path` is given it:
/// of `b.createModule(.{ .root_source_file = b.path("tool.zig") })` or
/// `b.addModule(name, .{ ... })`.
fn writtenRoot(tree: *const Ast, locals: Locals, module: Node.Index) ?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, module) orelse return null;
    const callee = syntax.lastName(tree, call.ast.fn_expr) orelse "";
    if (!std.mem.eql(u8, callee, "createModule") and !std.mem.eql(u8, callee, "addModule")) return null;
    if (call.ast.params.len == 0) return null;
    const file = fieldOf(tree, call.ast.params[call.ast.params.len - 1], "root_source_file") orelse return null;
    var path_buffer: [1]Node.Index = undefined;
    const path = tree.fullCall(&path_buffer, file) orelse return null;
    if (path.ast.params.len != 1 or !locals.ownPath(tree, path.ast.fn_expr)) return null;
    return literal(tree, path.ast.params[0]);
}

/// The value the struct initializer `init` gives its field `name`.
fn fieldOf(tree: *const Ast, init: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    const full = tree.fullStructInit(&buffer, init) orelse return null;
    for (full.ast.fields) |value| {
        if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), name)) return value;
    }
    return null;
}

/// The name a top-level `member` declares, if it declares one.
fn declName(tree: *const Ast, member: Node.Index) ?[]const u8 {
    if (tree.nodeTag(member) == .fn_decl) {
        var buffer: [1]Node.Index = undefined;
        return identifier(tree, tree.fullFnProto(&buffer, member).?.name_token orelse return null);
    }
    const decl = tree.fullVarDecl(member) orelse return null;
    return identifier(tree, decl.ast.mut_token + 1);
}

fn hasBuildParam(tree: *const Ast) bool {
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buffer: [1]Node.Index = undefined;
        if (cached.buildParam(tree, tree.fullFnProto(&buffer, node).?) != null) return true;
    }
    return false;
}

/// Chains, each once: the list kept, the keys seen while scanning.
const Set = struct {
    list: std.ArrayList(Chain) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
};

const Scan = struct {
    /// What the summary keeps.
    arena: Allocator,
    /// What the scan needs only while it runs.
    scratch: Allocator,
    tree: *const Ast,
    /// The directory of the file, which its imports are relative to.
    dir: []const u8,
    /// The names the file declares at the top level: a chain from any
    /// other name, a local's or a parameter's, names nothing to reach.
    names: std.StringHashMapUnmanaged(void) = .empty,
    imports: std.ArrayList(Import) = .empty,
    imported: std.StringHashMapUnmanaged(void) = .empty,
    imports_std: bool = false,
    /// Whether it imports another module, by name.
    imports_modules: bool = false,
    build: bool,
    build_paths: std.ArrayList([]const u8) = .empty,
    build_dirs: std.ArrayList([]const u8) = .empty,
    /// A chain's key in a `Set`, reused.
    key: std.ArrayList(u8) = .empty,

    /// Adds to `set` every chain in `node`, in a type the file declares
    /// when `nested`, as `use` says the outermost one is used.
    fn walk(scan: *Scan, set: *Set, node: Node.Index, use: Chain.Use, nested: bool) Allocator.Error!void {
        const tree = scan.tree;
        // Nothing under a chain names more: its root is a name, or an
        // `@import` of a string.
        if (try scan.chain(node, use, nested)) |c| return scan.add(set, c);
        switch (tree.nodeTag(node)) {
            .field_access, .unwrap_optional => {
                // A chain off something that is not a name: `f().x`.
                return scan.walk(set, tree.nodeData(node).node_and_token[0], .plain, nested);
            },
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_"))
                    return scan.walk(set, rhs, .plain, nested);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                try scan.walk(set, call.ast.fn_expr, .plain, nested);
                const callee = call.ast.fn_expr;
                const arg_use: Chain.Use = if (syntax.lastNameIs(tree, callee, "refAllDeclsRecursive"))
                    .deep
                else if (syntax.lastNameIs(tree, callee, "refAllDecls")) .public else .whole;
                for (call.ast.params) |param| try scan.walk(set, param, arg_use, nested);
                if (scan.build and syntax.lastNameIs(tree, callee, "openDir")) {
                    for (call.ast.params) |param| if (literal(tree, param)) |dir| try scan.build_dirs.append(scan.arena, try scan.arena.dupe(u8, dir));
                }
                return;
            },
            .string_literal => if (scan.build) {
                if (literal(tree, node)) |text| if (std.mem.endsWith(u8, text, ".zig")) try scan.build_paths.append(scan.arena, try scan.arena.dupe(u8, text));
                return;
            },
            else => {},
        }
        var buffer: [2]Node.Index = undefined;
        const inner = nested or tree.fullContainerDecl(&buffer, node) != null;
        var kids: std.ArrayList(Node.Index) = .empty;
        defer kids.deinit(scan.scratch);
        try walked(scan.scratch, tree, node, &kids);
        for (kids.items) |kid| try scan.walk(set, kid, .whole, inner);
    }

    /// What the file says as a build script, once its declarations have
    /// been walked.
    fn script(scan: *Scan) Allocator.Error!Build {
        const tree = scan.tree;
        for (0..tree.nodes.len) |i| {
            if (try joined(scan.arena, tree, @fromBackingInt(@intCast(i)))) |path| try scan.build_paths.append(scan.arena, path);
        }
        var locals: ?Locals = null;
        const tests = try testRoots(scan.arena, scan.scratch, tree, &locals);
        if (scan.imports_modules) {
            if (locals == null) locals = try .init(scan.scratch, tree);
            if (locals.?.lends(tree)) try scan.build_paths.append(scan.arena, "{}");
        }
        return .{ .paths = scan.build_paths.items, .dirs = scan.build_dirs.items, .tests = tests };
    }

    /// `node` as a chain: a name, `@import` of a `.zig` file or `@This()`
    /// of the file, and the fields after it, allocated with `scratch`.
    /// Records an `@import` it starts from. Null for anything else.
    fn chain(scan: *Scan, node: Node.Index, use: Chain.Use, nested: bool) Allocator.Error!?Chain {
        const tree = scan.tree;
        var fields: std.ArrayList([]const u8) = .empty;
        var base = node;
        while (tree.nodeTag(base) == .field_access) {
            const lhs, const name = tree.nodeData(base).node_and_token;
            try fields.append(scan.scratch, identifier(tree, name));
            base = lhs;
        }
        std.mem.reverse([]const u8, fields.items);
        const root: Chain.Root = switch (tree.nodeTag(base)) {
            .identifier => root: {
                const name = identifier(tree, tree.nodeMainToken(base));
                if (std.mem.eql(u8, name, "_")) return null;
                break :root .{ .name = name };
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => root: {
                const builtin = tree.tokenSlice(tree.nodeMainToken(base));
                if (std.mem.eql(u8, builtin, "@This")) {
                    if (nested) return null;
                    break :root .self;
                }
                if (!std.mem.eql(u8, builtin, "@import")) return null;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, base).?;
                if (params.len != 1) return null;
                const written = literal(tree, params[0]) orelse return null;
                if (std.mem.eql(u8, written, "std")) {
                    scan.imports_std = true;
                    break :root .std;
                }
                // A module, by name: its tests never run in this one.
                if (!std.mem.endsWith(u8, written, ".zig")) {
                    scan.imports_modules = true;
                    return null;
                }
                const path = try std.Io.Dir.path.resolveAlloc(scan.scratch, &.{ scan.dir, written });
                const entry = try scan.imported.getOrPut(scan.scratch, path);
                if (!entry.found_existing) try scan.imports.append(scan.arena, .{
                    .path = try scan.arena.dupe(u8, path),
                    .written = try scan.arena.dupe(u8, written),
                });
                break :root .{ .file = path };
            },
            else => return null,
        };
        return .{ .root = root, .fields = fields.items, .use = use };
    }

    /// Adds `c` to `set`, kept, unless it holds it already.
    fn add(scan: *Scan, set: *Set, c: Chain) Allocator.Error!void {
        if (c.root == .name and !scan.names.contains(c.root.name)) return;
        const s = scan.scratch;
        scan.key.clearRetainingCapacity();
        try scan.key.append(s, @backingInt(c.use));
        switch (c.root) {
            .name => |name| try scan.key.print(s, "n{s}", .{name}),
            .file => |path| try scan.key.print(s, "f{s}", .{path}),
            .self => try scan.key.append(s, 's'),
            .std => try scan.key.append(s, 'S'),
        }
        for (c.fields) |field| try scan.key.print(s, ".{s}", .{field});
        const entry = try set.seen.getOrPut(s, scan.key.items);
        if (entry.found_existing) return;
        entry.key_ptr.* = try s.dupe(u8, scan.key.items);
        try set.list.append(scan.arena, try scan.keep(c));
    }

    /// `c` copied out of the scan's memory into the summary's.
    fn keep(scan: *Scan, c: Chain) Allocator.Error!Chain {
        const a = scan.arena;
        const fields = try a.alloc([]const u8, c.fields.len);
        for (fields, c.fields) |*kept, field| kept.* = try a.dupe(u8, field);
        return .{
            .root = switch (c.root) {
                .name => |name| .{ .name = try a.dupe(u8, name) },
                .file => |path| .{ .file = try a.dupe(u8, path) },
                .self => .self,
                .std => .std,
            },
            .fields = fields,
            .use = c.use,
        };
    }
};

/// A plain string literal's contents, in the source. Null for anything
/// else, or one with an escape, which no path here needs.
fn literal(tree: *const Ast, node: Node.Index) ?[]const u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    const text = tree.tokenSlice(tree.nodeMainToken(node));
    if (std.mem.findScalar(u8, text, '\\') != null) return null;
    return text[1 .. text.len - 1];
}

/// Appends to `out` the nodes under `node` that `Scan.walk` reads: its
/// children, save that a field of an enum, or a union's field written with
/// no type, gives only its alignment and value. The AST holds such a
/// field's name (`xml` of `enum { xml }`) as its type, as it holds a
/// tuple's `u8` in `struct { u8 }`, but the name names nothing.
fn walked(gpa: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    var buffer: [2]Node.Index = undefined;
    const decl = tree.fullContainerDecl(&buffer, node) orelse return children.append(gpa, tree, node, out);
    switch (tree.tokenTag(decl.ast.main_token)) {
        .keyword_enum, .keyword_union => {},
        else => return children.append(gpa, tree, node, out),
    }
    if (decl.ast.arg.unwrap()) |arg| try out.append(gpa, arg);
    for (decl.ast.members) |member| {
        if (tree.fullContainerField(member)) |field| if (field.ast.tuple_like) {
            for ([_]Node.OptionalIndex{ field.ast.align_expr, field.ast.value_expr }) |part| {
                if (part.unwrap()) |n| try out.append(gpa, n);
            }
            continue;
        };
        try out.append(gpa, member);
    }
}

/// The name `token` spells, `@"x"` as `x`, in the source.
fn identifier(tree: *const Ast, token: Ast.TokenIndex) []const u8 {
    const text = tree.tokenSlice(token);
    if (std.mem.startsWith(u8, text, "@\"") and std.mem.findScalar(u8, text, '\\') == null)
        return text[2 .. text.len - 1];
    return text;
}

/// One finding for each file in `files` with tests that nothing reached
/// refers to, by the file's index. Allocated with `arena`.
pub fn check(arena: Allocator, files: []const Summary) Allocator.Error![]const []const Finding {
    var r: Reach = try .init(arena, files);
    return findingsOf(&r);
}

/// `check`, over the files `r` was made with: for each, its tests that
/// never run (`unreached`), and, in a build script, each test step whose
/// root file holds no test (`Reach.untested`).
fn findingsOf(r: *Reach) Allocator.Error![]const []const Finding {
    const unrun = try unreached(r);
    const all = try r.arena.alloc([]const Finding, r.files.len);
    for (all, unrun, 0..) |*each, *maybe, f| {
        var list: std.ArrayList(Finding) = .empty;
        if (maybe.*) |finding| try list.append(r.arena, finding);
        try r.untested(f, &list);
        each.* = list.items;
    }
    return all;
}

/// One finding for each file with tests that nothing reached refers to,
/// by the file's index.
fn unreached(r: *Reach) Allocator.Error![]?Finding {
    const arena = r.arena;
    const files = r.files;
    try r.markRoots();
    try r.reachNamed();
    while (r.work.pop()) |item| switch (item) {
        .chains => |c| for (c.list) |each| try r.follow(c.file, each),
        .whole => |w| try r.whole(w.file, w.whole),
    };

    const findings = try arena.alloc(?Finding, files.len);
    @memset(findings, null);
    for (files, 0..) |file, f| {
        if (file.tests == 0 or r.analysed[f] or r.root[f] or r.hidden(file.path)) continue;
        // The importer named in the hint: one whose tests run, if any does.
        var importer: ?usize = null;
        for (r.importers[f].items) |i| {
            if (importer == null or (r.analysed[i] and !r.analysed[importer.?])) importer = i;
        }
        const by = importer orelse continue;
        findings[f] = .{
            .offset = file.first_test,
            .hint = try hint(arena, files[by], file.path, r.analysed[by]),
            .detail = .{ .unrun = .{ .tests = file.tests } },
        };
    }
    return findings;
}

/// How to reach `path` from `importer`, whose tests run if `runs`: by
/// the constant that imports it, if one does.
fn hint(arena: Allocator, importer: Summary, path: []const u8, runs: bool) Allocator.Error![]const u8 {
    const reference = reference: {
        for (importer.decls) |decl| {
            const init = decl.init orelse continue;
            if (init.fields.len == 0 and init.root == .file and std.mem.eql(u8, init.root.file, path))
                break :reference try arena.print("_ = {f};", .{std.zig.fmtId(decl.name)});
        }
        for (importer.imports) |import| {
            if (std.mem.eql(u8, import.path, path))
                break :reference try arena.print("_ = @import(\"{s}\");", .{import.written});
        }
        break :reference "_ = @import(\"std\");";
    };
    const where = if (importer.tests == 0)
        try arena.print("add `test {{ {s} }}` to {s}", .{ reference, importer.path })
    else
        try arena.print("add `{s}` to a test block in {s}", .{ reference, importer.path });
    if (runs) return where;
    return arena.print("{s}, and reach that file from a test too", .{where});
}

/// Which file a name written in one of the files checked leads to: the
/// constants set to an `@import`, and the declarations after them, as
/// `check` follows them. For hoard, which reads a call to a function
/// another file declares.
pub const Resolver = struct {
    reach: Reach,

    pub fn init(arena: Allocator, files: []const Summary) Allocator.Error!Resolver {
        return .{ .reach = try .init(arena, files) };
    }

    /// `check`, over the files it was made with, which are read once for
    /// both. To call once.
    pub fn check(r: *Resolver) Allocator.Error![]const []const Finding {
        return findingsOf(&r.reach);
    }

    /// The file `c`, written in file `f`, ends on, if it ends on one.
    pub fn fileOf(r: *Resolver, f: usize, c: Chain) Allocator.Error!?usize {
        return r.reach.chainTarget(f, c);
    }

    /// Where `node`, a name and the fields after it written in file `f`
    /// (`pool.release`, `lib.sock.Sock`), leads when that is another file:
    /// see `Lead`. Null when nothing shows it, as for the standard library
    /// when it is not checked, and when it leads to `f` itself, which a
    /// rule reads for itself. For twice and orphan, which read a function
    /// another file declares.
    pub fn leadElsewhere(r: *Resolver, arena: Allocator, f: usize, tree: *const Ast, node: Node.Index) Allocator.Error!?Lead {
        const c = try Chain.of(arena, tree, node) orelse return null;
        const lead = try r.reach.lead(f, c) orelse return null;
        return if (lead == .place and lead.place.file == f) null else lead;
    }
};

/// Where a name written in one file leads.
pub const Lead = union(enum) {
    /// To a declaration of a file checked.
    place: Place,
    /// To a file imported by path that is not among those checked, so
    /// what it declares cannot be read.
    unchecked,
};

/// A declaration, by the file that declares it and its names there, from
/// the top: `Sock` and `close` of sock.zig for `Sock.close`, with `Sock` a
/// constant set to `@import("sock.zig").Sock`. No names for the file
/// itself.
pub const Place = struct {
    file: usize,
    names: []const []const u8,
};

const Reach = struct {
    arena: Allocator,
    files: []const Summary,
    by_path: std.StringHashMapUnmanaged(usize),
    by_name: []std.StringHashMapUnmanaged(usize),
    /// What each file imports by path, and what imports it, of the files
    /// checked.
    imports: []std.ArrayList(usize),
    importers: []std.ArrayList(usize),
    /// The std.zig each file's `@import("std")` is, if it is one checked.
    std_of: []?usize,
    root: []bool,
    analysed: []bool,
    reached: [][]bool,
    /// What `whole` has been asked of each file already.
    wholes: []std.EnumSet(Whole),
    /// What each declaration set to a chain stands for, worked out once.
    stands: [][]Answer,
    work: std.ArrayList(Item) = .empty,

    const Item = union(enum) {
        chains: struct { file: usize, list: []const Chain },
        whole: struct { file: usize, whole: Whole },
    };

    /// What a declaration set to a chain stands for. One that is `asking`
    /// is set to itself, through others or not, and stands for nothing.
    const Answer = union(enum) { unasked, asking, known: ?Lead };

    /// Declaration `index` of file `file`.
    const Declared = struct { file: usize, index: usize };

    /// Which declarations of a file `whole` reaches.
    const Whole = enum {
        all,
        public,
        /// Every pub one, and those of each file a pub one imports.
        deep,
    };

    fn init(arena: Allocator, files: []const Summary) Allocator.Error!Reach {
        var r: Reach = .{
            .arena = arena,
            .files = files,
            .by_path = .empty,
            .by_name = try arena.alloc(std.StringHashMapUnmanaged(usize), files.len),
            .imports = try arena.alloc(std.ArrayList(usize), files.len),
            .importers = try arena.alloc(std.ArrayList(usize), files.len),
            .std_of = try arena.alloc(?usize, files.len),
            .root = try arena.alloc(bool, files.len),
            .analysed = try arena.alloc(bool, files.len),
            .reached = try arena.alloc([]bool, files.len),
            .wholes = try arena.alloc(std.EnumSet(Whole), files.len),
            .stands = try arena.alloc([]Answer, files.len),
        };
        @memset(r.root, false);
        @memset(r.analysed, false);
        @memset(r.wholes, .empty);
        for (files, 0..) |file, f| {
            try r.by_path.put(arena, file.path, f);
            r.by_name[f] = .empty;
            for (file.decls, 0..) |decl, d| try r.by_name[f].put(arena, decl.name, d);
            r.imports[f] = .empty;
            r.importers[f] = .empty;
            r.reached[f] = try arena.alloc(bool, file.decls.len);
            @memset(r.reached[f], false);
            r.stands[f] = try arena.alloc(Answer, file.decls.len);
            @memset(r.stands[f], .unasked);
        }
        // `@import("std")` is no edge: a program beside the standard library,
        // a benchmark, imports it as a module of its own.
        for (files, 0..) |file, f| {
            r.std_of[f] = if (file.imports_std) try r.stdAbove(file.path) else null;
            for (file.imports) |import| if (r.by_path.get(import.path)) |t| try r.edge(f, t);
        }
        return r;
    }

    fn edge(r: *Reach, f: usize, t: usize) Allocator.Error!void {
        if (t == f or std.mem.findScalar(usize, r.imports[f].items, t) != null) return;
        try r.imports[f].append(r.arena, t);
        try r.importers[t].append(r.arena, f);
    }

    /// The std.zig checked in the directory of `path` or the nearest one
    /// above it: the standard library's own files import it as `std`.
    fn stdAbove(r: *Reach, path: []const u8) Allocator.Error!?usize {
        var dir = std.Io.Dir.path.dirname(path);
        while (true) {
            const candidate = try std.Io.Dir.path.resolveAlloc(r.arena, &.{ dir orelse ".", "std.zig" });
            if (r.by_path.get(candidate)) |t| return t;
            dir = std.Io.Dir.path.dirname(dir orelse return null);
        }
    }

    /// The files whose tests run with nothing referring to them, analysed.
    /// The directories a path the build script `file` names may be
    /// relative to: its own, and, for a build helper, whose `b.path` is
    /// relative to the build root, each directory above it with a
    /// build.zig.
    fn basesOf(r: *Reach, file: Summary) Allocator.Error![]const []const u8 {
        var bases: std.ArrayList([]const u8) = .empty;
        try bases.append(r.arena, std.Io.Dir.path.dirname(file.path) orelse ".");
        for (r.files) |other| {
            if (!std.mem.eql(u8, std.Io.Dir.path.basename(other.path), "build.zig")) continue;
            const dir = std.Io.Dir.path.dirname(other.path) orelse ".";
            if (within(file.path, dir)) try bases.append(r.arena, dir);
        }
        return bases.items;
    }

    /// Appends to `list` a finding for each `addTest` of the build script
    /// `f` whose root file, one of those checked, holds no test and
    /// nothing else a test binary analyses: no `comptime` block, field or
    /// exported declaration (#432). The test runner is such a binary's
    /// root, so nothing of the file is analysed, `main` least of all.
    fn untested(r: *Reach, f: usize, list: *std.ArrayList(Finding)) Allocator.Error!void {
        const file = r.files[f];
        const build = file.build orelse return;
        if (build.tests.len == 0) return;
        const bases = try r.basesOf(file);
        for (build.tests) |step| {
            for (bases) |base| {
                const resolved = try std.Io.Dir.path.resolveAlloc(r.arena, &.{ base, step.path });
                const root = r.files[r.by_path.get(resolved) orelse continue];
                if (root.unparsed or root.tests > 0 or root.unasked) break;
                try list.append(r.arena, .{
                    .offset = step.offset,
                    .hint = "for the build to type-check the file, have the step depend on the compile step of what is built from it (`test_step.dependOn(&exe.step)`); to test it, give the file a test, one that names what it is to analyse (`test { _ = &main; }`)",
                    .detail = .{ .unrun = .{ .tests = 0, .root = step.path } },
                });
                break;
            }
        }
    }

    fn markRoots(r: *Reach) Allocator.Error!void {
        const files = r.files;
        try r.markUnparsed();
        for (files) |file| {
            const build = file.build orelse continue;
            for (try r.basesOf(file)) |base| {
                for (build.paths) |path| {
                    const resolved = try std.Io.Dir.path.resolveAlloc(r.arena, &.{ base, path });
                    if (r.by_path.get(resolved)) |t| r.root[t] = true;
                }
                for (build.dirs) |dir| {
                    const resolved = try std.Io.Dir.path.resolveAlloc(r.arena, &.{ base, dir });
                    for (files, 0..) |under, t| if (within(under.path, resolved)) {
                        r.root[t] = true;
                    };
                }
            }
        }
        try r.cycleRoots();
        for (r.root, 0..) |is_root, f| if (is_root) try r.analyse(f);
    }

    /// Makes a root of each file that could not be parsed, and takes what
    /// it may import, and what those files let others name, as reached
    /// (#467).
    fn markUnparsed(r: *Reach) Allocator.Error!void {
        for (r.files, 0..) |file, f| {
            if (!file.unparsed) continue;
            r.root[f] = true;
            for (file.imports) |import| if (r.by_path.get(import.path)) |t| {
                try r.work.append(r.arena, .{ .whole = .{ .file = t, .whole = .deep } });
            };
        }
    }

    /// Whether the tests of the file at `path` may run by way of a file
    /// that could not be parsed and does not show it.
    fn hidden(r: *const Reach, path: []const u8) bool {
        for (r.files) |file| switch (file.hides) {
            .nothing => {},
            .below => if (within(path, std.Io.Dir.path.dirname(file.path) orelse ".")) return true,
            .anything => return true,
        };
        return false;
    }

    /// Takes every declaration of each file named by itself as reached:
    /// what refers to it may not have been given, the root that runs its
    /// tests included. Not a build script, which no file imports.
    fn reachNamed(r: *Reach) Allocator.Error!void {
        for (r.files, 0..) |file, f| {
            if (file.named and file.build == null) try r.whole(f, .all);
        }
    }

    /// Makes roots of each import cycle, or lone file, that nothing outside
    /// it imports and that holds no root already, or whose root the build
    /// hides (`Cycles.hidesRoot`): of its files whose tests name another
    /// file, as a test root's do (`test { _ = forum; }`,
    /// `refAllDecls(@This())`), or of every file of it if none does.
    fn cycleRoots(r: *Reach) Allocator.Error!void {
        var cycles: Cycles = try .init(r);
        while (cycles.next()) |cycle| {
            if (cycles.isTop(cycle) or try cycles.hidesRoot(cycle)) {
                const gathered = cycles.holds(cycle, .gatherer);
                for (cycle) |f| if (!gathered or cycles.gatherer[f]) {
                    r.root[f] = true;
                };
            }
            cycles.passDown(cycle);
        }
    }

    /// The import cycles of the files checked, a lone file one as well,
    /// each after every one that imports it.
    const Cycles = struct {
        r: *Reach,
        /// By file: the cycle it is in, and whether its tests gather other
        /// files.
        component: []const usize,
        gatherer: []const bool,
        /// By cycle: whether a root whose tests gather imports it, however
        /// far up, which is known when it is its turn.
        below: []bool,
        /// The files still to read, those of a cycle together.
        rest: []const usize,
        /// What the build scripts may name unseen, once a cycle has asked.
        unseen: ?Unseen = null,

        fn init(r: *Reach) Allocator.Error!Cycles {
            const n = r.files.len;
            const component = try sccs(r.arena, r.imports);
            const gatherer = try r.arena.alloc(bool, n);
            for (gatherer, 0..) |*each, f| each.* = try r.gathers(f);
            const below = try r.arena.alloc(bool, n);
            @memset(below, false);
            const order = try r.arena.alloc(usize, n);
            for (order, 0..) |*f, i| f.* = i;
            std.mem.sortUnstable(usize, order, component, importersFirst);
            return .{ .r = r, .component = component, .gatherer = gatherer, .below = below, .rest = order };
        }

        /// `sccs` numbers a cycle after each one it imports.
        fn importersFirst(component: []const usize, a: usize, b: usize) bool {
            return component[a] > component[b];
        }

        fn next(cycles: *Cycles) ?[]const usize {
            const rest = cycles.rest;
            if (rest.len == 0) return null;
            const cycle = for (rest, 0..) |f, i| {
                if (cycles.component[f] != cycles.component[rest[0]]) break rest[0..i];
            } else rest;
            cycles.rest = rest[cycle.len..];
            return cycle;
        }

        /// Whether nothing outside `cycle` imports it, and it holds no root.
        fn isTop(cycles: *const Cycles, cycle: []const usize) bool {
            const component = cycles.component;
            for (cycle) |t| {
                if (cycles.r.root[t]) return false;
                for (cycles.r.importers[t].items) |f| if (component[f] != component[t]) return false;
            }
            return true;
        }

        /// Whether `cycle` holds a file whose tests gather others, or a
        /// root whose tests do.
        fn holds(cycles: *const Cycles, cycle: []const usize, what: enum { gatherer, gathering_root }) bool {
            for (cycle) |f| {
                if (cycles.gatherer[f] and (what == .gatherer or cycles.r.root[f])) return true;
            }
            return false;
        }

        /// Whether the build may hide a root in `cycle`: an app's, which
        /// its files import back and only its framework's build script
        /// names. What imports the cycle, or is a root in it, is then a
        /// part of the app given to a fuzz target or a tool as a module of
        /// its own (#535). Not where a root is known whose tests gather
        /// files, in the cycle or above it: that is the root to add a
        /// forgotten file to. Nor in a lone file, which no file of the app
        /// imports back.
        fn hidesRoot(cycles: *Cycles, cycle: []const usize) Allocator.Error!bool {
            if (cycle.len < 2 or cycles.below[cycles.component[cycle[0]]] or cycles.holds(cycle, .gathering_root)) return false;
            for (cycle) |f| {
                if (!cycles.gatherer[f]) continue;
                if (cycles.unseen == null) cycles.unseen = try .init(cycles.r);
                if (cycles.unseen.?.mayBe(cycles.r.files[f].path)) return true;
            }
            return false;
        }

        /// Tells the cycles that `cycle` imports of a root whose tests
        /// gather, in it or above.
        fn passDown(cycles: *Cycles, cycle: []const usize) void {
            if (!cycles.below[cycles.component[cycle[0]]] and !cycles.holds(cycle, .gathering_root)) return;
            for (cycle) |f| for (cycles.r.imports[f].items) |t| {
                cycles.below[cycles.component[t]] = true;
            };
        }
    };

    /// The files the build may make roots of without writing their paths
    /// out, by the build scripts given.
    const Unseen = struct {
        /// The directories the scripts' paths are relative to.
        dirs: []const []const u8,
        /// The paths they work out, from one of those.
        worked_out: []const []const u8,

        fn init(r: *Reach) Allocator.Error!Unseen {
            var dirs: std.ArrayList([]const u8) = .empty;
            var worked_out: std.ArrayList([]const u8) = .empty;
            for (r.files) |file| {
                const build = file.build orelse continue;
                const bases = try r.basesOf(file);
                // A build.zig below another is a package of its own.
                const own = std.mem.eql(u8, std.Io.Dir.path.basename(file.path), "build.zig");
                for (bases[0..if (own) 1 else bases.len]) |base| {
                    try dirs.append(r.arena, base);
                    for (build.paths) |path| {
                        if (std.mem.findScalar(u8, path, '{') == null) continue;
                        try worked_out.append(r.arena, try std.Io.Dir.path.resolveAlloc(r.arena, &.{ base, path }));
                    }
                }
            }
            return .{ .dirs = dirs.items, .worked_out = worked_out.items };
        }

        /// Whether the file at `path` may be one: it is what a script works
        /// out, or no build script of its was given.
        fn mayBe(unseen: Unseen, path: []const u8) bool {
            for (unseen.worked_out) |named| if (fits(path, named)) return true;
            for (unseen.dirs) |dir| if (within(path, dir)) return false;
            return true;
        }
    };

    /// Whether a test of file `f` names another file, or the file's own
    /// declarations as a whole: a test root's `_ = forum;` or
    /// `refAllDecls(@This())`.
    fn gathers(r: *Reach, f: usize) Allocator.Error!bool {
        for (r.files[f].tested) |c| {
            if (c.root == .self and c.fields.len == 0 and c.use != .plain) return true;
            const t = try r.chainTarget(f, c) orelse continue;
            if (t != f) return true;
        }
        return false;
    }

    fn analyse(r: *Reach, f: usize) Allocator.Error!void {
        if (r.analysed[f]) return;
        r.analysed[f] = true;
        try r.work.append(r.arena, .{ .chains = .{ .file = f, .list = r.files[f].always } });
    }

    fn reach(r: *Reach, f: usize, d: usize) Allocator.Error!void {
        try r.analyse(f);
        if (r.reached[f][d]) return;
        r.reached[f][d] = true;
        try r.work.append(r.arena, .{ .chains = .{ .file = f, .list = r.files[f].decls[d].refs } });
    }

    fn whole(r: *Reach, f: usize, which: Whole) Allocator.Error!void {
        if (r.wholes[f].contains(which)) return;
        r.wholes[f].insert(which);
        try r.analyse(f);
        for (r.files[f].decls, 0..) |decl, d| {
            if (which != .all and !decl.public) continue;
            try r.reach(f, d);
            if (which == .deep) if (try r.aliasOf(f, d)) |t| try r.work.append(r.arena, .{ .whole = .{ .file = t, .whole = .deep } });
        }
    }

    /// Reaches what `c`, in file `f`, names.
    fn follow(r: *Reach, f: usize, c: Chain) Allocator.Error!void {
        var target: ?usize = switch (c.root) {
            .name => |name| target: {
                const d = r.by_name[f].get(name) orelse return;
                try r.reach(f, d);
                break :target try r.aliasOf(f, d);
            },
            .file => |path| target: {
                const t = r.by_path.get(path) orelse return;
                try r.analyse(t);
                break :target t;
            },
            .self => f,
            .std => target: {
                const t = r.std_of[f] orelse return;
                try r.analyse(t);
                break :target t;
            },
        };
        for (c.fields) |field| {
            const t = target orelse return;
            const d = r.by_name[t].get(field) orelse return;
            try r.reach(t, d);
            target = try r.aliasOf(t, d);
        }
        const t = target orelse return;
        const which: Whole = switch (c.use) {
            .plain => return r.analyse(t),
            // Another file names only its pub declarations.
            .whole => if (t == f) .all else .public,
            .public => .public,
            .deep => .deep,
        };
        try r.work.append(r.arena, .{ .whole = .{ .file = t, .whole = which } });
    }

    /// The file declaration `d` of file `f` stands for, if it stands for
    /// one: `const s3 = @import("s3.zig");`, or `const T = other.s3;`.
    fn aliasOf(r: *Reach, f: usize, d: usize) Allocator.Error!?usize {
        if (r.files[f].decls[d].init == null) return null;
        return fileOf(try r.standsFor(.{ .file = f, .index = d }));
    }

    /// The file chain `c`, in file `f`, ends on, if it ends on one.
    fn chainTarget(r: *Reach, f: usize, c: Chain) Allocator.Error!?usize {
        return fileOf(try r.lead(f, c));
    }

    /// The file `to` is, when it is a file and nothing in one.
    fn fileOf(to: ?Lead) ?usize {
        return switch (to orelse return null) {
            .unchecked => null,
            .place => |place| if (place.names.len == 0) place.file else null,
        };
    }

    /// Where chain `c`, in file `f`, leads: through each constant set to a
    /// chain, an `@import` or another file's declaration, to the file that
    /// declares what it names.
    fn lead(r: *Reach, f: usize, c: Chain) Allocator.Error!?Lead {
        var steps = try r.begin(f, c);
        while (try r.advance(&steps)) |needed| _ = try r.standsFor(needed);
        return steps.ended;
    }

    /// What `declared`, set to a chain, stands for. Each declaration on the
    /// way is worked out once and kept, so an alias of an alias costs its
    /// own length however often it is named (#463), and those that wait on
    /// another are held in a list, so no chain of them is too long.
    fn standsFor(r: *Reach, declared: Declared) Allocator.Error!?Lead {
        const Waiting = struct { declared: Declared, steps: Steps };
        var waiting: std.ArrayList(Waiting) = .empty;
        var next: ?Declared = if (r.answer(declared).* == .unasked) declared else null;
        while (true) {
            if (next) |each| {
                r.answer(each).* = .asking;
                try waiting.append(r.arena, .{ .declared = each, .steps = try r.begin(each.file, r.files[each.file].decls[each.index].init.?) });
            }
            if (waiting.items.len == 0) break;
            const last = &waiting.items[waiting.items.len - 1];
            next = try r.advance(&last.steps);
            if (next != null) continue;
            r.answer(last.declared).* = .{ .known = last.steps.ended };
            _ = waiting.pop();
        }
        return switch (r.answer(declared).*) {
            .unasked, .asking => null,
            .known => |known| known,
        };
    }

    fn answer(r: *Reach, declared: Declared) *Answer {
        return &r.stands[declared.file][declared.index];
    }

    /// How far a chain has been followed: to a file, with the names still
    /// to look up there, or to where it leads.
    const Steps = union(enum) {
        at: struct { file: usize, rest: []const []const u8 },
        ended: ?Lead,
    };

    /// The most names below a file's top a chain is followed to. Nobody
    /// nests types so deep, and what is kept for each declaration stays
    /// short.
    const most_names = 64;

    /// Chain `c` of file `f`, with none of its names looked up.
    fn begin(r: *Reach, f: usize, c: Chain) Allocator.Error!Steps {
        return switch (c.root) {
            .name => |name| .{ .at = .{ .file = f, .rest = try std.mem.concat(r.arena, []const u8, &.{ &.{name}, c.fields }) } },
            .file => |path| if (r.by_path.get(path)) |t| .{ .at = .{ .file = t, .rest = c.fields } } else .{ .ended = .unchecked },
            .self => .{ .at = .{ .file = f, .rest = c.fields } },
            .std => if (r.std_of[f]) |t| .{ .at = .{ .file = t, .rest = c.fields } } else .{ .ended = null },
        };
    }

    /// Follows `steps` until it has ended, and returns null, or until it
    /// needs what a declaration not asked about yet stands for, and
    /// returns that one.
    fn advance(r: *Reach, steps: *Steps) Allocator.Error!?Declared {
        while (true) {
            const at = switch (steps.*) {
                .ended => return null,
                .at => |at| at,
            };
            // A declaration of its own, such as a type: what is left are
            // its names in the file.
            const index = r.aliasNamed(at.file, at.rest) orelse {
                steps.* = .{ .ended = .{ .place = .{ .file = at.file, .names = at.rest } } };
                return null;
            };
            steps.* = switch (r.stands[at.file][index]) {
                .unasked => return .{ .file = at.file, .index = index },
                .asking => .{ .ended = null },
                .known => |known| try r.past(known, at.rest[1..]),
            };
        }
    }

    /// The declaration of file `f` the first of `names` is, when it is set
    /// to a chain.
    fn aliasNamed(r: *const Reach, f: usize, names: []const []const u8) ?usize {
        if (names.len == 0) return null;
        const d = r.by_name[f].get(names[0]) orelse return null;
        return if (r.files[f].decls[d].init == null) null else d;
    }

    /// Where the names `rest` of what `to` is lead on from.
    fn past(r: *Reach, to: ?Lead, rest: []const []const u8) Allocator.Error!Steps {
        const place = switch (to orelse return .{ .ended = null }) {
            .unchecked => return .{ .ended = .unchecked },
            .place => |place| place,
        };
        if (place.names.len == 0) return .{ .at = .{ .file = place.file, .rest = rest } };
        if (place.names.len + rest.len > most_names) return .{ .ended = null };
        return .{ .ended = .{ .place = .{ .file = place.file, .names = try std.mem.concat(r.arena, []const u8, &.{ place.names, rest }) } } };
    }
};

/// Whether `path` is one that `named`, a path with braces around what a
/// build script works out, may turn out to be: `src/app.zig` is for
/// `src/{s}.zig`.
fn fits(path: []const u8, named: []const u8) bool {
    const open = std.mem.findScalar(u8, named, '{') orelse return false;
    const close = std.mem.findScalarLast(u8, named, '}') orelse return false;
    if (close < open or path.len < open + named.len - (close + 1)) return false;
    return std.mem.startsWith(u8, path, named[0..open]) and std.mem.endsWith(u8, path, named[close + 1 ..]);
}

/// Whether `path` is `dir` or inside it, both cleaned as walk cleans them.
fn within(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, ".")) return !std.Io.Dir.path.isAbsolute(path) and !std.mem.startsWith(u8, path, "..");
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or std.Io.Dir.path.isSep(path[dir.len]);
}

/// The strongly connected component of each file in the graph of
/// `imports`, numbered from 0. Tarjan's algorithm, with its own stack.
fn sccs(arena: Allocator, imports: []const std.ArrayList(usize)) Allocator.Error![]usize {
    const n = imports.len;
    const unvisited = std.math.maxInt(usize);
    const index = try arena.alloc(usize, n);
    const low = try arena.alloc(usize, n);
    const on_stack = try arena.alloc(bool, n);
    const component = try arena.alloc(usize, n);
    @memset(index, unvisited);
    @memset(on_stack, false);
    var stack: std.ArrayList(usize) = .empty;
    const Frame = struct { file: usize, next: usize };
    var frames: std.ArrayList(Frame) = .empty;
    var counter: usize = 0;
    var components: usize = 0;
    for (0..n) |start| {
        if (index[start] != unvisited) continue;
        try frames.append(arena, .{ .file = start, .next = 0 });
        index[start] = counter;
        low[start] = counter;
        counter += 1;
        try stack.append(arena, start);
        on_stack[start] = true;
        while (frames.items.len > 0) {
            const frame = &frames.items[frames.items.len - 1];
            const v = frame.file;
            const next = imports[v].items;
            if (frame.next < next.len) {
                const w = next[frame.next];
                frame.next += 1;
                if (index[w] == unvisited) {
                    index[w] = counter;
                    low[w] = counter;
                    counter += 1;
                    try stack.append(arena, w);
                    on_stack[w] = true;
                    try frames.append(arena, .{ .file = w, .next = 0 });
                } else if (on_stack[w]) low[v] = @min(low[v], index[w]);
                continue;
            }
            _ = frames.pop();
            if (frames.items.len > 0) {
                const parent = frames.items[frames.items.len - 1].file;
                low[parent] = @min(low[parent], low[v]);
            }
            if (low[v] == index[v]) {
                while (stack.pop()) |w| {
                    on_stack[w] = false;
                    component[w] = components;
                    if (w == v) break;
                }
                components += 1;
            }
        }
    }
    return component;
}

/// Runs the rule over `sources`, each a path and its source, and compares
/// one line per finding, `path:line:col tests | hint`, in their order.
/// The paths are cleaned as walk cleans them, which on Windows makes every
/// separator `\`, and are compared with `/`.
fn expectUnrun(sources: []const [2][:0]const u8, expected: []const u8) !void {
    return expectUnrunNamed(sources, &.{}, expected);
}

/// `expectUnrun`, with the paths in `named` named on the command line by
/// themselves, and the others found under a directory given.
fn expectUnrunNamed(sources: []const [2][:0]const u8, named: []const []const u8, expected: []const u8) !void {
    return expectUnrunOf(sources, .{ .named = named }, expected);
}

/// What `expectUnrunOf` is told of the files.
const Given = struct {
    named: []const []const u8 = &.{},
    /// The one file that does not parse.
    broken: ?[]const u8 = null,
    /// The one file that cannot be read.
    unread: ?[]const u8 = null,
};

fn expectUnrunOf(sources: []const [2][:0]const u8, given: Given, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summaries = try arena.alloc(Summary, sources.len);
    for (sources, summaries) |file, *summary| {
        var tree = try Ast.parse(gpa, file[1], .{});
        defer tree.deinit(gpa);
        const broken = given.broken != null and std.mem.eql(u8, given.broken.?, file[0]);
        try std.testing.expectEqual(broken, tree.errors.len > 0);
        const cleaned = try std.Io.Dir.path.resolveAlloc(arena, &.{file[0]});
        const unread = given.unread != null and std.mem.eql(u8, given.unread.?, file[0]);
        summary.* = if (unread) try unparsed(arena, cleaned, null) else try summarize(gpa, arena, cleaned, &tree);
        for (given.named) |path| {
            if (std.mem.eql(u8, path, file[0])) summary.named = true;
        }
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (try check(arena, summaries), sources) |findings, file| for (findings) |finding| {
        const loc = report.location(file[1], finding.offset);
        if (finding.detail.unrun.root.len > 0) {
            try out.writer.print("{s}:{d}:{d} tests {s}, which has none\n", .{ file[0], loc.line + 1, loc.column + 1, finding.detail.unrun.root });
            continue;
        }
        try out.writer.print("{s}:{d}:{d} {d} | {s}\n", .{ file[0], loc.line + 1, loc.column + 1, finding.detail.unrun.tests, finding.hint });
    };
    std.mem.replaceScalar(u8, out.written(), std.Io.Dir.path.sep, '/');
    try expect.findings(@src(), expected, out.written());
}

/// A file of `S3`, whose tests run when it is analysed, as `zig test`
/// shows of every case below (Zig 0.17.0).
const s3_source =
    \\const std = @import("std");
    \\pub const S3 = struct { n: u32 };
    \\pub fn g() u32 { return 1; }
    \\test "s3" { try std.testing.expect(g() == 1); }
    \\
;

test "a file whose importer's tests never name it (#108)" {
    // ekur's storage.zig before 851b8c9.
    try expectUnrun(&.{
        .{
            "root.zig",
            \\pub const storage = @import("storage.zig");
            \\test { _ = storage; }
            \\
        },
        .{
            "storage.zig",
            \\pub const s3 = @import("storage/s3.zig");
            \\pub const S3 = s3.S3;
            \\pub fn checkKey(k: []const u8) bool { return k.len > 0; }
            \\test "storage" { _ = checkKey("a"); }
            \\
        },
        .{ "storage/s3.zig", s3_source },
    },
        \\storage/s3.zig:4:1 1 | add `_ = s3;` to a test block in storage.zig
        \\
    );
}

test "not reported: what a test reaches refers to the file, as zig test runs its tests" {
    // A test names a declaration of it; a test calls a function whose
    // return type is from it; it is a type a test uses; an import in a
    // function a test calls; `_ = alias;`; refAllDecls over a pub import.
    try expectUnrun(&.{
        .{
            "a/root.zig",
            \\pub const s3 = @import("s3.zig");
            \\pub const S3 = s3.S3;
            \\test { const x: S3 = .{ .n = 1 }; _ = x; }
            \\
        },
        .{ "a/s3.zig", s3_source },
        .{
            "e/root.zig",
            \\const s3 = @import("s3.zig");
            \\fn make() s3.S3 { return .{ .n = 1 }; }
            \\test { _ = make(); }
            \\
        },
        .{ "e/s3.zig", s3_source },
        .{
            "k/root.zig",
            \\const Foo = @import("s3.zig");
            \\test { var x: Foo = undefined; _ = &x; }
            \\
        },
        .{ "k/s3.zig", s3_source },
        .{
            "m/root.zig",
            \\fn f() u32 { const m = @import("s3.zig"); return m.g(); }
            \\test { _ = f(); }
            \\
        },
        .{ "m/s3.zig", s3_source },
        .{
            "b/root.zig",
            \\const s3 = @import("s3.zig");
            \\test { _ = s3; }
            \\
        },
        .{ "b/s3.zig", s3_source },
        .{
            "c/root.zig",
            \\pub const s3 = @import("s3.zig");
            \\test { @import("std").testing.refAllDecls(@This()); }
            \\
        },
        .{ "c/s3.zig", s3_source },
    }, "");
}

test "an import nothing a test reaches names, a pub fn no test calls" {
    try expectUnrun(&.{
        .{
            "l/root.zig",
            \\const s3 = @import("s3.zig");
            \\test "names nothing" {}
            \\
        },
        .{ "l/s3.zig", s3_source },
        .{
            "n/root.zig",
            \\const s3 = @import("s3.zig");
            \\pub fn api() u32 { return s3.g(); }
            \\test "names nothing in s3" {}
            \\
        },
        .{ "n/s3.zig", s3_source },
    },
        \\l/s3.zig:4:1 1 | add `_ = s3;` to a test block in l/root.zig
        \\n/s3.zig:4:1 1 | add `_ = s3;` to a test block in n/root.zig
        \\
    );
}

test "refAllDecls reaches pub declarations only; refAllDeclsRecursive the files they import too" {
    try expectUnrun(&.{
        .{
            "d/root.zig",
            \\const s3 = @import("s3.zig");
            \\test { @import("std").testing.refAllDecls(@This()); }
            \\
        },
        .{ "d/s3.zig", s3_source },
        .{
            "r/root.zig",
            \\pub const mid = @import("mid.zig");
            \\test { @import("std").testing.refAllDeclsRecursive(@This()); }
            \\
        },
        .{
            "r/mid.zig",
            \\pub const s3 = @import("s3.zig");
            \\
        },
        .{ "r/s3.zig", s3_source },
    },
        \\d/s3.zig:4:1 1 | add `_ = s3;` to a test block in d/root.zig
        \\
    );
}

test "roots: a path a build script names, a directory it opens, a path a build helper names" {
    // Each file here would be reported if it were not a root: lib.zig's
    // importer is an executable's root, whose `main` no test reaches;
    // util.zig's importer's tests do not name it; extra.zig's importer is
    // never reached.
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    _ = b.path("src/main.zig");
            \\    _ = b.path("src/lib.zig");
            \\    var dir = b.root.openDir(b.graph.io, "test", .{ .iterate = true }) catch return;
            \\    defer dir.close(b.graph.io);
            \\}
            \\
        },
        .{
            "build/helper.zig",
            \\const std = @import("std");
            \\pub fn add(b: *std.Build) void {
            \\    _ = b.path("src/extra.zig");
            \\}
            \\
        },
        .{
            "src/main.zig",
            \\const lib = @import("lib.zig");
            \\const extra = @import("extra.zig");
            \\pub fn main() void { _ = lib.s3; _ = extra; }
            \\
        },
        .{
            "src/lib.zig",
            \\pub const s3 = @import("s3.zig");
            \\test { _ = s3; }
            \\
        },
        .{ "src/s3.zig", s3_source },
        .{ "src/extra.zig", "test \"extra\" {}\n" },
        .{
            "test/a_test.zig",
            \\const util = @import("util.zig");
            \\test "names nothing" {}
            \\
        },
        .{ "test/util.zig", "test \"util\" {}\n" },
    }, "");
}

test "roots: an import cycle nothing outside it imports, unless a build script names a root in it" {
    try expectUnrun(&.{
        .{
            "loop/a.zig",
            \\const b = @import("b.zig");
            \\test "a" {}
            \\
        },
        .{
            "loop/b.zig",
            \\const a = @import("a.zig");
            \\test "b" {}
            \\
        },
        .{
            "named/build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void { _ = b.path("a.zig"); }
            \\
        },
        .{
            "named/a.zig",
            \\const b = @import("b.zig");
            \\test "a" {}
            \\
        },
        .{
            "named/b.zig",
            \\const a = @import("a.zig");
            \\test "b" {}
            \\
        },
    },
        \\named/b.zig:2:1 1 | add `_ = b;` to a test block in named/a.zig
        \\
    );
}

test "roots: in a cycle the build hides the root of, the files whose tests name another file (#141)" {
    try expectUnrun(&.{
        .{
            "hidden/build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void { _ = b.path(b.fmt("src/{s}.zig", .{"app"})); }
            \\
        },
        .{
            "hidden/src/app.zig",
            \\pub const routes = @import("routes.zig");
            \\const forum = @import("forum.zig");
            \\test { _ = forum; }
            \\
        },
        .{ "hidden/src/forum.zig", "pub fn f() u32 { return 1; }\ntest \"forum\" {}\n" },
        .{
            "hidden/src/routes.zig",
            \\const latest = @import("live/latest.zig");
            \\pub fn home() u32 { return latest.count(); }
            \\
        },
        .{
            "hidden/src/live/latest.zig",
            \\const app = @import("../app.zig");
            \\pub fn count() u32 { return 1; }
            \\test "count is never run" {}
            \\pub fn name() []const u8 { _ = app.routes; return "latest"; }
            \\
        },
        .{
            "gathered/app.zig",
            \\pub const routes = @import("routes.zig");
            \\test { _ = routes; }
            \\
        },
        .{
            "gathered/routes.zig",
            \\const latest = @import("latest.zig");
            \\test { _ = latest; }
            \\
        },
        .{
            "gathered/latest.zig",
            \\const app = @import("app.zig");
            \\test "latest" {}
            \\pub fn name() void { _ = app.routes; }
            \\
        },
        .{
            "reflected/a.zig",
            \\const b = @import("b.zig");
            \\const c = @import("c.zig");
            \\test { _ = c; }
            \\
        },
        .{
            "reflected/b.zig",
            \\const std = @import("std");
            \\const a = @import("a.zig");
            \\test { std.testing.refAllDecls(@This()); }
            \\
        },
        .{ "reflected/c.zig", "test \"c\" {}\n" },
    },
        \\hidden/src/live/latest.zig:3:1 1 | add `test { _ = latest; }` to hidden/src/routes.zig, and reach that file from a test too
        \\
    );
}

/// An app whose root, src/app.zig, its files import back, and a part of it
/// that a module of its own has as its root, src/part.zig, for the tests of
/// fuzz.zig (#535).
const app_with_part = [_][2][:0]const u8{
    .{
        "src/app.zig",
        \\pub const routes = @import("routes.zig");
        \\pub const name = "app";
        \\test { _ = routes; }
        \\
    },
    .{
        "src/routes.zig",
        \\const app = @import("app.zig");
        \\pub fn home() []const u8 { return app.name; }
        \\pub fn count() u32 { return 1; }
        \\test "home" { _ = home(); }
        \\
    },
    .{ "src/part.zig", "pub const routes = @import(\"routes.zig\");\n" },
    .{
        "fuzz.zig",
        \\const part = @import("part");
        \\test "home, from outside" { _ = part.routes.home(); }
        \\
    },
};

/// Both of the app's files reported.
const app_unrun =
    \\src/app.zig:3:1 1 | add `_ = app;` to a test block in src/routes.zig, and reach that file from a test too
    \\src/routes.zig:4:1 1 | add `test { _ = routes; }` to src/part.zig
    \\
;

/// A build script that names the part's root and the fuzz target's, with
/// `body` in it and `top` above it.
fn appBuild(comptime top: []const u8, comptime body: []const u8) [2][:0]const u8 {
    return .{ "build.zig", "const std = @import(\"std\");\n" ++ top ++
        "\npub fn build(b: *std.Build) void {\n    _ = b.path(\"src/part.zig\");\n    _ = b.path(\"fuzz.zig\");\n    " ++ body ++ "\n}\n" };
}

test "not reported: an app the build hides the root of, a file of which another module's root imports (#535)" {
    inline for (.{
        // A path the script works out, which app.zig's fits.
        appBuild("", "_ = b.path(b.fmt(\"src/{s}.zig\", .{\"app\"}));"),
        appBuild("", "_ = b.path(b.fmt(\"{s}/{s}.zig\", .{ \"src\", \"app\" }));"),
        appBuild("const name = \"app\";", "_ = b.path(\"src/\" ++ name ++ \".zig\");"),
        appBuild("const dir = \"src\";\nconst name = \"app\";", "_ = b.path(dir ++ \"/\" ++ name ++ \".zig\");"),
        // Another package's function handed the build.
        appBuild("const framework = @import(\"framework\");", "_ = framework.addApp(b, .{ .name = \"app\" });"),
        appBuild("", "_ = @import(\"framework\").build.addApp(b, .{});"),
        appBuild("const addApp = @import(\"framework\").addApp;", "addApp(b);"),
        appBuild("const Kit = @import(\"framework\").Kit(.{ .tests = true });", "const kit = Kit.init(.{ .owner = b });\n    _ = kit;"),
        appBuild("", "const framework = @import(\"framework\");\n    framework.add(&.{ .b = b });"),
    }) |script| try expectUnrun(&(app_with_part ++ .{script}), "");
    // No build script given.
    try expectUnrun(&app_with_part, "");
    // One of another project's is, and it is a build helper that hands on
    // the build.
    try expectUnrun(&(app_with_part ++ .{.{ "example/build.zig", "const std = @import(\"std\");\npub fn build(_: *std.Build) void {}\n" }}), "");
    try expectUnrun(&(app_with_part ++ .{
        appBuild("const helper = @import(\"build/app.zig\");", "helper.add(b);"),
        .{
            "build/app.zig",
            \\const std = @import("std");
            \\const framework = @import("framework");
            \\pub fn add(b: *std.Build) void { framework.addApp(b, .{}); }
            \\
        },
    }), "");
}

test "an app a module's root imports, when the build hides no root (#535)" {
    inline for (.{
        appBuild("", ""),
        // Paths that app.zig's does not fit.
        appBuild("", "_ = b.path(b.fmt(\"examples/{s}.zig\", .{\"app\"}));"),
        appBuild("", "_ = b.path(b.fmt(\"src/{s}_test.zig\", .{\"app\"}));"),
        appBuild("", "_ = b.path(b.fmt(\"src/{s}.zon\", .{\"app\"}));"),
        appBuild("const name = \"app\";", "_ = b.path(\"examples/\" ++ name ++ \".zig\");"),
        // The build handed to a function of the script's own, of another of
        // its files or of std, and only a part of it to another package's.
        appBuild("fn addApp(b: *std.Build) void {\n    _ = b;\n}", "addApp(b);"),
        appBuild("const helper = @import(\"helper.zig\");\nconst framework = @import(\"framework\");", "helper.addApp(b);"),
        appBuild("const framework = @import(\"framework\");", "_ = std.Build.Step.Run.create(b, \"app\");"),
        appBuild("const framework = @import(\"framework\");", "_ = framework.version(b.graph.host, .{ .root = b.path(\"src\") });"),
        appBuild("const framework = @import(\"framework\");", "b.installArtifact(b.addTest(.{ .root_module = framework.module }));"),
    }) |script| try expectUnrun(&(app_with_part ++ .{script}), app_unrun);
    // Another project's build script hides its own roots, not these.
    try expectUnrun(&(app_with_part ++ .{
        appBuild("", ""),
        .{
            "example/build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void { @import("framework").addApp(b, .{}); }
            \\
        },
    }), app_unrun);
}

test "not reported: a part of a hidden app that is in its import cycle, or whose own tests reach into it (#535)" {
    const hidden = comptime appBuild("const framework = @import(\"framework\");", "framework.addApp(b, .{});");
    // part.zig's tests run, as fuzz.zig's do: they name a function of
    // routes.zig that says nothing of the app.
    const tested = "const routes = @import(\"routes.zig\");\ntest \"count\" { _ = routes.count(); }\n";
    try expectUnrun(&.{
        app_with_part[0],
        .{
            "src/routes.zig",
            \\const app = @import("app.zig");
            \\const forum = @import("forum.zig");
            \\pub fn count() u32 { return 1; }
            \\pub fn home() []const u8 { _ = forum; return app.name; }
            \\
        },
        .{ "src/forum.zig", "const app = @import(\"app.zig\");\ntest \"forum\" { _ = app.name; }\n" },
        .{ "src/part.zig", tested },
        hidden,
    },
        \\src/forum.zig:2:1 1 | add `test { _ = forum; }` to src/routes.zig
        \\
    );
    try expectUnrun(&.{
        .{
            "src/app.zig",
            \\pub const routes = @import("routes.zig");
            \\const forum = @import("forum.zig");
            \\pub const part = @import("part.zig");
            \\pub const name = "app";
            \\test { _ = routes; _ = forum; }
            \\
        },
        app_with_part[1],
        .{ "src/forum.zig", "const app = @import(\"app.zig\");\ntest \"forum\" { _ = app.name; }\n" },
        .{ "src/part.zig", tested },
        hidden,
    }, "");
}

test "a file no test reaches, in a project whose build script may hide a root (#535)" {
    const hidden = comptime appBuild("const framework = @import(\"framework\");", "framework.addApp(b, .{});\n    _ = b.path(\"src/root.zig\");");
    // The root is known: its tests gather others, and forgot net.zig,
    // whose tests do as well.
    const net = [_][2][:0]const u8{
        .{
            "src/net.zig",
            \\pub const tcp = @import("tcp.zig");
            \\test { _ = tcp; }
            \\
        },
        .{
            "src/tcp.zig",
            \\const net = @import("net.zig");
            \\test "tcp" { _ = net.tcp; }
            \\
        },
        hidden,
    };
    const net_unrun =
        \\src/net.zig:2:1 1 | add `_ = net;` to a test block in {s}
        \\src/tcp.zig:2:1 1 | add `_ = tcp;` to a test block in src/net.zig, and reach that file from a test too
        \\
    ;
    try expectUnrun(&(net ++ .{
        .{
            "src/root.zig",
            \\pub const net = @import("net.zig");
            \\pub const log = @import("log.zig");
            \\test { _ = log; }
            \\
        },
        .{ "src/log.zig", "test \"log\" {}\n" },
    }), std.fmt.comptimePrint(net_unrun, .{"src/root.zig"}));
    // The same through a file between them.
    try expectUnrun(&(net ++ .{
        .{
            "src/root.zig",
            \\pub const lib = @import("lib.zig");
            \\test { _ = lib; }
            \\
        },
        .{ "src/lib.zig", "pub const net = @import(\"net.zig\");\ntest \"lib\" {}\n" },
    }), std.fmt.comptimePrint(net_unrun, .{"src/lib.zig"}));
    // In one cycle with that root.
    try expectUnrun(&.{
        .{
            "src/root.zig",
            \\pub const net = @import("net.zig");
            \\pub const log = @import("log.zig");
            \\test { _ = log; }
            \\
        },
        .{ "src/log.zig", "test \"log\" {}\n" },
        .{
            "src/net.zig",
            \\const root = @import("root.zig");
            \\pub const tcp = @import("tcp.zig");
            \\test { _ = tcp; }
            \\
        },
        .{ "src/tcp.zig", "test \"tcp\" {}\n" },
        hidden,
    },
        \\src/net.zig:3:1 1 | add `_ = net;` to a test block in src/root.zig
        \\src/tcp.zig:1:1 1 | add `_ = tcp;` to a test block in src/net.zig, and reach that file from a test too
        \\
    );
    // A file that no other imports back, and a cycle no file of which
    // names another in a test.
    try expectUnrun(&.{
        .{
            "src/root.zig",
            \\const storage = @import("storage.zig");
            \\const a = @import("a.zig");
            \\pub fn main() void { _ = storage; _ = a; }
            \\
        },
        .{
            "src/storage.zig",
            \\const s3 = @import("s3.zig");
            \\test { _ = s3; }
            \\
        },
        .{ "src/s3.zig", "test \"s3\" {}\n" },
        .{
            "src/a.zig",
            \\const b = @import("b.zig");
            \\pub fn f() void { b.f(); }
            \\test "a" { b.f(); }
            \\
        },
        .{ "src/b.zig", "pub const a = @import(\"a.zig\");\npub fn f() void {}\n" },
        hidden,
    },
        \\src/storage.zig:2:1 1 | add `test { _ = storage; }` to src/root.zig
        \\src/s3.zig:1:1 1 | add `_ = s3;` to a test block in src/storage.zig, and reach that file from a test too
        \\src/a.zig:3:1 1 | add `test { _ = a; }` to src/root.zig
        \\
    );
    // What the hidden root itself forgot, a cycle whose tests gather too:
    // it is imported by a root whose tests do.
    try expectUnrun(&.{
        .{
            "src/app.zig",
            \\pub const routes = @import("routes.zig");
            \\pub const net = @import("net.zig");
            \\pub const name = "app";
            \\test { _ = routes; }
            \\
        },
        app_with_part[1],
        app_with_part[2],
        net[0],
        net[1],
        hidden,
    }, std.fmt.comptimePrint(net_unrun, .{"src/app.zig"}));
}

test "the standard library's own @import(\"std\") is its std.zig" {
    // std/debug/Info.zig names MachOFile as `std.debug.MachOFile`.
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void { _ = b.path("std/std.zig"); }
            \\
        },
        .{
            "std/std.zig",
            \\pub const debug = @import("debug.zig");
            \\test { _ = debug; }
            \\
        },
        .{
            "std/debug.zig",
            \\pub const MachOFile = @import("debug/MachOFile.zig");
            \\pub const Info = @import("debug/Info.zig");
            \\test { _ = Info; }
            \\
        },
        .{
            "std/debug/Info.zig",
            \\const std = @import("std");
            \\const MachOFile = std.debug.MachOFile;
            \\macho: MachOFile,
            \\test "info" {}
            \\
        },
        .{ "std/debug/MachOFile.zig", "test \"macho\" {}\n" },
    }, "");
}

test "@This() in a type the file declares is the type, not the file" {
    // `g(Self)` would reach every declaration of a.zig, s3 with them, if
    // Self were the file.
    try expectUnrun(&.{
        .{
            "root.zig",
            \\const a = @import("a.zig");
            \\test { _ = a.Inner; }
            \\
        },
        .{
            "a.zig",
            \\pub const s3 = @import("s3.zig");
            \\pub const Inner = struct {
            \\    const Self = @This();
            \\    fn f() void { g(Self); }
            \\};
            \\fn g(comptime T: type) void { _ = T; }
            \\test "a" {}
            \\
        },
        .{ "s3.zig", s3_source },
    },
        \\s3.zig:4:1 1 | add `_ = s3;` to a test block in a.zig
        \\
    );
}

test "an enum's field, or a union's with no type, named like an import names nothing (#401)" {
    // The AST holds such a field's name as its type, as it does a tuple's
    // type. zig test (0.17.1) runs the tests of tuple.zig and valued.zig
    // only.
    const file = "pub const f = 1;\npub const code = 1;\ntest \"t\" {}\n";
    try expectUnrun(&.{
        .{
            "root.zig",
            \\const plain = @import("plain.zig");
            \\const sized = @import("sized.zig");
            \\const tagged = @import("tagged.zig");
            \\const tuple = @import("tuple.zig");
            \\const valued = @import("valued.zig");
            \\pub const Plain = enum { plain, other };
            \\pub const Sized = enum(u8) { sized = 1, other = 2 };
            \\pub const Tagged = union(enum) { tagged, other: u8 };
            \\pub const Tuple = struct { tuple };
            \\pub const Valued = enum(u8) { a = valued.code };
            \\pub fn use() void { _ = plain.f; _ = sized.f; _ = tagged.f; }
            \\test { _ = Plain.other; _ = Sized.other; _ = Tagged.other; _ = Tuple; _ = Valued.a; }
            \\
        },
        .{ "plain.zig", file },
        .{ "sized.zig", file },
        .{ "tagged.zig", file },
        .{ "tuple.zig", file },
        .{ "valued.zig", file },
    },
        \\plain.zig:3:1 1 | add `_ = plain;` to a test block in root.zig
        \\sized.zig:3:1 1 | add `_ = sized;` to a test block in root.zig
        \\tagged.zig:3:1 1 | add `_ = tagged;` to a test block in root.zig
        \\
    );
}

test "the hint: an importer with no tests, an import with no constant, an importer no test reaches" {
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void { _ = b.path("root.zig"); }
            \\
        },
        .{
            "root.zig",
            \\const quiet = @import("quiet.zig");
            \\const inline_import = @import("inline_import.zig");
            \\const far = @import("far.zig");
            \\test { _ = quiet; _ = inline_import; _ = far; }
            \\
        },
        .{ "quiet.zig", "pub const s3 = @import(\"s3/quiet.zig\");\n" },
        .{ "s3/quiet.zig", s3_source },
        .{
            "inline_import.zig",
            \\pub fn f() u32 { return @import("s3/inline.zig").g(); }
            \\test "names nothing" {}
            \\
        },
        .{ "s3/inline.zig", s3_source },
        .{
            "far.zig",
            \\pub const near = @import("near.zig");
            \\test "names nothing" {}
            \\
        },
        .{
            "near.zig",
            \\pub const s3 = @import("s3/far.zig");
            \\test "near" { _ = s3; }
            \\
        },
        .{ "s3/far.zig", s3_source },
    },
        \\s3/quiet.zig:4:1 1 | add `test { _ = s3; }` to quiet.zig
        \\s3/inline.zig:4:1 1 | add `_ = @import("s3/inline.zig");` to a test block in inline_import.zig
        \\near.zig:2:1 1 | add `_ = near;` to a test block in far.zig
        \\s3/far.zig:4:1 1 | add `_ = s3;` to a test block in near.zig, and reach that file from a test too
        \\
    );
}

test "a file that does not parse may import every file its text names (#467)" {
    const other = .{ "src/other.zig", "const alone = @import(\"alone.zig\");\ntest \"other\" {}\n" };
    const files = [_][2][:0]const u8{ .{ "src/storage.zig", "const s3 = @import(\"s3.zig\");\npub fn a() u32 { return s3.g(); }\ntest \"a\" {}\n" }, .{ "src/s3.zig", s3_source }, other, .{ "src/alone.zig", s3_source } };
    // As it is, the root's tests name both.
    try expectUnrun(&([_][2][:0]const u8{.{ "src/root.zig", "const storage = @import(\"storage.zig\");\nconst s3 = @import(\"s3.zig\");\ntest { _ = storage; _ = s3; }\n" }} ++ files),
        \\src/alone.zig:4:1 1 | add `_ = alone;` to a test block in src/other.zig
        \\
    );
    // Broken, it still names them; what it does not name is reported.
    for ([_][:0]const u8{
        "const storage = @import(\"storage.zig\");\nconst s3 = @import(\"s3.zig\");\ntest { _ = storage; _ = s3; }\nconst x = ;\n",
        // A string that never ends is no token the parser can read.
        "const s3 = @import(\"s3.zig);\nconst storage = @import(\"storage.zig\");\n",
        "const x = @import(\"s3.zig\"\n",
    }) |root| {
        try expectUnrunOf(&([_][2][:0]const u8{.{ "src/root.zig", root }} ++ files), .{ .broken = "src/root.zig" },
            \\src/alone.zig:4:1 1 | add `_ = alone;` to a test block in src/other.zig
            \\
        );
    }
    // What the files it names let it name, `storage.s3`, which their own
    // tests do not.
    try expectUnrunOf(&.{
        .{ "src/root.zig", "const storage = @import(\"storage.zig\");\ntest { _ = storage.s3 }\n" },
        .{ "src/storage.zig", "pub const s3 = @import(\"s3.zig\");\ntest \"a\" {}\n" },
        .{ "src/s3.zig", s3_source },
    }, .{ .broken = "src/root.zig" }, "");
}

test "a build script that does not parse, or a file that cannot be read, may name any file (#467)" {
    const lib = .{ "lib/lib.zig", "const s3 = @import(\"s3.zig\");\ntest \"lib\" {}\n" };
    const files = [_][2][:0]const u8{ lib, .{ "lib/s3.zig", s3_source } };
    const found = "lib/s3.zig:4:1 1 | add `_ = s3;` to a test block in lib/lib.zig\n";
    const script = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n";
    try expectUnrun(&([_][2][:0]const u8{.{ "build.zig", script ++ "    _ = b;\n}\n" }} ++ files), found);
    try expectUnrunOf(&([_][2][:0]const u8{.{ "build.zig", script }} ++ files), .{ .broken = "build.zig" }, "");
    // A script beside the files, and one above them that is no script.
    try expectUnrunOf(&([_][2][:0]const u8{.{ "example/build.zig", script }} ++ files), .{ .broken = "example/build.zig" }, found);
    try expectUnrunOf(&([_][2][:0]const u8{.{ "tool.zig", script }} ++ files), .{ .broken = "tool.zig" }, found);
    try expectUnrunOf(&([_][2][:0]const u8{.{ "tool.zig", "" }} ++ files), .{ .unread = "tool.zig" }, "");
}

test "an alias is worked out once, however many name it, and one set to itself stands for nothing (#463)" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each level names the one below eight times: 8^40 steps, one by one.
    var source: std.Io.Writer.Allocating = .init(arena);
    try source.writer.writeAll("const last = @import(\"s3.zig\");\npub const a0 = @This();\n");
    for (1..41) |i| {
        try source.writer.print("pub const a{d} = a{d}", .{ i, i - 1 });
        for (0..7) |_| try source.writer.print(".a{d}", .{i - 1});
        try source.writer.writeAll(";\n");
    }
    const levels = try std.mem.concatWithSentinel(arena, u8, &.{ source.written(), "test { _ = a40.last; }\n" }, 0);
    try expectUnrun(&.{ .{ "root.zig", levels }, .{ "s3.zig", s3_source } }, "");
    // Aliases one after another, more than are ever written.
    source.clearRetainingCapacity();
    try source.writer.writeAll("const b0 = @import(\"s3.zig\");\n");
    for (1..5000) |i| try source.writer.print("const b{d} = b{d};\n", .{ i, i - 1 });
    const chain = try std.mem.concatWithSentinel(arena, u8, &.{ source.written(), "test { _ = b4999; }\n" }, 0);
    try expectUnrun(&.{ .{ "root.zig", chain }, .{ "s3.zig", s3_source } }, "");
    try expectUnrun(&.{
        .{ "root.zig", "const a = b;\nconst b = c.d;\nconst c = a;\nconst e = e;\nconst f = e.s3;\nconst s3 = @import(\"s3.zig\");\ntest { _ = a; _ = b; _ = c.x; _ = e; _ = f; }\n" },
        .{ "s3.zig", s3_source },
    },
        \\s3.zig:4:1 1 | add `_ = s3;` to a test block in root.zig
        \\
    );
}

test "the hint names a quoted name as Zig reads it (#495)" {
    try expectUnrun(&.{
        .{ "root.zig", "const @\"error\" = @import(\"sub.zig\");\nconst @\"two words\" = @import(\"two.zig\");\ntest \"root\" {}\n" },
        .{ "sub.zig", s3_source },
        .{ "two.zig", s3_source },
    },
        \\sub.zig:4:1 1 | add `_ = @"error";` to a test block in root.zig
        \\two.zig:4:1 1 | add `_ = @"two words";` to a test block in root.zig
        \\
    );
}

test "files named by themselves, their test root not among them, are taken as reached (#215)" {
    // root.zig, whose `refAllDecls(@This())` runs the test of units.zig,
    // is not given: `zigvet server.zig units.zig`.
    const server =
        \\const units = @import("units.zig");
        \\pub fn limit() u64 { return units.default_limit; }
        \\
    ;
    const units =
        \\pub const default_limit: u64 = 512;
        \\test "the default limit" { try @import("std").testing.expectEqual(512, default_limit); }
        \\
    ;
    try expectUnrunNamed(&.{ .{ "server.zig", server }, .{ "units.zig", units } }, &.{ "server.zig", "units.zig" }, "");
    // The importer named, and what it imports found under a directory:
    // the directory is not all there is, as the named file shows.
    try expectUnrunNamed(&.{
        .{
            "server.zig",
            \\const units = @import("lib/units.zig");
            \\pub fn limit() u64 { return units.default_limit; }
            \\
        },
        .{ "lib/units.zig", units },
    }, &.{"server.zig"}, "");
    // So too when nothing in the named file uses the import: a file not
    // given may import it as the named one does.
    try expectUnrunNamed(&.{
        .{
            "server.zig",
            \\const units = @import("lib/units.zig");
            \\pub fn limit() u64 { return 512; }
            \\
        },
        .{ "lib/units.zig", units },
    }, &.{"server.zig"}, "");
    // Both found under a directory given, they are all there is to read:
    // server.zig, which nothing imports, is the root, and no test of it
    // reaches units.zig.
    try expectUnrun(&.{ .{ "server.zig", server }, .{ "units.zig", units } },
        \\units.zig:2:1 1 | add `test { _ = units; }` to server.zig
        \\
    );
}

test "a build script named by itself is still read as one, which nothing imports (#215)" {
    // `zigvet build.zig src tools`: the tests of a file build.zig imports
    // run only if a test root reaches it.
    try expectUnrunNamed(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\const names = @import("tools/names.zig");
            \\pub fn build(b: *std.Build) void { _ = b.path("src/root.zig"); _ = names.exe; }
            \\
        },
        .{
            "tools/names.zig",
            \\pub const exe = "app";
            \\test "names" {}
            \\
        },
        .{ "src/root.zig", "test \"root\" {}\n" },
    }, &.{"build.zig"},
        \\tools/names.zig:2:1 1 | add `test { _ = names; }` to build.zig
        \\
    );
}

/// A tool with a `main` and no test: a test binary of it analyses nothing.
const tool_source =
    \\const std = @import("std");
    \\pub fn main() void { std.debug.print("tool\n", .{}); }
    \\
;

test "a test step whose root file holds no test (#432)" {
    // `zig build test` passes with a type error in tool.zig's `main`,
    // Zig 0.17.1: each of these says "All 0 tests passed".
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    const tool = b.addExecutable(.{
            \\        .name = "tool",
            \\        .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig"), .target = b.graph.host }),
            \\    });
            \\    const test_step = b.step("test", "Run the tests");
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tool.root_module })).step);
            \\    const mod = b.createModule(.{ .root_source_file = b.path("src/cli.zig"), .target = b.graph.host });
            \\    const cli = b.addExecutable(.{ .name = "cli", .root_module = mod });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli.root_module })).step);
            \\    const lib = b.addModule("lib", .{ .root_source_file = b.path("src/lib.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "lib", .root_module = lib })).step);
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            \\        .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }),
            \\    })).step);
            \\}
            \\
        },
        .{ "tool.zig", tool_source },
        .{ "src/cli.zig", tool_source },
        .{ "src/lib.zig", "pub const c = @import(\"c.zig\");\n" },
        .{ "src/c.zig", "pub const n = 1;\n" },
    },
        \\build.zig:8:42 tests tool.zig, which has none
        \\build.zig:11:42 tests src/cli.zig, which has none
        \\build.zig:12:42 tests src/cli.zig, which has none
        \\build.zig:14:42 tests src/lib.zig, which has none
        \\build.zig:15:42 tests tool.zig, which has none
        \\
    );
    // A build helper's `b.path` is relative to the build root above it.
    try expectUnrun(&.{
        .{ "build.zig", "const std = @import(\"std\");\npub fn build(b: *std.Build) void { _ = b; }\n" },
        .{
            "build/tests.zig",
            \\const std = @import("std");
            \\pub fn add(b: *std.Build) *std.Build.Step.Compile {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("tools/dev.zig") });
            \\    return b.addTest(.{ .root_module = mod });
            \\}
            \\
        },
        .{ "tools/dev.zig", tool_source },
    },
        \\build/tests.zig:4:12 tests tools/dev.zig, which has none
        \\
    );
}

test "not reported: a test step whose root has a test, is analysed anyway, or is not written out" {
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    const test_step = b.step("test", "Run the tests");
            \\    // Each root has a test, or something else analysed with it.
            \\    for ([_][]const u8{ "a", "b" }) |name| _ = name;
            \\    const tested = b.createModule(.{ .root_source_file = b.path("src/tested.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tested })).step);
            \\    const block = b.createModule(.{ .root_source_file = b.path("src/block.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = block })).step);
            \\    const exported = b.createModule(.{ .root_source_file = b.path("src/exported.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exported })).step);
            \\    // A file that is not among those checked.
            \\    const away = b.createModule(.{ .root_source_file = b.path("vendor/away.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = away })).step);
            \\    // A path the script works out, a module of a dependency, a
            \\    // path in one, and a module some other call makes.
            \\    const worked = b.createModule(.{ .root_source_file = b.path(b.fmt("{s}.zig", .{"tool"})) });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = worked })).step);
            \\    const dep = b.dependency("theirs", .{});
            \\    const theirs = dep.module("tool");
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = theirs })).step);
            \\    const inside = b.createModule(.{ .root_source_file = dep.path("tool.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = inside })).step);
            \\    const wrapped = wrap(b, .{ .root_source_file = b.path("tool.zig") });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = wrapped })).step);
            \\    // More names away than are followed, and a name that is itself.
            \\    const one = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\    const two = one;
            \\    const three = two;
            \\    const four = three;
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = four })).step);
            \\    const loop = loop;
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = loop })).step);
            \\    // Not `root_module`, and not `addTest`.
            \\    const exe = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }) });
            \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.other_module })).step);
            \\    test_step.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = "t", .root_module = exe.root_module })).step);
            \\    test_step.dependOn(&exe.step);
            \\}
            \\fn made(b: *std.Build) *std.Build.Module {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\    return mod;
            \\}
            \\// `mod` is a parameter: the local above is another function's,
            \\// and so is the one below.
            \\fn add(b: *std.Build, mod: *std.Build.Module) *std.Build.Step.Compile {
            \\    return b.addTest(.{ .root_module = mod });
            \\}
            \\fn later(b: *std.Build) *std.Build.Module {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\    return mod;
            \\}
            \\// `mod` is a capture: the local above it is another block's (#495).
            \\fn each(b: *std.Build, lib: *std.Build.Module) void {
            \\    {
            \\        const mod = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\        b.installArtifact(b.addExecutable(.{ .name = "tool", .root_module = mod }));
            \\    }
            \\    for ([_]*std.Build.Module{lib}) |mod| _ = b.addTest(.{ .root_module = mod });
            \\}
            \\// `given` is not the local declared before it.
            \\fn beside(b: *std.Build, given: *std.Build.Module) *std.Build.Step.Compile {
            \\    const own = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\    _ = own;
            \\    return b.addTest(.{ .root_module = given });
            \\}
            \\
        },
        .{ "tool.zig", tool_source },
        .{ "src/tested.zig", "pub fn main() void {}\ntest \"tested\" {}\n" },
        .{ "src/block.zig", "pub fn main() void {}\ncomptime {\n    _ = &main;\n}\n" },
        .{ "src/exported.zig", "export fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n" },
    }, "");
    // An exported variable is analysed with its file, as a function is.
    try expectUnrun(&.{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    _ = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("abi.zig") }) });
            \\}
            \\
        },
        .{ "abi.zig", "export var version: u32 = 3;\n" },
    }, "");
    // A file that is no build script: `addTest` there is any function.
    try expectUnrun(&.{
        .{
            "src/suite.zig",
            \\pub fn run(b: anytype) void {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("tool.zig") });
            \\    _ = b.addTest(.{ .root_module = mod });
            \\}
            \\
        },
        .{ "src/tool.zig", tool_source },
        .{ "tool.zig", tool_source },
    }, "");
}

test "not reported: a test step whose root file does not parse" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_][2][:0]const u8{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    _ = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }) });
            \\}
            \\
        },
        // What it holds is not known: a test may be in it.
        .{ "tool.zig", "pub fn main() void {\n" },
    };
    var summaries: [sources.len]Summary = undefined;
    for (sources, &summaries) |file, *summary| {
        var tree = try Ast.parse(gpa, file[1], .{});
        defer tree.deinit(gpa);
        summary.* = try summarize(gpa, arena, file[0], &tree);
    }
    try std.testing.expect(summaries[1].unparsed);
    try std.testing.expectEqual(1, summaries[0].build.?.tests.len);
    for (try check(arena, &summaries)) |findings| try std.testing.expectEqual(0, findings.len);
}

test "a build script's test steps are read up to a number of them" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try source.writer.writeAll("const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n");
    try source.writer.writeAll("    const mod = b.createModule(.{ .root_source_file = b.path(\"tool.zig\") });\n");
    // The first has no root to read: it is counted all the same.
    try source.writer.writeAll("    _ = b.addTest(.{ .root_module = b.dependency(\"theirs\", .{}).module(\"tool\") });\n");
    for (0..test_roots + 8) |_| try source.writer.writeAll("    _ = b.addTest(.{ .root_module = mod });\n");
    try source.writer.writeAll("}\n");
    const text = try arena.dupeSentinel(u8, source.written(), 0);
    var tree = try Ast.parse(gpa, text, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    const summary = try summarize(gpa, arena, "build.zig", &tree);
    try std.testing.expectEqual(test_roots - 1, summary.build.?.tests.len);
    try std.testing.expectEqualStrings("tool.zig", summary.build.?.tests[0].path);
}

//! Rule seventeen, cached: a build script that lists a directory, asks
//! whether a path is there, runs a program, or reads the environment, to
//! decide what to build, and never tells Zig's configure cache.
//!
//!     var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true });
//!     defer dir.close(b.graph.io);
//!     var it = dir.iterate();
//!     while (try it.next(b.graph.io)) |entry| { ... } // one addTest per file
//!
//! Zig 0.17 caches the configure phase: when nothing it tracks has changed,
//! `zig build` reuses the last build graph without running `build()`. A
//! file added to `test/` changes nothing it tracks, so its test is never
//! built, and `zig build test` passes without running it until something
//! else invalidates the cache. `b.dependOnDirectoryContents(b.path("test"))`
//! makes the directory's entries something it tracks, and
//! `b.graph.poisonCache()` turns the cache off for the build. It compiles
//! clean in every build mode, and works on every run that configures anew.
//!
//! What lists a directory is a call to `openDir` with `.iterate = true` in
//! its options and `b.root` in it, `b` a `*std.Build` parameter of the
//! function: `b.root.openDir(...)`, `b.root.root_dir.handle.openDir(...)`,
//! or `cwd().openDir(io, try b.root.joinString(...), ...)`. It is reported
//! when the function calls none of `dependOnDirectoryContents`,
//! `dependOnDirectoryMetadata` and `poisonCache`; or, when it also calls a
//! `walk`, which goes into subdirectories, when no `dependOnDirectory...`
//! call of it is in a loop, as one for each directory the walk enters is:
//! neither is recursive.
//!
//! Not reported: `b.build_root`, the field of a Zig before 0.17, whose
//! configure phase always runs; a directory opened by another path
//! (`cwd().openDir(io, "test", ...)`, `openDirAbsolute`), which the syntax
//! cannot place in the build root or a Zig version; and a dependency the
//! caller declares, which only the caller shows.
//!
//! The same goes for a script that only asks whether a path is there
//! (#240):
//!
//!     if (b.root.access(b.graph.io, "locales", .{})) |_| { ... } // a step
//!
//! A `locales/` made after the first run changes nothing the cache tracks,
//! so its step is missing until build.zig's text changes. What asks is a
//! call to `access`, `statFile`, `openFile`, or `openDir` with no
//! `.iterate = true`, reached from the build's root: `b.root` in it, the
//! `owner.root` of a source path (`LazyPath.src_path`), or called on a
//! local declared from one. It is reported when its failure is taken as an
//! answer: it is the condition of an `if`, or under a `catch` whose handler
//! goes on (`catch null`, `catch return false`). Not when the handler, or
//! the `if`'s `else`, stops the configure (`catch @panic(...)`,
//! `catch |err| return err`, a call to `fatal`), or under `try`: a
//! configure that fails is not cached. Not when
//! the function calls `poisonCache`, or a `dependOn...` that names the
//! path or a directory above it: a dependency on a path that is not there
//! fails the configure (Zig 0.17.1), so what tells the cache is one on the
//! directory the path would be in. A path named by a `const` of the
//! function or of the file is read as the string it is made from, through
//! `++` as far as its parts are strings (#374): `"patches/" ++
//! zig_version_string` is in `patches`, which a dependency on `"patches"`
//! or `"."` tells of; `"patch" ++ v` could be anything in the root.
//!
//! That directory may have to be found first, so the dependency is often
//! made in a function of its own (#248):
//!
//!     dependOnPresence(b, b.path("db/seeds.zig")); // the nearest above that is there
//!     if (b.root.access(b.graph.io, "db/seeds.zig", .{})) |_| { ... }
//!
//! A call by name to a function of the file is taken as the calls that
//! function makes itself: a `dependOn...` there tells of what the call is
//! handed, and a `poisonCache` there turns the cache off for the caller.
//! It is not followed when two functions of the file have the name, or on
//! into what that function calls. A probed path held in a local is told of,
//! too, by a call that names what the local is declared from (not `b`):
//! `dependOnPresence(b, dir)` for `sub` of `const root, const sub = switch
//! (dir) { ... }`.
//!
//! And a script that runs a program while it configures (#344):
//!
//!     const commit = b.run(&.{ "git", "rev-parse", "--short", "HEAD" });
//!     options.addOption([]const u8, "commit", commit);
//!
//! `run`, `runFallible` and `runAllowFail` neither poison the cache nor
//! tell it what the program read (`findProgram` poisons it), so after the
//! next commit the build still says the old one, and a program run for
//! what it does is not run at all. What runs is a call to one of the three
//! on `b`. It is reported when the function makes no `dependOn...` call,
//! which is how a script says what the program reads (`.git/logs/HEAD`
//! for a commit), and does not turn the cache off: `poisonCache`, or
//! `findProgram`, which calls it. Not in a file that reads a `build_root`
//! field: Zig 0.16 has `run` and `runAllowFail` too, and no configure
//! cache, and `b.build_root` is its field, gone from 0.17's `std.Build`.
//!
//! And a script that reads the environment while it configures (#433):
//!
//!     run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium");
//!
//! The configure cache does not go by the environment, and nothing a
//! script can depend on tells it of a variable, so a build after
//! `CHROMIUM` changes goes on with the first value. What reads is a call
//! to `get`, `getPtr` or `contains` with one argument on
//! `b.graph.environ_map`, or on a local declared from it. It is reported
//! unless the function turns the cache off, in a file for a Zig with one.
//!
//! For this alone, a function with no `*std.Build` parameter is read as
//! well where a statement of its own names the build it was handed inside
//! something else, `const b = app.b;` (`buildLocal`), but one that takes
//! a step's `MakeOptions`, which runs when the step is made.
//!
//! And another cache, the one a run step has of its own (#434):
//!
//!     const broken = b.addRunArtifact(tool);
//!     broken.addArg("fixtures/broken");
//!     broken.expectExitCode(1);
//!
//! A run that is checked, or whose output is kept, has no side effects
//! as Zig sees it, and is cached by the inputs it was told of. A path
//! given as a plain string is none: a change to the fixture does not run
//! the step again, and the check passes on what the last run saw. What
//! is read is a local declared from `addRunArtifact`, `addSystemCommand`
//! or `Run.create`, in a function with a `*std.Build` parameter, and the
//! calls on it to the end of its block (`Fed`). It is cached when one of
//! them is `expectExitCode`, `expectStd...` or `addCheck`, or keeps what
//! it writes (`captureStdOut`, `captureStdErr`, `addOutput...`). What is
//! reported is each string argument of `addArg`, `addArgs` or
//! `addSystemCommand` itself that reads as a path under the build root
//! (`relative`), and a directory of the build root given as an argument
//! of its own, `addDirectoryArg(b.path("..."))`, which Zig caches by its
//! path and not by what is in it.
//!
//! Not when the run is set to run every time (`has_side_effects`,
//! `stdio`), has an input named (`addFileInput`) or names them itself in
//! a dep file, or is used on its own, handed to a call or returned,
//! where more may be said of it; nor a string when the run's working
//! directory is one the build makes, which the path is then in. A
//! directory given behind a prefix (`-C`, `--include-path=`) is as often
//! a place to start from as what is read, and is left alone.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const kept = @import("kept.zig");
const report = @import("report.zig");
const syntax = @import("syntax.zig");
const Types = @import("types.zig").Types;
const Finding = report.Finding;

/// Appends a finding for every directory a build function lists, every
/// path it asks after, and every program it runs, without telling the
/// configure cache. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var helpers: Helpers = .{};
    // Whether the file is for a Zig before 0.17, looked for at the first
    // program run, which that Zig has too.
    var before_cache: ?bool = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const proto_node, const body = tree.nodeData(node).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        const param = buildParam(tree, proto);
        if (param) |own| try fed(arena, tree, findings, body, own);
        const b = param orelse buildLocal(tree, proto, body) orelse continue;
        var seen: Seen = .{ .body = body, .handed = param == null };
        try scan(arena, tree, body, b, false, &seen, &helpers);
        if (seen.poisoned) continue;
        try addReads(arena, tree, findings, &seen, b, &before_cache);
        if (seen.handed) continue;
        for (seen.probes.items) |call| {
            if (!try toldOf(arena, tree, &seen, b, probedPath(tree, call))) try addProbe(arena, tree, findings, call, b);
        }
        try addRuns(arena, tree, findings, &seen, b, &before_cache);
        // Told of the directory, when a walk goes on into those under it.
        if (seen.depends and (!seen.walks or seen.depends_in_loop)) continue;
        for (seen.lists.items) |call| try add(arena, tree, findings, call, b, seen);
    }
}

/// A run step a build function makes, as `fed` reads it (#434): a local
/// declared from `addRunArtifact`, `addSystemCommand` or `Run.create`.
const RunStep = struct {
    name: []const u8,
    /// Where the local is declared.
    token: Ast.TokenIndex,
    /// The last token of the block it is declared in, once that is read.
    last: Ast.TokenIndex,
    /// How many `{` were open where it is declared.
    depth: usize,
    /// Zig caches it by the inputs it was told of: it is checked
    /// (`expectExitCode`), or what it writes is kept (`captureStdOut`).
    checked: bool = false,
    kept: bool = false,
    /// It runs every time after all, its inputs are named some other
    /// way, or it leaves the function, where more may be said of it.
    settled: bool = false,
    /// Its working directory is one the build makes, which a relative
    /// path is then in.
    moved: bool = false,

    /// By name, then by where it is declared: two blocks of a function
    /// may each give a run the same name.
    fn before(list: []const RunStep, a: u32, b: u32) bool {
        return switch (std.mem.order(u8, list[a].name, list[b].name)) {
            .lt => true,
            .gt => false,
            .eq => list[a].token < list[b].token,
        };
    }

    /// The run `name` names at `at`: the last of that name declared
    /// before it, if `at` is in its block. `order` is `list` sorted by
    /// `before`, and searched by halves: the names are text from outside,
    /// so nothing is hashed.
    fn find(list: []const RunStep, order: []const u32, name: []const u8, at: Ast.TokenIndex) ?u32 {
        var low: usize = 0;
        var high = order.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const sooner = switch (std.mem.order(u8, list[order[mid]].name, name)) {
                .lt => true,
                .gt => false,
                .eq => list[order[mid]].token < at,
            };
            if (sooner) low = mid + 1 else high = mid;
        }
        if (low == 0) return null;
        const run = list[order[low - 1]];
        if (!std.mem.eql(u8, run.name, name) or at > run.last) return null;
        return order[low - 1];
    }
};

/// How many tokens of one call's arguments are read for strings: a call
/// inside a call is read once for each, and no `addArgs` anybody wrote
/// has more.
const fed_tokens = 256;

/// What a run is given that the build is not told of: the string, the
/// run, and whether it is a directory handed over as one.
const Given = struct {
    run: u32,
    token: Ast.TokenIndex,
    directory: bool,
};

/// The runs a build function makes, and what they are given, read in two
/// passes over the function's tokens whatever their number.
const Fed = struct {
    arena: Allocator,
    tree: *const Ast,
    b: []const u8,
    runs: std.ArrayList(RunStep) = .empty,
    given: std.ArrayList(Given) = .empty,

    /// The runs the tokens `first` to `last` declare, each with the end
    /// of its block, and the strings each is made with.
    fn declared(f: *Fed, first: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!void {
        const tree = f.tree;
        // The runs whose block is still open, innermost last.
        var open: std.ArrayList(u32) = .empty;
        var depth: usize = 0;
        var token = first;
        while (token <= last) : (token += 1) switch (tree.tokenTag(token)) {
            .l_brace => depth += 1,
            .r_brace => {
                depth -|= 1;
                while (open.items.len > 0 and f.runs.items[open.items[open.items.len - 1]].depth > depth) f.runs.items[open.pop().?].last = token;
            },
            .keyword_const, .keyword_var => {
                const call = f.made(token, last) orelse continue;
                try open.append(f.arena, @intCast(f.runs.items.len));
                try f.runs.append(f.arena, .{ .name = tree.tokenSlice(token + 1), .token = token + 1, .last = last, .depth = depth });
                // What `addSystemCommand` is given: the program too, when
                // it is a file of the build root (`scripts/check.sh`).
                try f.strings(call, last);
            },
            else => {},
        };
    }

    /// The `(` of the call that makes a run, in the declaration at
    /// `token`: `const run = b.addRunArtifact(` or `b.addSystemCommand(`,
    /// whatever they are called on, or `Run.create(`.
    fn made(f: *const Fed, token: Ast.TokenIndex, last: Ast.TokenIndex) ?Ast.TokenIndex {
        const tree = f.tree;
        if (token + 4 > last or tree.tokenTag(token + 1) != .identifier or tree.tokenTag(token + 2) != .equal) return null;
        var at = token + 3;
        while (at + 1 < last and tree.tokenTag(at) == .identifier and tree.tokenTag(at + 1) == .period) at += 2;
        if (at >= last or tree.tokenTag(at) != .identifier or tree.tokenTag(at + 1) != .l_paren) return null;
        const name = tree.tokenSlice(at);
        if (std.mem.eql(u8, name, "addRunArtifact") or std.mem.eql(u8, name, "addSystemCommand")) return at + 1;
        if (!std.mem.eql(u8, name, "create") or at < token + 5) return null;
        const of = tree.tokenSlice(at - 2);
        return if (std.mem.eql(u8, of, "Run") or std.mem.eql(u8, of, "RunStep")) at + 1 else null;
    }

    /// Notes each string that is an argument of the call whose `(` is at
    /// `open` and reads as a path under the build root, for the run
    /// declared last. Not one inside a call there: `b.fmt("{s}/x", ...)`.
    fn strings(f: *Fed, open: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!void {
        const tree = f.tree;
        var depth: usize = 0;
        var token = open;
        while (token <= @min(last, open + fed_tokens)) : (token += 1) switch (tree.tokenTag(token)) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return;
            },
            .string_literal => if (depth == 1 and relative(tree.tokenSlice(token))) {
                try f.given.append(f.arena, .{ .run = @intCast(f.runs.items.len - 1), .token = token, .directory = false });
            },
            else => {},
        };
    }

    /// Reads what the tokens `first` to `last` do with each run: a call
    /// on it, a field of it set, or the run handed on. `order` is the
    /// runs sorted for `RunStep.find`.
    fn used(f: *Fed, order: []const u32, first: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!void {
        const tree = f.tree;
        var token = first;
        while (token <= last) : (token += 1) {
            if (tree.tokenTag(token) != .identifier or (token > 0 and tree.tokenTag(token - 1) == .period)) continue;
            const index = RunStep.find(f.runs.items, order, tree.tokenSlice(token), token) orelse continue;
            const run = &f.runs.items[index];
            // On its own, it is handed to something: a call, a `return`.
            if (token + 3 > last or tree.tokenTag(token + 1) != .period or tree.tokenTag(token + 2) != .identifier) {
                run.settled = true;
                continue;
            }
            const name = tree.tokenSlice(token + 2);
            switch (tree.tokenTag(token + 3)) {
                .l_paren => try f.called(index, name, token + 3, last),
                .equal => if (std.mem.eql(u8, name, "has_side_effects") or std.mem.eql(u8, name, "stdio")) {
                    run.settled = true;
                },
                else => {},
            }
        }
    }

    /// Notes the call of `name` on run `index`, whose `(` is at `open`.
    fn called(f: *Fed, index: u32, name: []const u8, open: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!void {
        const run = &f.runs.items[index];
        switch (methodOf(name)) {
            .checks => run.checked = true,
            .keeps => run.kept = true,
            .tells => run.settled = true,
            .moves => if (!f.sourcePath(open + 1, last)) {
                run.moved = true;
            },
            .args => {
                const before = f.given.items.len;
                try f.strings(open, last);
                for (f.given.items[before..]) |*given| given.run = index;
            },
            .directory => if (f.sourcePath(open + 1, last)) {
                try f.given.append(f.arena, .{ .run = index, .token = open + 5, .directory = true });
            },
            .other => {},
        }
    }

    /// Whether the tokens at `token` are `b.path("...")`: a path of the
    /// build root, written out.
    fn sourcePath(f: *const Fed, token: Ast.TokenIndex, last: Ast.TokenIndex) bool {
        const tree = f.tree;
        if (token + 5 > last) return false;
        const tags = [_]std.zig.Token.Tag{ .identifier, .period, .identifier, .l_paren, .string_literal, .r_paren };
        for (tags, 0..) |tag, i| {
            if (tree.tokenTag(token + @as(Ast.TokenIndex, @intCast(i))) != tag) return false;
        }
        return std.mem.eql(u8, tree.tokenSlice(token), f.b) and std.mem.eql(u8, tree.tokenSlice(token + 2), "path");
    }
};

/// What a method of a run step says of it, for `fed`.
const RunMethod = enum { checks, keeps, tells, moves, args, directory, other };

fn methodOf(name: []const u8) RunMethod {
    const starts = std.mem.startsWith;
    if (starts(u8, name, "expectStd") or std.mem.eql(u8, name, "expectExitCode") or std.mem.eql(u8, name, "addCheck")) return .checks;
    if (starts(u8, name, "capture") or starts(u8, name, "addOutput") or starts(u8, name, "addPrefixedOutput")) return .keeps;
    // A file it reads, or a file in which the program says what it read.
    if (std.mem.eql(u8, name, "addFileInput") or starts(u8, name, "addDepFile") or starts(u8, name, "addPrefixedDepFile")) return .tells;
    if (std.mem.eql(u8, name, "setCwd")) return .moves;
    if (std.mem.eql(u8, name, "addArg") or std.mem.eql(u8, name, "addArgs")) return .args;
    // The directory as an argument of its own, which a program is given
    // to read what is in it. One given behind a prefix is as often a
    // place to start from or to look in (`-C`, `--include-path=`), with
    // what is read named some other way.
    if (std.mem.eql(u8, name, "addDirectoryArg")) return .directory;
    return .other;
}

/// Whether the string literal `text` reads as a path under the build
/// root: relative, with a directory in it, and made of nothing but what
/// file names are made of. Not a flag, a URL, or text with a space.
fn relative(text: []const u8) bool {
    const path = text[1 .. text.len - 1];
    if (path.len < 3 or path[0] == '-' or path[0] == '/') return false;
    var slash = false;
    for (path) |c| switch (c) {
        '/' => slash = true,
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return slash;
}

/// Appends a finding for each path the function `body`, whose build is
/// `b`, gives as a plain string to a run step that Zig caches, and for
/// each directory of the build root it gives one (#434).
fn fed(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), body: Node.Index, b: []const u8) Allocator.Error!void {
    const first = tree.firstToken(body);
    const last = tree.lastToken(body);
    var f: Fed = .{ .arena = arena, .tree = tree, .b = b };
    try f.declared(first, last);
    if (f.runs.items.len == 0) return;
    const order = try arena.alloc(u32, f.runs.items.len);
    for (order, 0..) |*each, i| each.* = @intCast(i);
    std.mem.sort(u32, order, @as([]const RunStep, f.runs.items), RunStep.before);
    try f.used(order, first, last);
    for (f.given.items) |given| {
        const run = f.runs.items[given.run];
        if (run.settled or !(run.checked or run.kept)) continue;
        if (run.moved and !given.directory) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(given.token),
            .hint = if (given.directory)
                try arena.print("copy the directory into the build and give the run that, `{s}.addWriteFiles().addCopyDirectory({s}.path(...), ...)`, which is made again when a file in it changes; or name each file the program reads, `{s}.addFileInput({s}.path(...))`; or set `{s}.has_side_effects = true` to run it every time", .{ b, b, run.name, b, run.name })
            else
                try arena.print("name what the program reads as an input: `{s}.addFileArg({s}.path(...))` for a file it is given, `{s}.addFileInput({s}.path(...))` for each file it reads besides, and for a directory a copy of it in the build (`{s}.addWriteFiles().addCopyDirectory(...)`), since `addDirectoryArg` is cached by the path alone; or set `{s}.has_side_effects = true` to run it every time", .{ run.name, b, run.name, b, b, run.name }),
            .detail = .{ .cached = .{
                .path = tree.tokenSlice(given.token),
                .shape = if (given.directory) .fed_dir else .fed,
                .kept = !run.checked,
            } },
        });
    }
}

/// The name of `proto`'s `*std.Build` parameter: `b` of `b: *std.Build`.
pub fn buildParam(tree: *const Ast, proto: Ast.full.FnProto) ?[]const u8 {
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        const name = param.name_token orelse continue;
        const t = param.type_expr orelse continue;
        const text = tree.getNodeSource(t);
        if (std.mem.eql(u8, text, "*std.Build") or std.mem.eql(u8, text, "*Build")) return tree.tokenSlice(name);
    }
    return null;
}

/// The name a function with no `*std.Build` parameter gives the build it
/// is handed inside something else (#433): `b` of `const b = app.b;` or
/// `const b = dep.builder;`, a statement of its body. Not in a function
/// that takes a step's `MakeOptions`, which runs when the step is made,
/// not while the build configures. Only a read of the environment is
/// asked of such a function (`Seen.handed`): `b.graph.environ_map` says
/// what `b` is, where a field named `b` may be anything, and a `run` on
/// it some other type's.
fn buildLocal(tree: *const Ast, proto: Ast.full.FnProto, body: Node.Index) ?[]const u8 {
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        const t = param.type_expr orelse continue;
        if (std.mem.endsWith(u8, tree.getNodeSource(t), "MakeOptions")) return null;
    }
    var buffer: [2]Node.Index = undefined;
    for (tree.blockStatements(&buffer, body) orelse return null) |statement| {
        const decl = tree.fullVarDecl(statement) orelse continue;
        const init = decl.ast.init_node.unwrap() orelse continue;
        if (tree.nodeTag(init) != .field_access) continue;
        const field = tree.tokenSlice(tree.nodeData(init).node_and_token[1]);
        if (std.mem.eql(u8, field, "b") or std.mem.eql(u8, field, "builder")) return tree.tokenSlice(decl.ast.mut_token + 1);
    }
    return null;
}

/// What a function's body does that the rule asks about.
const Seen = struct {
    /// The function's body, where a local a call is made on is declared.
    body: Node.Index,
    /// Whether the build is named by a local (`buildLocal`), not a
    /// parameter: only its reads of the environment are noted.
    handed: bool = false,
    /// The `openDir` calls that list a directory of the build root.
    lists: std.ArrayList(Node.Index) = .empty,
    /// The calls that ask whether a path of the build root is there, their
    /// failure taken as an answer.
    probes: std.ArrayList(Node.Index) = .empty,
    /// The calls on `b` that run a program while configuring.
    runs: std.ArrayList(Node.Index) = .empty,
    /// The calls that read a variable of the environment (#433).
    reads: std.ArrayList(Node.Index) = .empty,
    /// The locals declared from the build's environment, `const env =
    /// &b.graph.environ_map;`, the first few: a read through one is a read
    /// of it.
    environs: [4][]const u8 = undefined,
    environs_len: u8 = 0,
    /// Every `dependOn...` call, for the paths each names.
    told: std.ArrayList(Node.Index) = .empty,
    /// A `dependOnDirectory...` call.
    depends: bool = false,
    /// A `dependOnDirectory...` call in a loop, as a walk makes one for
    /// each directory it enters.
    depends_in_loop: bool = false,
    poisoned: bool = false,
    walks: bool = false,
};

/// The functions of a file a build function calls by name, and what each
/// tells the configure cache by calls of its own (#248).
const Helpers = struct {
    /// Each function of the file by its name, null for a name two of them
    /// have: a call by it does not say which one it reaches. Made at the
    /// first call by name, so a file with none pays nothing.
    fns: ?std.StringHashMapUnmanaged(?Node.Index) = null,
    /// What each function called so far tells, by its name.
    tells: std.StringHashMapUnmanaged(Tells) = .empty,

    /// What a function tells the configure cache by calls of its own.
    const Tells = struct {
        /// A `dependOn...` call.
        told: bool,
        /// A `dependOnDirectory...` call, and one in a loop.
        depends: bool,
        depends_in_loop: bool,
        poisoned: bool,
    };

    /// What the function of the file named `name` tells by its own calls;
    /// null when no function, or more than one, has the name. What it
    /// calls in turn is not followed.
    fn of(helpers: *Helpers, arena: Allocator, tree: *const Ast, name: []const u8) Allocator.Error!?Tells {
        if (helpers.tells.get(name)) |tells| return tells;
        const fns = helpers.fns orelse fns: {
            var fns: std.StringHashMapUnmanaged(?Node.Index) = .empty;
            for (0..tree.nodes.len) |i| {
                const node: Node.Index = @fromBackingInt(@intCast(i));
                if (tree.nodeTag(node) != .fn_decl) continue;
                var buffer: [1]Node.Index = undefined;
                const name_token = tree.fullFnProto(&buffer, tree.nodeData(node).node_and_node[0]).?.name_token orelse continue;
                const entry = try fns.getOrPut(arena, tree.tokenSlice(name_token));
                entry.value_ptr.* = if (entry.found_existing) null else node;
            }
            helpers.fns = fns;
            break :fns fns;
        };
        const decl = (fns.get(name) orelse return null) orelse return null;
        const body = tree.nodeData(decl).node_and_node[1];
        var seen: Seen = .{ .body = body };
        try scan(arena, tree, body, "", false, &seen, null);
        const tells: Tells = .{
            .told = seen.told.items.len > 0,
            .depends = seen.depends,
            .depends_in_loop = seen.depends_in_loop,
            .poisoned = seen.poisoned,
        };
        try helpers.tells.put(arena, name, tells);
        return tells;
    }
};

/// Notes in `seen` what `node`, inside the function with the build
/// parameter `b`, does, and what is under it, but not in nested functions
/// and types. `in_loop` says whether a loop is around it. A call to one of
/// `helpers` is taken as the calls it makes; with none, calls by name are
/// not followed.
fn scan(arena: Allocator, tree: *const Ast, node: Node.Index, b: []const u8, in_loop: bool, seen: *Seen, helpers: ?*Helpers) Allocator.Error!void {
    if (children.isNested(tree.nodeTag(node))) return;
    try noteCall(arena, tree, node, b, in_loop, seen, helpers);
    try noteEnviron(arena, tree, node, b, seen);
    if (!seen.handed) if (answered(tree, node)) |asked| {
        if (probesRoot(tree, asked, b, seen.body)) try seen.probes.append(arena, asked);
    };
    const loop = in_loop or tree.fullWhile(node) != null or tree.fullFor(node) != null;
    var nodes: std.ArrayList(Node.Index) = .empty;
    try children.append(arena, tree, node, &nodes);
    for (nodes.items) |child| try scan(arena, tree, child, b, loop, seen, helpers);
}

/// Notes in `seen` what `node` does when it is a method call the rule asks
/// about: a listing, a walk, a program run, or something told to the
/// configure cache; or a call by name to one of `helpers`.
fn noteCall(arena: Allocator, tree: *const Ast, node: Node.Index, b: []const u8, in_loop: bool, seen: *Seen, helpers: ?*Helpers) Allocator.Error!void {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return;
    if (tree.nodeTag(call.ast.fn_expr) == .identifier) {
        if (helpers) |all| try noteHelper(arena, tree, node, call, in_loop, seen, all);
        return;
    }
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return;
    const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    const method = std.meta.stringToEnum(Method, tree.tokenSlice(method_token)) orelse return;
    switch (method) {
        .openDir => if (listsFromRoot(tree, node, call, b)) try seen.lists.append(arena, node),
        .dependOnDirectoryContents, .dependOnDirectoryMetadata => {
            try seen.told.append(arena, node);
            seen.depends = true;
            if (in_loop) seen.depends_in_loop = true;
        },
        .dependOnFileContents, .dependOnFileMetadata => try seen.told.append(arena, node),
        // findProgram poisons the cache itself, as it reads PATH.
        .poisonCache, .findProgram => seen.poisoned = true,
        .walk, .walkSelectively => seen.walks = true,
        .run, .runFallible, .runAllowFail => if (call.ast.params.len > 0 and syntax.isName(tree, receiver, b)) try seen.runs.append(arena, node),
    }
}

/// Notes in `seen` what `node` does with the build's environment (#433):
/// a read of one variable, `get`, `getPtr` or `contains` with its name,
/// called on `b.graph.environ_map` or on a local declared from it; or
/// the declaration of such a local, `const env = &b.graph.environ_map;`
/// or a copy of it.
fn noteEnviron(arena: Allocator, tree: *const Ast, node: Node.Index, b: []const u8, seen: *Seen) Allocator.Error!void {
    if (tree.fullVarDecl(node)) |decl| {
        const init = decl.ast.init_node.unwrap() orelse return;
        const map = if (tree.nodeTag(init) == .address_of) tree.nodeData(init).node else init;
        if (!isEnviron(tree, map, b) or seen.environs_len == seen.environs.len) return;
        seen.environs[seen.environs_len] = tree.tokenSlice(decl.ast.mut_token + 1);
        seen.environs_len += 1;
        return;
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return;
    if (call.ast.params.len != 1 or tree.nodeTag(call.ast.fn_expr) != .field_access) return;
    const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    const method = tree.tokenSlice(method_token);
    const reads = for ([_][]const u8{ "get", "getPtr", "contains" }) |name| {
        if (std.mem.eql(u8, method, name)) break true;
    } else false;
    if (reads and readsEnviron(tree, receiver, b, seen)) try seen.reads.append(arena, node);
}

/// Whether `receiver` is the build's environment: `b.graph.environ_map`,
/// or a local `seen` has declared from it.
fn readsEnviron(tree: *const Ast, receiver: Node.Index, b: []const u8, seen: *const Seen) bool {
    if (isEnviron(tree, receiver, b)) return true;
    for (seen.environs[0..seen.environs_len]) |name| {
        if (syntax.isName(tree, receiver, name)) return true;
    }
    return false;
}

/// Whether `node` is `b.graph.environ_map`, the environment `zig build`
/// was started in, as the build parameter `b` holds it.
fn isEnviron(tree: *const Ast, node: Node.Index, b: []const u8) bool {
    if (tree.nodeTag(node) != .field_access) return false;
    const graph, const map = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(map), "environ_map") or tree.nodeTag(graph) != .field_access) return false;
    const of, const field = tree.nodeData(graph).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(field), "graph") and syntax.isName(tree, of, b);
}

/// The methods `noteCall` notes a call to.
const Method = enum {
    openDir,
    dependOnDirectoryContents,
    dependOnDirectoryMetadata,
    dependOnFileContents,
    dependOnFileMetadata,
    poisonCache,
    findProgram,
    walk,
    walkSelectively,
    run,
    runFallible,
    runAllowFail,
};

/// Appends a finding for each program `seen` runs on `b`, when the
/// function tells the configure cache of nothing, in a file for a Zig with
/// one. Any dependency counts: a program says nothing of what it reads
/// (#344). `before_cache` holds whether the file is for an older Zig, once
/// looked for.
fn addRuns(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), seen: *const Seen, b: []const u8, before_cache: *?bool) Allocator.Error!void {
    if (seen.runs.items.len == 0 or seen.told.items.len > 0) return;
    if (beforeCache(tree, before_cache)) return;
    for (seen.runs.items) |call| try addRun(arena, tree, findings, call, b);
}

/// Appends a finding for each variable of the environment `seen` reads,
/// in a file for a Zig with a configure cache (#433). Nothing a script
/// can depend on tells the cache of the environment, so only turning it
/// off does, which `check` has asked of the function before this.
/// `before_cache` is as for `addRuns`.
fn addReads(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), seen: *const Seen, b: []const u8, before_cache: *?bool) Allocator.Error!void {
    if (seen.reads.items.len == 0 or beforeCache(tree, before_cache)) return;
    for (seen.reads.items) |call| {
        var buffer: [1]Node.Index = undefined;
        const variable = tree.fullCall(&buffer, call).?.ast.params[0];
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(call)),
            .hint = try arena.print("read it where it is used, not while configuring: a program a step runs has the environment of the build that runs it; or take it as an option, `{s}.option(...)`, which the configure cache does go by; or `{s}.graph.poisonCache()` beside it, which configures anew on every build", .{ b, b }),
            .detail = .{ .cached = .{
                .path = switch (tree.nodeTag(variable)) {
                    .string_literal, .identifier, .field_access => tree.getNodeSource(variable),
                    else => "...",
                },
                .shape = .read,
            } },
        });
    }
}

/// Whether the file is for a Zig before 0.17, which has no configure
/// cache (`readsBuildRoot`), looked for once and kept in `before_cache`.
fn beforeCache(tree: *const Ast, before_cache: *?bool) bool {
    const before = before_cache.* orelse readsBuildRoot(tree);
    before_cache.* = before;
    return before;
}

/// Whether the file reads a field named `build_root`: `b.build_root`, the
/// `std.Build` field of a Zig before 0.17, whose configure phase always
/// runs. Zig 0.17's `std.Build` has none.
fn readsBuildRoot(tree: *const Ast) bool {
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .field_access) continue;
        if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(node).node_and_token[1]), "build_root")) return true;
    }
    return false;
}

/// The program a run starts, as written: the first of its arguments when
/// they are written out (`"git"` of `&.{ "git", "describe" }`), else the
/// name they are held in, or `...`.
fn program(tree: *const Ast, node: Node.Index) []const u8 {
    var buffer: [1]Node.Index = undefined;
    const argv = tree.fullCall(&buffer, node).?.ast.params[0];
    const list = if (tree.nodeTag(argv) == .address_of) tree.nodeData(argv).node else argv;
    var elements: [2]Node.Index = undefined;
    const shown = if (tree.fullArrayInit(&elements, list)) |init|
        (if (init.ast.elements.len > 0) init.ast.elements[0] else argv)
    else
        argv;
    return switch (tree.nodeTag(shown)) {
        .string_literal, .identifier, .field_access => tree.getNodeSource(shown),
        else => "...",
    };
}

/// Notes in `seen` what `call`, by name, tells the configure cache when it
/// reaches a function of the file that tells it something by its own
/// calls, taken as them: a `dependOn...` there tells of what `call` is
/// handed, and a `poisonCache` there turns the cache off here.
fn noteHelper(arena: Allocator, tree: *const Ast, node: Node.Index, call: Ast.full.Call, in_loop: bool, seen: *Seen, helpers: *Helpers) Allocator.Error!void {
    const tells = try helpers.of(arena, tree, tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr))) orelse return;
    if (tells.told) try seen.told.append(arena, node);
    if (tells.depends) seen.depends = true;
    if (tells.depends and (in_loop or tells.depends_in_loop)) seen.depends_in_loop = true;
    if (tells.poisoned) seen.poisoned = true;
}

/// The call whose failure `node` takes as an answer: the condition of an
/// `if`, or what is under a `catch` whose handler goes on. Null for a
/// handler that stops the configure, which is then not cached.
fn answered(tree: *const Ast, node: Node.Index) ?Node.Index {
    const asked = if (tree.fullIf(node)) |full| asked: {
        const capture = if (full.error_token) |token| tree.tokenSlice(token) else null;
        if (full.ast.else_expr.unwrap()) |otherwise| if (stops(tree, otherwise, capture)) return null;
        break :asked full.ast.cond_expr;
    } else if (tree.nodeTag(node) == .@"catch") asked: {
        const lhs, const handler = tree.nodeData(node).node_and_node;
        const catch_token = tree.nodeMainToken(node);
        const capture = if (tree.tokenTag(catch_token + 1) == .pipe) tree.tokenSlice(catch_token + 2) else null;
        if (stops(tree, handler, capture)) return null;
        break :asked lhs;
    } else return null;
    const call = ints.unparen(tree, asked);
    var buffer: [1]Node.Index = undefined;
    return if (tree.fullCall(&buffer, call) != null) call else null;
}

/// Whether `node`, what runs when a call fails, ends the configure: a
/// panic, `unreachable`, a call to `fatal`, `exit` or `abort`, or a
/// `return` of an error, the one caught as `capture` or one written out.
/// A block does when its last statement does, and a `switch` or an `if`
/// when every branch does.
fn stops(tree: *const Ast, node: Node.Index, capture: ?[]const u8) bool {
    var buffer: [2]Node.Index = undefined;
    if (tree.blockStatements(&buffer, node)) |statements| {
        return statements.len > 0 and stops(tree, statements[statements.len - 1], capture);
    }
    if (tree.fullSwitch(node)) |full| {
        for (full.ast.cases) |case| {
            if (!stops(tree, tree.fullSwitchCase(case).?.ast.target_expr, capture)) return false;
        }
        return full.ast.cases.len > 0;
    }
    if (tree.fullIf(node)) |full| {
        const otherwise = full.ast.else_expr.unwrap() orelse return false;
        return stops(tree, full.ast.then_expr, capture) and stops(tree, otherwise, capture);
    }
    return switch (tree.nodeTag(node)) {
        .unreachable_literal => true,
        .grouped_expression => stops(tree, tree.nodeData(node).node_and_token[0], capture),
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@panic"),
        .@"return" => returnsError(tree, node, capture),
        else => callsOff(tree, node),
    };
}

/// Whether `node`, a `return`, returns an error: one written out, or the
/// one caught as `capture`.
fn returnsError(tree: *const Ast, node: Node.Index, capture: ?[]const u8) bool {
    const value = tree.nodeData(node).opt_node.unwrap() orelse return false;
    if (tree.nodeTag(value) == .error_value) return true;
    const caught = capture orelse return false;
    return tree.nodeTag(value) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), caught);
}

/// Whether `node` is a call that does not return, by its name: `panic`,
/// `fatal`, `exit` or `abort`, of any namespace.
fn callsOff(tree: *const Ast, node: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const callee = (tree.fullCall(&buffer, node) orelse return false).ast.fn_expr;
    const name = switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => return false,
    };
    for ([_][]const u8{ "panic", "fatal", "exit", "abort" }) |ends| {
        if (std.mem.eql(u8, name, ends)) return true;
    }
    return false;
}

/// Whether `node`, a call, asks after a path of the build root: `access`,
/// `statFile`, `openFile`, or `openDir` without `.iterate = true`, which is
/// a listing, with the root in it or called on a local of `body` declared
/// from it.
fn probesRoot(tree: *const Ast, node: Node.Index, b: []const u8, body: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node).?;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    const method = tree.tokenSlice(method_token);
    const asks = for ([_][]const u8{ "access", "statFile", "openFile", "openDir" }) |name| {
        if (std.mem.eql(u8, method, name)) break true;
    } else false;
    if (!asks or call.ast.params.len < 2) return false;
    if (hasField(tree, call.ast.params[call.ast.params.len - 1], "iterate", "true")) return false;
    if (namesRoot(tree, tree.firstToken(node), tree.lastToken(node), b)) return true;
    if (tree.nodeTag(receiver) != .identifier) return false;
    return declaredFromRoot(tree, body, tree.tokenSlice(tree.nodeMainToken(receiver)), b);
}

/// Whether the tokens from `first` to `last` reach a build's root: `b.root`
/// of the build parameter, or the `owner.root` of a source path.
fn namesRoot(tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, b: []const u8) bool {
    var token = first;
    while (token + 2 <= last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or tree.tokenTag(token + 1) != .period) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token + 2), "root")) continue;
        const reached = token > 0 and tree.tokenTag(token - 1) == .period;
        const name = tree.tokenSlice(token);
        if (if (reached) std.mem.eql(u8, name, "owner") else std.mem.eql(u8, name, b)) return true;
    }
    return false;
}

/// Whether the local `name` is declared in `body`, alone or as one of a
/// destructure's, from something that reaches a build's root.
fn declaredFromRoot(tree: *const Ast, body: Node.Index, name: []const u8, b: []const u8) bool {
    var declarations: Declarations = .{ .tree = tree, .body = body, .name = name };
    while (declarations.next()) |found| {
        if (namesRoot(tree, tree.firstToken(found.node), tree.lastToken(found.node), b)) return true;
    }
    return false;
}

/// The declarations in a function's `body` of the local `name`, alone or
/// as one of a destructure's.
const Declarations = struct {
    tree: *const Ast,
    body: Node.Index,
    name: []const u8,
    at: usize = 0,

    const Found = struct {
        /// The declaration, or the whole destructure.
        node: Node.Index,
        /// What the local is declared from: the value destructured.
        value: ?Node.Index,
    };

    fn next(it: *Declarations) ?Found {
        const tree = it.tree;
        const first = tree.firstToken(it.body);
        const last = tree.lastToken(it.body);
        while (it.at < tree.nodes.len) {
            const node: Node.Index = @fromBackingInt(@intCast(it.at));
            it.at += 1;
            const at = tree.firstToken(node);
            if (at < first or at > last) continue;
            if (tree.fullVarDecl(node)) |decl| {
                if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), it.name)) return .{ .node = node, .value = decl.ast.init_node.unwrap() };
            } else if (tree.nodeTag(node) == .assign_destructure) {
                const full = tree.assignDestructure(node);
                for (full.ast.variables) |variable| {
                    const decl = tree.fullVarDecl(variable) orelse continue;
                    if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), it.name)) return .{ .node = node, .value = full.ast.value_expr };
                }
            }
        }
        return null;
    }
};

/// The path a probe asks after, its second argument.
fn probedPath(tree: *const Ast, node: Node.Index) Node.Index {
    var buffer: [1]Node.Index = undefined;
    return tree.fullCall(&buffer, node).?.ast.params[1];
}

/// Whether one of `seen.told`, the function's `dependOn...` calls and its
/// calls to a function that makes one, names `path`: its tokens, or for a
/// path whose text the syntax shows a directory above it, `"db"` or `"."`
/// for `"db/seeds.zig"`; or, for a local, what it is declared from.
fn toldOf(arena: Allocator, tree: *const Ast, seen: *const Seen, b: []const u8, path: Node.Index) Allocator.Error!bool {
    const literal = tree.nodeTag(path) == .string_literal;
    const known = try knownPath(arena, tree, seen.body, path, 0);
    for (seen.told.items) |call| {
        const last = tree.lastToken(call);
        var token = tree.firstToken(call);
        while (token <= last) : (token += 1) {
            if (known) |k| if (namesAbove(tree, token, k)) return true;
            if (!literal and sameTokensAt(tree, token, last, path)) return true;
        }
    }
    return tree.nodeTag(path) == .identifier and toldOfSource(tree, seen, b, tree.getNodeSource(path));
}

/// What the syntax shows of a path's text: all of it, or its start.
const Known = struct {
    text: []const u8,
    /// All of the path, not only its start.
    whole: bool,
};

/// The text of `path` as far as the syntax shows it: a string's, or, for
/// a name, that of the `const` of the function's `body` or of the file it
/// is declared from; through `++`, the strings up to the first part that is
/// not one (`"patches/"` of `"patches/" ++ version`, #374). Null when it
/// does not start with a string.
fn knownPath(arena: Allocator, tree: *const Ast, body: Node.Index, path: Node.Index, depth: u8) Allocator.Error!?Known {
    if (depth > 8) return null;
    switch (tree.nodeTag(path)) {
        .grouped_expression => return knownPath(arena, tree, body, tree.nodeData(path).node_and_token[0], depth + 1),
        .string_literal => return .{ .text = std.mem.trim(u8, tree.tokenSlice(tree.nodeMainToken(path)), "\""), .whole = true },
        .array_cat => {
            const lhs, const rhs = tree.nodeData(path).node_and_node;
            const left = try knownPath(arena, tree, body, lhs, depth + 1) orelse return null;
            if (!left.whole) return left;
            const right = try knownPath(arena, tree, body, rhs, depth + 1) orelse return .{ .text = left.text, .whole = false };
            return .{ .text = try std.mem.concat(arena, u8, &.{ left.text, right.text }), .whole = right.whole };
        },
        .identifier => {
            const value = constValue(tree, body, tree.tokenSlice(tree.nodeMainToken(path))) orelse return null;
            return knownPath(arena, tree, body, value, depth + 1);
        },
        else => return null,
    }
}

/// The value of the `const` named `name`, declared in `body` or at the top
/// of the file. Not a `var`, which may be given another, nor one of a
/// destructure.
fn constValue(tree: *const Ast, body: Node.Index, name: []const u8) ?Node.Index {
    var locals: Declarations = .{ .tree = tree, .body = body, .name = name };
    while (locals.next()) |found| {
        const decl = tree.fullVarDecl(found.node) orelse return null;
        return if (tree.tokenTag(decl.ast.mut_token) == .keyword_const) decl.ast.init_node.unwrap() else null;
    }
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        if (tree.tokenTag(decl.ast.mut_token) != .keyword_const) return null;
        return decl.ast.init_node.unwrap();
    }
    return null;
}

/// Whether one of `seen.told` names a name of what the local `local` is
/// declared from, other than `b`: `dir` for `sub` of `const root, const
/// sub = switch (dir) { ... }` (#248).
fn toldOfSource(tree: *const Ast, seen: *const Seen, b: []const u8, local: []const u8) bool {
    var declarations: Declarations = .{ .tree = tree, .body = seen.body, .name = local };
    while (declarations.next()) |found| {
        const value = found.value orelse continue;
        const last = tree.lastToken(value);
        var token = tree.firstToken(value);
        while (token <= last) : (token += 1) {
            const name = nameAt(tree, token) orelse continue;
            if (std.mem.eql(u8, name, b)) continue;
            for (seen.told.items) |call| {
                if (holdsName(tree, call, name)) return true;
            }
        }
    }
    return false;
}

/// Whether the tokens of `node` hold the name `name`, and not as a field.
fn holdsName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    const last = tree.lastToken(node);
    var token = tree.firstToken(node);
    while (token <= last) : (token += 1) {
        if (std.mem.eql(u8, nameAt(tree, token) orelse continue, name)) return true;
    }
    return false;
}

/// The name at `token` when it is one, and not a field's after a `.`.
fn nameAt(tree: *const Ast, token: Ast.TokenIndex) ?[]const u8 {
    if (tree.tokenTag(token) != .identifier) return null;
    if (token > 0 and tree.tokenTag(token - 1) == .period) return null;
    return tree.tokenSlice(token);
}

/// Whether `token` is a string that names `path`, or a directory above it:
/// the same text, `"."`, or its start up to a `/`. Of a path whose start
/// alone is known, only the directories that start holds whole: `"patches"`
/// of `"patches/" ++ version`, not `"patch"` of `"patch" ++ version`.
fn namesAbove(tree: *const Ast, token: Ast.TokenIndex, path: Known) bool {
    if (tree.tokenTag(token) != .string_literal) return false;
    const named = std.mem.trimEnd(u8, std.mem.trim(u8, tree.tokenSlice(token), "\""), "/");
    if (named.len == 0 or std.mem.eql(u8, named, ".")) return true;
    const asked = if (path.whole) path.text else path.text[0 .. std.mem.findScalarLast(u8, path.text, '/') orelse return false];
    if (std.mem.eql(u8, named, asked)) return true;
    return std.mem.startsWith(u8, asked, named) and asked[named.len] == '/';
}

/// Whether the tokens at `token`, up to `last`, are `path`'s, and not a
/// field of something else.
fn sameTokensAt(tree: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex, path: Node.Index) bool {
    const first = tree.firstToken(path);
    const len = tree.lastToken(path) - first;
    if (token + len > last) return false;
    if (token > 0 and tree.tokenTag(token - 1) == .period) return false;
    for (0..len + 1) |k| {
        if (!std.mem.eql(u8, tree.tokenSlice(@intCast(first + k)), tree.tokenSlice(@intCast(token + k)))) return false;
    }
    return true;
}

/// Whether `call`, an `openDir`, opens for iterating (`.iterate = true` in
/// its last argument) a directory reached from `b.root`, in its receiver or
/// its path.
fn listsFromRoot(tree: *const Ast, node: Node.Index, call: Ast.full.Call, b: []const u8) bool {
    const params = call.ast.params;
    if (params.len < 2) return false;
    if (!hasField(tree, params[params.len - 1], "iterate", "true")) return false;
    const last = tree.lastToken(node);
    var token = tree.firstToken(node);
    while (token + 2 <= last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or !std.mem.eql(u8, tree.tokenSlice(token), b)) continue;
        if (token > 0 and tree.tokenTag(token - 1) == .period) continue;
        if (tree.tokenTag(token + 1) == .period and std.mem.eql(u8, tree.tokenSlice(token + 2), "root")) return true;
    }
    return false;
}

/// Whether `node` holds `.field = value`, as written.
fn hasField(tree: *const Ast, node: Node.Index, field: []const u8, value: []const u8) bool {
    const last = tree.lastToken(node);
    var token = tree.firstToken(node);
    while (token + 3 <= last) : (token += 1) {
        if (tree.tokenTag(token) != .period or tree.tokenTag(token + 2) != .equal) continue;
        if (std.mem.eql(u8, tree.tokenSlice(token + 1), field) and std.mem.eql(u8, tree.tokenSlice(token + 3), value)) return true;
    }
    return false;
}

fn add(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), node: Node.Index, b: []const u8, seen: Seen) Allocator.Error!void {
    var buffer: [1]Node.Index = undefined;
    const params = tree.fullCall(&buffer, node).?.ast.params;
    const path = params[params.len - 2];
    // The path as written, when it is short enough to read in a hint.
    const shown = switch (tree.nodeTag(path)) {
        .string_literal, .identifier => tree.getNodeSource(path),
        else => "...",
    };
    const hint = if (seen.depends)
        try arena.print("call `{s}.dependOnDirectoryContents` on each directory the walk enters too, or `{s}.graph.poisonCache()`", .{ b, b })
    else if (seen.walks)
        try arena.print("call `{s}.dependOnDirectoryContents({s}.path({s}))`, and the same on each directory the walk enters, or `{s}.graph.poisonCache()`", .{ b, b, shown, b })
    else
        try arena.print("say so next to it with `{s}.dependOnDirectoryContents({s}.path({s}))`, or `{s}.graph.poisonCache()`", .{ b, b, shown, b });
    try findings.append(arena, .{
        .offset = tree.tokenStart(tree.firstToken(node)),
        .hint = hint,
        .detail = .{ .cached = .{
            .path = tree.getNodeSource(path),
            .shape = if (seen.depends) .walked else .listed,
        } },
    });
}

fn addProbe(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), node: Node.Index, b: []const u8) Allocator.Error!void {
    try findings.append(arena, .{
        .offset = tree.tokenStart(tree.firstToken(node)),
        .hint = try arena.print("call `{s}.dependOnDirectoryContents` on the directory it would be in, or the nearest above it that is always there (`{s}.path(\".\")`), as a dependency on a path that is not there fails the configure; or `{s}.graph.poisonCache()`", .{ b, b, b }),
        .detail = .{ .cached = .{
            .path = tree.getNodeSource(probedPath(tree, node)),
            .shape = .probed,
        } },
    });
}

fn addRun(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), node: Node.Index, b: []const u8) Allocator.Error!void {
    try findings.append(arena, .{
        .offset = tree.tokenStart(tree.firstToken(node)),
        .hint = try arena.print("run it as a step instead, `{s}.addSystemCommand(...)` with `has_side_effects = true` and its `captureStdOut()` added as an import for `@embedFile`, which runs on every build; or `{s}.graph.poisonCache()` beside it, which configures anew on every build", .{ b, b }),
        .detail = .{ .cached = .{
            .path = program(tree, node),
            .shape = .ran,
        } },
    });
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col path`, and `walked` for a walk, `probed` for a path asked
/// after, or `ran` for a program run, in source order.
fn expectCached(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const c = finding.detail.cached;
        try out.writer.print("{d}:{d} {s}{s}\n", .{ loc.line + 1, loc.column + 1, c.path, switch (c.shape) {
            .listed => "",
            .walked => " walked",
            .probed => " probed",
            .ran => " ran",
            .read => " read",
            .fed => if (c.kept) " fed, kept" else " fed",
            .fed_dir => if (c.kept) " fed dir, kept" else " fed dir",
        } });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a directory of the build root listed with nothing told to the configure cache (#94)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { var dir = b.root.openDir(b.graph.io, "test", .{ .iterate = true }) catch return; var it = dir.iterate(); while (it.next(b.graph.io) catch null) |e| use(e); }
        \\fn benches(b: *std.Build, io: Io) !void { var dir = try b.root.openDir(io, "src/bench", .{ .iterate = true }); defer dir.close(io); var it = dir.iterate(); _ = &it; }
        \\fn handle(b: *Build) !void { const dir = try b.root.root_dir.handle.openDir(b.graph.io, "tests/rendering", .{ .iterate = true }); var it = dir.iterateAssumeFirstIteration(); _ = &it; }
        \\fn joined(b: *std.Build, path: []const u8) !void { var dir = try std.Io.Dir.cwd().openDir(b.graph.io, try b.root.joinString(b.allocator, path), .{ .iterate = true }); _ = &dir; }
        \\fn walked(b: *std.Build) !void { b.dependOnDirectoryContents(b.path("test")); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); var w = try dir.walk(b.allocator); while (try w.next(b.graph.io)) |e| use(e); }
    ,
        \\1:46 "test"
        \\2:57 "src/bench"
        \\3:46 "tests/rendering"
        \\4:66 try b.root.joinString(b.allocator, path)
        \\5:93 "test" walked
        \\
    );
}

test "not reported: told to the configure cache, poisoned, before 0.17, another path, not listed (#94)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { b.dependOnDirectoryContents(b.path("test")); var dir = b.root.openDir(b.graph.io, "test", .{ .iterate = true }) catch return; var it = dir.iterate(); _ = &it; }
        \\fn metadata(b: *std.Build, cases: []const u8) !void { var dir = try b.root.openDir(b.graph.io, cases, .{ .iterate = true }); b.dependOnDirectoryMetadata(b.path(cases)); _ = &dir; }
        \\fn poisoned(b: *std.Build) !void { b.graph.poisonCache(); var dir = try b.root.openDir(b.graph.io, "dist", .{ .iterate = true }); _ = &dir; }
        \\fn eachDir(b: *std.Build, root: []const u8) !void { b.dependOnDirectoryContents(b.path(root)); var dir = try b.root.openDir(b.graph.io, root, .{ .iterate = true }); var w = try dir.walk(b.allocator); while (try w.next(b.graph.io)) |e| switch (e.kind) { .directory => b.dependOnDirectoryContents(b.path(e.path)), else => {} }; }
        \\fn old(b: *std.Build, io: Io) !void { var dir = try b.build_root.handle.openDir(io, "test", .{ .iterate = true }); _ = &dir; }
        \\fn cwd(b: *std.Build) !void { var dir = try std.Io.Dir.cwd().openDir(b.graph.io, "test", .{ .iterate = true }); _ = &dir; }
        \\fn opened(b: *std.Build) !void { var dir = try b.root.openDir(b.graph.io, "assets", .{}); _ = &dir; }
        \\fn noBuild(root: Path, io: Io) !void { var dir = try root.openDir(io, "test", .{ .iterate = true }); _ = &dir; }
        \\fn dependency(b: *std.Build, dep: *std.Build.Dependency) !void { var dir = try dep.builder.root.openDir(b.graph.io, "src", .{ .iterate = true }); _ = &dir; }
    , "");
}

test "a path of the build root asked after, its absence taken as an answer (#240)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { if (b.root.access(b.graph.io, "locales", .{})) |_| { _ = b.step("locales", "x"); } else |_| {} }
        \\fn seeds(b: *std.Build, step: *Step) void { b.dependOnDirectoryContents(b.path("test")); if (b.root.access(b.graph.io, "db/seeds.zig", .{})) |_| add(b, step) else |_| step.dependOn(&b.addFail("none").step); }
        \\fn dirExists(b: *std.Build, path: []const u8) bool { var d = b.root.openDir(b.graph.io, path, .{}) catch return false; d.close(b.graph.io); return true; }
        \\fn sized(b: *std.Build) u64 { const st = b.root.statFile(b.graph.io, "logo.png") catch |err| { std.log.warn("{t}", .{err}); return 0; }; return st.size; }
        \\fn opened(b: *std.Build) ?std.Io.File { return b.root.openFile(b.graph.io, "LICENSE", .{}) catch null; }
        \\fn handle(b: *std.Build, sub: []const u8) bool { (b.root.root_dir.handle.access(b.graph.io, sub, .{})) catch return false; return true; }
        \\fn source(b: *std.Build, dir: std.Build.LazyPath) ?std.Io.Dir { const root, const sub = switch (dir) { .src_path => |p| .{ p.owner.root, p.sub_path }, else => return null }; return root.openDir(b.graph.io, sub, .{}) catch null; }
        \\fn named(b: *std.Build) bool { const root = b.root; root.access(b.graph.io, "a", .{}) catch |err| switch (err) { error.FileNotFound => return false, else => @panic("x") }; return true; }
        // Only a file that is not there goes on.
        \\fn fresh(b: *std.Build) void { if (b.root.access(b.graph.io, "out", .{})) |_| std.process.fatal("there", .{}) else |_| {} }
    ,
        \\1:40 "locales" probed
        \\2:94 "db/seeds.zig" probed
        \\3:62 path probed
        \\4:42 "logo.png" probed
        \\5:48 "LICENSE" probed
        \\6:51 sub probed
        \\7:182 sub probed
        \\8:53 "a" probed
        \\9:36 "out" probed
        \\
    );
}

test "not reported: a probe that stops the configure, is told, or is of another root (#240)" {
    try expectCached(
        \\fn tried(b: *std.Build) !void { try b.root.access(b.graph.io, "icon.png", .{}); }
        \\fn panics(b: *std.Build) void { b.root.access(b.graph.io, "icon.png", .{}) catch @panic("no icon"); }
        \\fn fatal(b: *std.Build) void { b.root.access(b.graph.io, "icon.png", .{}) catch |err| std.process.fatal("no icon: {t}", .{err}); }
        \\fn handed(b: *std.Build) !void { b.root.access(b.graph.io, "icon.png", .{}) catch |err| return err; }
        \\fn renamed(b: *std.Build) !void { b.root.access(b.graph.io, "icon.png", .{}) catch { log("none"); return error.NoIcon; }; }
        \\fn each(b: *std.Build) void { b.root.access(b.graph.io, "icon.png", .{}) catch |err| switch (err) { error.FileNotFound => @panic("none"), else => unreachable }; }
        \\fn elseFatal(b: *std.Build) void { if (b.root.access(b.graph.io, "icon.png", .{})) |_| {} else |err| std.process.fatal("no icon: {t}", .{err}); }
        \\fn elseHanded(b: *std.Build) !void { if (b.root.access(b.graph.io, "icon.png", .{})) |_| add(b) else |err| return err; }
        \\fn poisoned(b: *std.Build, icon: []const u8) ?[]const u8 { b.root.access(b.graph.io, icon, .{}) catch { b.graph.poisonCache(); return "none"; }; return null; }
        \\fn parent(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("db")); b.root.access(b.graph.io, "db/seeds.zig", .{}) catch return false; return true; }
        \\fn rootDir(b: *std.Build) bool { b.dependOnDirectoryMetadata(b.path(".")); b.root.access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn sameName(b: *std.Build, path: []const u8) bool { b.root.access(b.graph.io, path, .{}) catch return false; b.dependOnFileMetadata(b.path(path)); return true; }
        \\fn old(b: *std.Build) bool { b.build_root.handle.access("locales", .{}) catch return false; return true; }
        \\fn cwd(b: *std.Build) bool { std.Io.Dir.cwd().access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn package(b: *std.Build, dep: *std.Build.Dependency) bool { dep.builder.root.access(b.graph.io, "src", .{}) catch return false; return true; }
        \\fn other(b: *std.Build, root: std.Io.Dir) bool { root.access(b.graph.io, "src", .{}) catch return false; return true; }
        \\fn noBuild(root: Path, io: Io) bool { root.access(io, "src", .{}) catch return false; return true; }
        \\fn local(b: *std.Build) bool { const dir = std.Io.Dir.cwd(); dir.access(b.graph.io, "src", .{}) catch return false; return true; }
    , "");
    // Told of another path, or of one that only shares a name's letters.
    try expectCached(
        \\fn elsewhere(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("test")); b.root.access(b.graph.io, "tests/data", .{}) catch return false; return true; }
        \\fn method(b: *std.Build, path: []const u8, other: []const u8) bool { b.dependOnFileMetadata(b.path(other)); b.root.access(b.graph.io, path, .{}) catch return false; return true; }
    ,
        \\1:81 "tests/data" probed
        \\2:109 path probed
        \\
    );
}

test "not reported: told by a function of the file that makes the dependency (#248)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { dependOnPresence(b, "db/seeds.zig"); if (b.root.access(b.graph.io, "db/seeds.zig", .{})) |_| { _ = b.step("seed", "x"); } else |_| {} }
        \\fn dependOnPresence(b: *std.Build, sub: []const u8) void { const rel = std.fs.path.dirname(sub) orelse "."; b.root.access(b.graph.io, rel, .{}) catch return; b.dependOnDirectoryMetadata(b.path(rel)); }
        \\fn openSourceDir(b: *std.Build, dir: std.Build.LazyPath) ?std.Io.Dir { const root, const sub = switch (dir) { .src_path => |p| .{ p.owner.root, p.sub_path }, else => return null }; watch(b, dir); return root.openDir(b.graph.io, sub, .{}) catch null; }
        \\fn watch(b: *std.Build, dir: std.Build.LazyPath) void { b.dependOnDirectoryMetadata(dir); }
        \\fn noCache(b: *std.Build) void { b.graph.poisonCache(); }
        \\fn poisoned(b: *std.Build) !bool { noCache(b); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); _ = &dir; b.root.access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn listed(b: *std.Build) !void { watch(b, b.path("test")); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); _ = &dir; }
        \\fn walked(b: *std.Build) !void { var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); var w = try dir.walk(b.allocator); while (try w.next(b.graph.io)) |e| watch(b, b.path(e.path)); }
        \\fn watchTree(b: *std.Build, root: []const u8) !void { var w = try (try b.root.openDir(b.graph.io, root, .{ .iterate = true })).walk(b.allocator); b.dependOnDirectoryContents(b.path(root)); while (try w.next(b.graph.io)) |e| b.dependOnDirectoryContents(b.path(e.path)); }
        \\fn treeWalked(b: *std.Build) !void { try watchTree(b, "test"); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); var w = try dir.walk(b.allocator); _ = &w; }
    , "");
}

test "a function of the file that tells of another path, or nothing, or only by another (#248)" {
    try expectCached(
        \\fn watch(b: *std.Build, dir: []const u8) void { b.dependOnDirectoryContents(b.path(dir)); }
        \\fn elsewhere(b: *std.Build) bool { watch(b, "test"); b.root.access(b.graph.io, "db/seeds.zig", .{}) catch return false; return true; }
        \\fn install(b: *std.Build, path: []const u8) void { _ = b.addInstallFile(b.path(path), path); }
        \\fn installed(b: *std.Build) bool { install(b, "locales"); b.root.access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn outer(b: *std.Build, dir: []const u8) void { watch(b, dir); }
        \\fn twoDown(b: *std.Build) bool { outer(b, "locales"); b.root.access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn byB(b: *std.Build, other: []const u8) bool { const path = b.pathJoin(&.{ "db", "seeds.zig" }); watch(b, other); b.root.access(b.graph.io, path, .{}) catch return false; return true; }
        \\fn byField(b: *std.Build, cfg: Config, other: Config) bool { const path = cfg.dir; watch(b, other.dir); b.root.access(b.graph.io, path, .{}) catch return false; return true; }
        \\const B = struct { fn tell(b: *std.Build, dir: []const u8) void { _ = b; _ = dir; } fn named(b: *std.Build) bool { tell(b, "locales"); b.root.access(b.graph.io, "locales", .{}) catch return false; return true; } };
        \\const A = struct { fn tell(b: *std.Build, dir: []const u8) void { b.dependOnDirectoryContents(b.path(dir)); } };
        \\fn listed(b: *std.Build) !void { install(b, "test"); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); _ = &dir; }
        \\fn walked(b: *std.Build) !void { watch(b, "test"); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); var w = try dir.walk(b.allocator); _ = &w; }
    ,
        \\2:54 "db/seeds.zig" probed
        \\4:59 "locales" probed
        \\6:55 "locales" probed
        \\7:116 path probed
        \\8:105 path probed
        \\9:136 "locales" probed
        \\11:68 "test"
        \\12:66 "test" walked
        \\
    );
}

test "a probe whose path is a const made with ++, told of the directory it would be in (#374)" {
    try expectCached(
        \\const set_dir = "patches/" ++ @import("builtin").zig_version_string;
        \\pub fn build(b: *std.Build) void { b.dependOnDirectoryContents(b.path("patches")); var sets = b.root.openDir(b.graph.io, set_dir, .{}) catch return; sets.close(b.graph.io); }
        \\const base = "assets";
        \\const icons = base ++ "/icons/" ++ name;
        \\fn chained(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("assets/icons")); b.root.access(b.graph.io, icons, .{}) catch return false; return true; }
        \\fn above(b: *std.Build) bool { b.dependOnDirectoryMetadata(b.path("assets")); b.root.access(b.graph.io, icons, .{}) catch return false; return true; }
        \\const whole = "db/" ++ "seeds.zig";
        \\fn literals(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("db")); b.root.access(b.graph.io, whole, .{}) catch return false; return true; }
        \\const plain = "locales";
        \\fn named(b: *std.Build) bool { b.dependOnDirectoryContents(b.path(".")); b.root.access(b.graph.io, plain, .{}) catch return false; return true; }
        \\fn local(b: *std.Build, v: []const u8) bool { const sub = "patches/" ++ v; b.dependOnDirectoryContents(b.path("patches")); b.root.access(b.graph.io, sub, .{}) catch return false; return true; }
    , "");
}

test "a probe whose path is a const made with ++, told of another directory (#374)" {
    try expectCached(
        \\const versioned = "patches" ++ @import("builtin").zig_version_string;
        \\fn joined(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("patches")); b.root.access(b.graph.io, versioned, .{}) catch return false; return true; }
        \\const tests = "tests/" ++ name;
        \\fn sibling(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("test")); b.root.access(b.graph.io, tests, .{}) catch return false; return true; }
        \\const deep = "assets/" ++ name;
        \\fn below(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("assets/icons")); b.root.access(b.graph.io, deep, .{}) catch return false; return true; }
        \\var mutable: []const u8 = "db/seeds.zig";
        \\fn changed(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("db")); b.root.access(b.graph.io, mutable, .{}) catch return false; return true; }
        \\const unknown = prefix ++ "/x";
        \\fn start(b: *std.Build) bool { b.dependOnDirectoryContents(b.path("patches")); b.root.access(b.graph.io, unknown, .{}) catch return false; return true; }
        \\fn localVar(b: *std.Build) bool { var sub: []const u8 = "patches/x"; b.dependOnDirectoryContents(b.path("patches")); b.root.access(b.graph.io, sub, .{}) catch return false; return true; }
    ,
        \\2:81 versioned probed
        \\4:79 tests probed
        \\6:85 deep probed
        \\8:77 mutable probed
        \\10:80 unknown probed
        \\11:118 sub probed
        \\
    );
}

test "a program run while the build configures (#344)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { const commit = switch (b.runFallible(&.{ "git", "rev-parse", "--short", "HEAD" }, .{})) { .success => |out| out, else => "" }; use(commit); }
        \\fn version(b: *std.Build) []const u8 { return std.mem.trimEnd(u8, b.run(&.{ "git", "describe", "--tags" }), "\n"); }
        \\fn old(b: *std.Build) ![]const u8 { var code: u8 = 0; return b.runAllowFail(&[_][]const u8{ "git", "describe" }, &code, .ignore); }
        \\fn pkg(b: *std.Build, name: []const u8) []const u8 { const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config"; return b.run(&.{ pkg_config, "--cflags-only-I", name }); }
        \\fn held(b: *std.Build, command: []const []const u8) []const u8 { return b.run(command); }
        \\fn joined(b: *std.Build, args: []const []const u8) ![]const u8 { return b.run(try std.mem.concat(b.allocator, []const u8, &.{ &.{"git"}, args })); }
        \\fn effect(b: *std.Build) void { _ = b.run(&.{ "rm", "-rf", "snapshot" }); }
        \\fn entry(b: *std.Build) []const u8 { _ = Entry{ .build_root = "." }; return b.run(&.{ "git", "describe" }); }
    ,
        \\1:59 "git" ran
        \\2:67 "git" ran
        \\3:62 "git" ran
        \\4:73 "PKG_CONFIG" read
        \\4:139 pkg_config ran
        \\5:73 command ran
        \\6:73 ... ran
        \\7:37 "rm" ran
        \\8:77 "git" ran
        \\
    );
}

test "a variable of the environment read while the build configures (#433)" {
    try expectCached(
        \\pub fn build(b: *std.Build) void { const name = b.graph.environ_map.get("STEP_NAME") orelse "none"; _ = b.step(name, "named by the environment"); }
        \\fn browser(b: *std.Build, run: *std.Build.Step.Run) void { run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium"); }
        \\fn ci(b: *std.Build) bool { return b.graph.environ_map.contains("CI"); }
        \\fn pointer(b: *std.Build) bool { return b.graph.environ_map.getPtr("HOME") != null; }
        // Through a local declared from it, by address or by copy, and a
        // variable named by a constant.
        \\fn alias(b: *std.Build) void { const env = &b.graph.environ_map; if (env.get("PATH")) |v| use(v); if (env.get(sdk_root)) |v| use(v); }
        \\fn copy(b: *std.Build) void { const env = b.graph.environ_map; if (env.contains(if (windows) "LOCALAPPDATA" else "HOME")) use("home"); }
        // A dependency on a path tells the cache nothing of the environment.
        \\fn told(b: *std.Build) ?[]const u8 { b.dependOnFileContents(b.path("VERSION")); return b.graph.environ_map.get("VERSION"); }
        // The build handed in a struct, as a local of the function.
        \\fn special(app: App, cmd: []const []const u8) void { const b = app.b; const run = b.addSystemCommand(cmd); run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium"); }
        \\fn dependency(dep: *std.Build.Dependency) bool { const b = dep.builder; return b.graph.environ_map.contains("CI"); }
    ,
        \\1:49 "STEP_NAME" read
        \\2:71 "CHROMIUM" read
        \\3:36 "CI" read
        \\4:41 "HOME" read
        \\5:70 "PATH" read
        \\5:103 sdk_root read
        \\6:68 ... read
        \\7:88 "VERSION" read
        \\8:119 "CHROMIUM" read
        \\9:80 "CI" read
        \\
    );
}

test "not reported: the cache turned off, another map, a write, at make time, or for a Zig before 0.17 (#433)" {
    try expectCached(
        \\fn poisoned(b: *std.Build) ?[]const u8 { b.graph.poisonCache(); return b.graph.environ_map.get("CHROMIUM"); }
        \\fn found(b: *std.Build) ?[]const u8 { _ = b.findProgram(.{ .names = &.{"node"} }); return b.graph.environ_map.get("CHROMIUM"); }
        \\fn noCache(b: *std.Build) void { b.graph.poisonCache(); }
        \\fn helperPoisons(b: *std.Build) ?[]const u8 { noCache(b); return b.graph.environ_map.get("CHROMIUM"); }
        // Not the build's environment: another map, another build's, a
        // step's own, and a local that is not declared from it.
        \\fn other(b: *std.Build, map: *const Map, run: *std.Build.Step.Run) void { _ = b; _ = map.get("CI"); _ = run.environ_map.?.get("CI"); _ = b.graph.names.get("CI"); _ = b.modules.contains("CI"); }
        \\fn another(b: *std.Build, dep: *std.Build.Dependency) bool { _ = b; return dep.builder.graph.environ_map.contains("CI"); }
        \\fn unrelated(b: *std.Build) void { const env = b.graph.names; _ = env.get("CI"); }
        // Not a read of one variable.
        \\fn written(b: *std.Build) !void { try b.graph.environ_map.put("CI", "1"); _ = b.graph.environ_map.count(); _ = b.graph.environ_map.swapRemove("CI"); _ = b.graph.environ_map.get(); _ = b.graph.environ_map.get("A", "B"); }
        // When a step is made, the environment is the one of that build.
        \\fn make(s: *std.Build.Step, options: std.Build.Step.MakeOptions) !void { _ = options; const b = s.owner; _ = b.graph.environ_map.get("CI"); }
        \\fn makeApp(app: *App, options: Step.MakeOptions) !void { _ = options; const b = app.b; _ = b.graph.environ_map.get("CI"); }
        // A build named by a local is asked only for the environment: a
        // field named `b` may be anything.
        \\fn pair(p: Pair) []const u8 { const b = p.b; if (b.root.access(p.io, "x", .{})) |_| {} else |_| {} return b.run(&.{"git"}); }
        // No build is named: a field of another name, and no statement of
        // the function's own.
        \\fn owner(s: *Step) void { const b = s.owner; _ = b.graph.environ_map.get("CI"); }
        \\fn nested(app: App) void { if (app.on) { const b = app.b; _ = b.graph.environ_map.get("CI"); } }
    , "");
    // A file that reads `build_root` anywhere is for a Zig before 0.17,
    // whose configure phase always runs.
    try expectCached(
        \\fn ci(b: *std.Build) bool { return b.graph.environ_map.contains("CI"); }
        \\fn root(b: *std.Build) []const u8 { return b.build_root.path orelse "."; }
    , "");
}

test "not reported: a run that is told, turns the cache off, is at make time, or for a Zig before 0.17 (#344)" {
    try expectCached(
        \\fn told(b: *std.Build) []const u8 { b.dependOnFileMetadata(b.path(".git/logs/HEAD")); return b.run(&.{ "git", "rev-parse", "HEAD" }); }
        \\fn poisoned(b: *std.Build) []const u8 { b.graph.poisonCache(); return b.run(&.{ "git", "rev-parse", "HEAD" }); }
        \\fn found(b: *std.Build) []const u8 { const git = b.findProgram(.{ .names = &.{"git"} }) orelse return ""; return b.run(&.{ git, "describe" }); }
        \\fn watchGit(b: *std.Build) void { b.dependOnFileMetadata(b.path(".git/logs/HEAD")); }
        \\fn helped(b: *std.Build) []const u8 { watchGit(b); return b.run(&.{ "git", "rev-parse", "HEAD" }); }
        \\fn noCache(b: *std.Build) void { b.graph.poisonCache(); }
        \\fn helperPoisons(b: *std.Build) []const u8 { noCache(b); return b.run(&.{ "git", "rev-parse", "HEAD" }); }
        \\fn step(b: *std.Build, run: *std.Build.Step.Run) void { _ = b; run.run(); }
        \\fn package(b: *std.Build, dep: *std.Build.Dependency) []const u8 { _ = b; return dep.builder.run(&.{"git"}); }
        \\fn make(s: *std.Build.Step, options: std.Build.Step.MakeOptions) !void { _ = options; const b = s.owner; _ = b.run(&.{ "git", "describe" }); }
    , "");
    // A file that reads `build_root` anywhere is for a Zig before 0.17,
    // whose configure phase always runs.
    try expectCached(
        \\fn version(b: *std.Build) []const u8 { return b.run(&.{ "git", "describe" }); }
        \\fn root(b: *std.Build) []const u8 { return b.build_root.path orelse "."; }
    , "");
    // findProgram turns the cache off for a listing and a probe too.
    try expectCached(
        \\fn foundProbe(b: *std.Build) bool { _ = b.findProgram(.{ .names = &.{"git"} }); b.root.access(b.graph.io, "locales", .{}) catch return false; return true; }
        \\fn foundList(b: *std.Build) !void { _ = b.findProgram(.{ .names = &.{"git"} }); var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true }); _ = &dir; }
    , "");
}

test "a run step Zig caches, given a path as a plain string or a directory of the build root (#434)" {
    // Each passes stale after what is at the path changes, Zig 0.17.1:
    // the step is "cached" in the build's summary.
    try expectCached(
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }) });
        \\    const broken = b.addRunArtifact(tool);
        \\    broken.addArg("fixtures/broken");
        \\    broken.setCwd(b.path("."));
        \\    broken.expectExitCode(1);
        \\    const gen = b.addSystemCommand(&.{ "python3", "tools/gen.py", "--schema" });
        \\    gen.addArgs(&.{ "--in", "data/schema.json", "-o" });
        \\    const out = gen.addOutputFileArg("schema.zig");
        \\    _ = out;
        \\    const frames = b.addRunArtifact(tool);
        \\    frames.addDirectoryArg(b.path("src/frames"));
        \\    _ = frames.captureStdOut(.{});
        \\    const tar = std.Build.Step.Run.create(b, "tar");
        \\    tar.addArgs(&.{ "tar", "caf" });
        \\    tar.addDirectoryArg(b.path("."));
        \\    tar.addArg("docs/README.md");
        \\    tar.expectStdErrEqual("");
        \\    const script = b.addSystemCommand(&.{"scripts/check.sh"});
        \\    script.addCheck(.{ .expect_term = .{ .exited = 0 } });
        \\    // A working directory the build makes: the string is in there,
        \\    // and the directory of the build root is as it was.
        \\    const inputs = b.addWriteFiles();
        \\    const moved = b.addRunArtifact(tool);
        \\    moved.setCwd(inputs.getDirectory());
        \\    moved.addArg("fixtures/broken");
        \\    moved.addDirectoryArg(b.path("fixtures"));
        \\    moved.expectStdOutMatch("ok");
        \\}
        \\// Two blocks, a run of the same name in each.
        \\fn two(b: *std.Build, tool: *std.Build.Step.Compile) void {
        \\    {
        \\        const run = b.addRunArtifact(tool);
        \\        run.addArg("cases/one");
        \\        run.expectExitCode(0);
        \\    }
        \\    {
        \\        const run = b.addRunArtifact(tool);
        \\        run.addArg("cases/two");
        \\        run.has_side_effects = true;
        \\        run.expectExitCode(0);
        \\    }
        \\    {
        \\        const run = b.addRunArtifact(tool);
        \\        run.addArg("cases/three");
        \\        run.expectExitCode(0);
        \\    }
        \\}
        \\
    ,
        \\5:19 "fixtures/broken" fed
        \\8:51 "tools/gen.py" fed, kept
        \\9:29 "data/schema.json" fed, kept
        \\13:35 "src/frames" fed dir, kept
        \\17:32 "." fed dir
        \\18:16 "docs/README.md" fed
        \\20:42 "scripts/check.sh" fed
        \\28:34 "fixtures" fed dir
        \\35:20 "cases/one" fed
        \\46:20 "cases/three" fed
        \\
    );
}

test "not reported: a run that is not cached, has its inputs named, or is given no path of the build root" {
    try expectCached(
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig") }) });
        \\    // Neither checked nor kept: it runs every time.
        \\    const plain = b.addRunArtifact(tool);
        \\    plain.addArg("fixtures/broken");
        \\    plain.addDirectoryArg(b.path("fixtures"));
        \\    b.step("plain", "").dependOn(&plain.step);
        \\    // Said to run every time.
        \\    const always = b.addRunArtifact(tool);
        \\    always.addArg("fixtures/broken");
        \\    always.has_side_effects = true;
        \\    always.expectExitCode(1);
        \\    const shown = b.addRunArtifact(tool);
        \\    shown.addArg("fixtures/broken");
        \\    shown.stdio = .inherit;
        \\    shown.expectExitCode(1);
        \\    // Its inputs named, by the script or by the program.
        \\    const told = b.addRunArtifact(tool);
        \\    told.addArg("fixtures/broken");
        \\    told.addDirectoryArg(b.path("fixtures"));
        \\    told.addFileInput(b.path("fixtures/broken/bad.txt"));
        \\    told.expectExitCode(1);
        \\    const deps = b.addRunArtifact(tool);
        \\    deps.addArg("fixtures/broken");
        \\    _ = deps.addDepFileOutputArg("deps.d");
        \\    _ = deps.addOutputFileArg("out.txt");
        \\    // Handed on: what is done with it there is not seen.
        \\    const handed = b.addRunArtifact(tool);
        \\    handed.addArg("fixtures/broken");
        \\    handed.expectExitCode(1);
        \\    addInputs(b, handed, "fixtures");
        \\    // A working directory the build makes.
        \\    const inputs = b.addWriteFiles();
        \\    const moved = b.addRunArtifact(tool);
        \\    moved.setCwd(inputs.getDirectory());
        \\    moved.addArg("fixtures/broken");
        \\    moved.expectExitCode(1);
        \\    // No path of the build root: a flag, a path from the root of
        \\    // the disk, a URL, text, a name with no directory, and a
        \\    // string that is an argument of something else.
        \\    const other = b.addSystemCommand(&.{ "/usr/bin/env", "node" });
        \\    other.addArgs(&.{ "--prefix=dist/web", "-Iinclude/zig", "/etc/hosts", "https://example.com/a", "two words/here", "README.md", "10.15" });
        \\    other.addArg(b.fmt("{s}/x", .{"fixtures/broken"}));
        \\    other.addFileArg(b.path("fixtures/broken/bad.txt"));
        \\    other.expectExitCode(0);
        \\    // A directory that is not one of the build root, written out.
        \\    const made = b.addRunArtifact(tool);
        \\    made.addDirectoryArg(inputs.getDirectory());
        \\    made.addDirectoryArg(tool.getEmittedBinDirectory());
        \\    made.addDirectoryArg(b.dependency("theirs", .{}).path("fixtures"));
        \\    const dep = b.dependency("theirs", .{});
        \\    made.addDirectoryArg(dep.path("fixtures"));
        \\    made.addDirectoryArg(b.path(b.fmt("{s}", .{"fixtures"})));
        \\    made.expectExitCode(0);
        \\    // A directory behind a prefix: a place to start from or to look
        \\    // in, with what is read there named some other way.
        \\    const based = b.addSystemCommand(&.{ "tar", "caf" });
        \\    based.addPrefixedDirectoryArg("-C", b.path("."));
        \\    based.addDirectoryArg2(b.path("src"), .{ .prefix = "--include-path=" });
        \\    based.addDecoratedDirectoryArg("-I", b.path("include"), "/");
        \\    based.addArtifactArg(tool);
        \\    _ = based.captureStdErr(.{});
        \\    // Not a run step, and a field named as one is.
        \\    const files = b.addWriteFiles();
        \\    files.addArg("fixtures/broken");
        \\    files.expectExitCode(1);
        \\    const holder = .{ .broken = 1 };
        \\    _ = holder.broken;
        \\}
        \\fn made(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step.Run {
        \\    // Returned: the caller may say more of it.
        \\    const run = b.addRunArtifact(tool);
        \\    run.addArg("fixtures/broken");
        \\    run.expectExitCode(1);
        \\    return run;
        \\}
        \\// The second `run` is not a run step, and not the first one either.
        \\fn scoped(b: *std.Build, tool: *std.Build.Step.Compile) void {
        \\    {
        \\        const run = b.addRunArtifact(tool);
        \\        run.addArg("cases/one");
        \\    }
        \\    {
        \\        const run = checker(b);
        \\        run.expectExitCode(0);
        \\    }
        \\}
        \\// No `*std.Build` parameter: not read as a build function.
        \\fn elsewhere(owner: anytype, tool: anytype) void {
        \\    const run = owner.addRunArtifact(tool);
        \\    run.addArg("fixtures/broken");
        \\    run.expectExitCode(1);
        \\}
        \\
    , "");
}

test "a call's arguments are read for strings up to a number of tokens" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try source.writer.writeAll("const std = @import(\"std\");\npub fn build(b: *std.Build, tool: *std.Build.Step.Compile) void {\n");
    try source.writer.writeAll("    const run = b.addRunArtifact(tool);\n    run.addArgs(&.{ \"cases/first\"");
    for (0..fed_tokens) |_| try source.writer.writeAll(", \"x\"");
    try source.writer.writeAll(", \"cases/last\" });\n    run.expectExitCode(0);\n}\n");
    const text = try gpa.dupeSentinel(u8, source.written(), 0);
    defer gpa.free(text);
    try expectCached(text,
        \\4:21 "cases/first" fed
        \\
    );
}

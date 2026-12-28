//! Looks for code that parses, or nearly, and ends a run, or takes it too
//! long (#504). zigvet reads code it did not write, and what ended it so
//! far was a file that is odd rather than broken: a function with no name,
//! a callee with none (#288).
//!
//! An input is a case of `test/cases` with a few of its tokens deleted,
//! repeated, swapped or replaced by some of another case: most of these
//! still parse, or fail late, which random bytes never do. It is checked
//! as a run checks it, `survey.vetAll`, beside a second file that calls
//! what the case declares, for the rules that read across files. An input
//! is made from its number alone, so the number is all there is to keep.
//!
//! A shape is a function of a case with its statements written over and
//! over, checked at one length and at four times that. A run whose time
//! grows with the file takes four times as long, one that walks the file
//! or the function again for each statement sixteen, which on a file of
//! any size is one that does not end (#420, #423, #443).
//!
//! `zig build test` runs `fuzz test`: every edit of one token that differs
//! in the tokens around it, a fixed number of inputs, and the shapes, at
//! lengths a Debug build is through in seconds. `zig build fuzz -- [SECONDS
//! [FROM]]` runs inputs for that long, from number FROM, and the shapes at
//! lengths more like a large file's. `zig build fuzz -- input N` prints
//! input N and runs it, and `-- edit N` the Nth edit of one token.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Io = std.Io;
const Token = std.zig.Token;

const report = @import("report.zig");
const survey = @import("survey.zig");

const cases_dir = "test/cases";

/// The inputs `zig build test` runs, after every edit of one token.
const fixed_inputs = 2_000;

/// How long an input may take before it is said to hang. The slowest takes
/// a few hundredths of a second in a Debug build.
const hang_seconds = 60;

const usage =
    \\Usage: zig build fuzz -- [SECONDS [FROM]]
    \\       zig build fuzz -- input N | edit N | shape CASE FUNCTION flat|blocks
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    var corpus: Corpus = try .read(arena, io);
    const first = if (args.len > 0) args[0] else "60";
    if (args.len == 2 and std.mem.eql(u8, first, "input")) return show(arena, io, &corpus, .{ .input = std.fmt.parseInt(u64, args[1], 10) catch return wrongUsage() });
    if (args.len == 2 and std.mem.eql(u8, first, "edit")) return show(arena, io, &corpus, .{ .edit = std.fmt.parseInt(u32, args[1], 10) catch return wrongUsage() });
    if (args.len == 4 and std.mem.eql(u8, first, "shape")) return printShape(arena, io, &corpus, args[1..4]);
    if (std.mem.eql(u8, first, "test")) {
        try corpus.addEdits(arena);
        const inputs: Inputs = .{ .corpus = &corpus, .from = 0, .count = corpus.edits.items.len + fixed_inputs, .until = null };
        return @intFromBool(!try inputs.run(init.gpa, io) or !try shapes(init.gpa, io, &corpus, .longest));
    }
    const seconds = std.fmt.parseInt(u32, first, 10) catch return wrongUsage();
    const from = if (args.len > 1) std.fmt.parseInt(u64, args[1], 10) catch return wrongUsage() else 0;
    const until = Io.Clock.awake.now(io).addDuration(.fromSeconds(seconds));
    const inputs: Inputs = .{ .corpus = &corpus, .from = from, .count = std.math.maxInt(u64) - from, .until = until };
    return @intFromBool(!try inputs.run(init.gpa, io) or !try shapes(init.gpa, io, &corpus, .all));
}

/// Prints the input or the edit `which` names, and runs it.
fn show(arena: Allocator, io: Io, corpus: *Corpus, which: Doing) !u8 {
    doing = which;
    const files = switch (which) {
        .input => |number| try corpus.input(arena, number),
        .edit => |number| files: {
            try corpus.addEdits(arena);
            if (number >= corpus.edits.items.len) return wrongUsage();
            break :files try corpus.edited(arena, corpus.edits.items[@intCast(number)]);
        },
        else => unreachable,
    };
    var buffer: [4096]u8 = undefined;
    var out: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    try out.interface.print("{s}\n// ---- and beside it:\n{s}", .{ files.case, files.caller });
    try out.interface.flush();
    try check(std.heap.smp_allocator, files);
    std.debug.print("it ends no run\n", .{});
    return 0;
}

/// Prints the case, the function and the form `args` name as the longer of
/// the two files `shapes` checks.
fn printShape(arena: Allocator, io: Io, corpus: *const Corpus, args: []const [:0]const u8) !u8 {
    const form = std.meta.stringToEnum(Shape.Form, args[2]) orelse return wrongUsage();
    for (try Shape.all(arena, corpus)) |shape| {
        if (!std.mem.eql(u8, shape.case.path, args[0]) or !std.mem.eql(u8, shape.name, args[1])) continue;
        try Io.File.stdout().writeStreamingAll(io, try shape.written(arena, form, 4 * shape.times()));
        return 0;
    }
    return wrongUsage();
}

fn wrongUsage() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

// ---- What to say of a run that ends.

const Doing = union(enum) { nothing, input: u64, edit: u64, shape: []const u8 };

/// What this thread checks, for the panic handler.
threadlocal var doing: Doing = .nothing;

pub const panic = std.debug.FullPanic(struct {
    fn say(message: []const u8, first_address: ?usize) noreturn {
        sayDoing();
        std.debug.defaultPanic(message, first_address);
    }
}.say);

pub const debug = struct {
    pub fn handleSegfault(address: ?usize, name: []const u8, context: ?std.debug.CpuContextPtr) noreturn {
        sayDoing();
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

fn sayDoing() void {
    switch (doing) {
        .nothing => {},
        .input, .edit => |number, what| std.debug.print("zigvet ends on {t} {d}: `zig build fuzz -- {t} {d}` prints it\n", .{ what, number, what, number }),
        .shape => |name| std.debug.print("zigvet ends on the statements of {s}, repeated\n", .{name}),
    }
}

// ---- The cases, and the inputs made from them.

const Case = struct {
    path: []const u8,
    /// The rule's: the directory it is in.
    rule: []const u8,
    source: [:0]const u8,
    /// Each token with the space after it.
    tokens: []const Piece,
    /// A file that calls what this one declares.
    caller: [:0]const u8,
};

const Piece = struct { tag: Token.Tag, text: []const u8 };

/// The two files of an input.
const Files = struct { case: [:0]const u8, caller: [:0]const u8 };

const Corpus = struct {
    cases: []const Case,
    /// The edits of one token that come before the seeded inputs, for
    /// `fuzz test`.
    edits: std.ArrayList(Edit) = .empty,

    const Edit = struct { case: usize, at: usize, what: enum { delete, repeat } };

    fn read(arena: Allocator, io: Io) !Corpus {
        var dir = try Io.Dir.cwd().openDir(io, cases_dir, .{ .iterate = true });
        defer dir.close(io);
        var cases: std.ArrayList(Case) = .empty;
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            const path = try arena.dupe(u8, entry.path);
            // An input has the same number on every system.
            std.mem.replaceScalar(u8, path, '\\', '/');
            const source = try dir.readFileAllocOptions(io, path, arena, .limited(1 << 20), .of(u8), 0);
            const tokens = try piecesOf(arena, source);
            try cases.append(arena, .{
                .path = path,
                .rule = std.Io.Dir.path.dirname(path) orelse path,
                .source = source,
                .tokens = tokens,
                .caller = try callerOf(arena, tokens),
            });
        }
        // The order a directory is listed in is not the same everywhere.
        std.mem.sort(Case, cases.items, {}, struct {
            fn lessThan(_: void, a: Case, b: Case) bool {
                return std.mem.order(u8, a.path, b.path) == .lt;
            }
        }.lessThan);
        if (cases.items.len == 0) return error.NoCases;
        return .{ .cases = cases.items };
    }

    /// `source` in pieces, but for the comments that end it.
    fn piecesOf(arena: Allocator, source: [:0]const u8) Allocator.Error![]const Piece {
        var pieces: std.ArrayList(Piece) = .empty;
        var tokenizer: std.zig.Tokenizer = .init(source);
        var token = tokenizer.next();
        while (token.tag != .eof) {
            const next = tokenizer.next();
            const end = if (next.tag == .eof) token.loc.end else next.loc.start;
            try pieces.append(arena, .{ .tag = token.tag, .text = source[token.loc.start..end] });
            token = next;
        }
        return pieces.items;
    }

    /// The case in `tokens` with each call of a function of its own made
    /// through an import of it, and a fuzz test, which has the rules that
    /// read fuzz targets look at the case's functions too.
    fn callerOf(arena: Allocator, tokens: []const Piece) Allocator.Error![:0]const u8 {
        var functions: std.StringHashMapUnmanaged(void) = .empty;
        for (tokens[0..tokens.len -| 1], tokens[1..]) |token, next| {
            if (token.tag == .keyword_fn and next.tag == .identifier) try functions.put(arena, std.mem.trimEnd(u8, next.text, " \n"), {});
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "const case_file = @import(\"case.zig\");\n" ++
            "test \"fuzz\" { try @import(\"std\").testing.fuzz({}, case_file.one, .{}); }\n");
        for (tokens, 0..) |token, i| {
            const called = token.tag == .identifier and i > 0 and i + 1 < tokens.len and tokens[i + 1].tag == .l_paren and
                tokens[i - 1].tag != .period and tokens[i - 1].tag != .keyword_fn;
            if (called and functions.contains(std.mem.trimEnd(u8, token.text, " \n"))) try out.appendSlice(arena, "case_file.");
            try out.appendSlice(arena, token.text);
        }
        return arena.dupeSentinel(u8, out.items, 0);
    }

    /// Lists each token to delete that has not been seen between the same
    /// two kinds of token in a case of the same rule, and each to repeat
    /// that has not been in any case.
    fn addEdits(corpus: *Corpus, arena: Allocator) Allocator.Error!void {
        const Around = struct { rule: u64, tags: [3]Token.Tag };
        var seen: std.AutoHashMapUnmanaged(Around, void) = .empty;
        for (corpus.cases, 0..) |case, c| {
            const rule = std.hash.Wyhash.hash(0, case.rule);
            for (case.tokens[1..case.tokens.len -| 1], 1..) |token, at| {
                const tags: [3]Token.Tag = .{ case.tokens[at - 1].tag, token.tag, case.tokens[at + 1].tag };
                if ((try seen.getOrPut(arena, .{ .rule = rule, .tags = tags })).found_existing) continue;
                try corpus.edits.append(arena, .{ .case = c, .at = at, .what = .delete });
                if ((try seen.getOrPut(arena, .{ .rule = 0, .tags = tags })).found_existing) continue;
                try corpus.edits.append(arena, .{ .case = c, .at = at, .what = .repeat });
            }
        }
    }

    /// Input `number`, and nothing else decides it: a case with one to
    /// four edits.
    fn input(corpus: *const Corpus, arena: Allocator, number: u64) Allocator.Error!Files {
        var prng: std.Random.DefaultPrng = .init(number);
        const random = prng.random();
        const case = &corpus.cases[below(random, corpus.cases.len)];
        var tokens: std.ArrayList(Piece) = .empty;
        try tokens.appendSlice(arena, case.tokens);
        for (0..1 + below(random, 4)) |_| {
            if (tokens.items.len == 0) break;
            const at = below(random, tokens.items.len);
            const some = 1 + below(random, @min(3, tokens.items.len - at));
            switch (random.uintLessThan(u8, 5)) {
                0 => tokens.replaceRangeAssumeCapacity(at, some, &.{}),
                1 => try tokens.insertSlice(arena, at, try arena.dupe(Piece, tokens.items[at..][0..some])),
                2 => std.mem.swap(Piece, &tokens.items[at], &tokens.items[below(random, tokens.items.len)]),
                // Some of another case's, before what is there or for it.
                else => |how| {
                    const other = corpus.cases[below(random, corpus.cases.len)].tokens;
                    const from = below(random, other.len);
                    const taken = other[from..][0 .. 1 + below(random, @min(8, other.len - from))];
                    try tokens.replaceRange(arena, at, if (how == 3) 0 else some, taken);
                },
            }
        }
        return .{ .case = try textOf(arena, tokens.items), .caller = case.caller };
    }

    /// A number under `n`, the same on every target.
    fn below(random: std.Random, n: usize) usize {
        return @intCast(random.uintLessThan(u64, n));
    }

    /// The case `edit` is of, with it made.
    fn edited(corpus: *const Corpus, arena: Allocator, edit: Edit) Allocator.Error!Files {
        const case = &corpus.cases[edit.case];
        const before = case.tokens[0..edit.at];
        const rest = case.tokens[edit.at + @intFromBool(edit.what == .delete) ..];
        const again = case.tokens[edit.at..][0..@intFromBool(edit.what == .repeat)];
        return .{ .case = try textOf(arena, try std.mem.concat(arena, Piece, &.{ before, again, rest })), .caller = case.caller };
    }

    /// The text of `tokens`, with a space where two would run together.
    fn textOf(arena: Allocator, tokens: []const Piece) Allocator.Error![:0]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (tokens) |token| {
            const joined = out.items.len > 0 and isWord(out.items[out.items.len - 1]) and isWord(token.text[0]);
            if (joined) try out.append(arena, ' ');
            try out.appendSlice(arena, token.text);
        }
        return arena.dupeSentinel(u8, out.items, 0);
    }

    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '@' or c == '"';
    }
};

/// Checks `files` as a run of `zigvet .` would, and drops what it prints.
fn check(gpa: Allocator, files: Files) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var walked: survey.Walked = .empty;
    const paths: []const []const u8 = &.{ "case.zig", "caller.zig" };
    for (paths) |path| try walked.put(arena, path, {});
    var dropped: Io.Writer.Discarding = .init(&.{});
    var reports: report.Out = .init(gpa, &dropped.writer, .text);
    defer reports.deinit();
    _ = try survey.vetAll(gpa, arena, paths, &.{ .{ .text = files.case }, .{ .text = files.caller } }, &walked, &reports);
}

/// Inputs from number `from` on, checked on every CPU: `count` of them, or
/// as many as there is time for.
const Inputs = struct {
    corpus: *const Corpus,
    from: u64,
    count: u64,
    until: ?Io.Timestamp,

    const Shared = struct {
        next: std.atomic.Value(u64) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
        workers: []Worker,
    };

    /// What a thread is on, for the one that watches.
    const Worker = struct { number: std.atomic.Value(u64) = .init(idle), since: std.atomic.Value(i64) = .init(0) };
    const idle = std.math.maxInt(u64);

    fn run(inputs: Inputs, gpa: Allocator, io: Io) !bool {
        const workers = try gpa.alloc(Worker, @min(8, std.Thread.getCpuCount() catch 1));
        defer gpa.free(workers);
        @memset(workers, .{});
        var shared: Shared = .{ .workers = workers };
        var watch = io.concurrent(watchFor, .{ io, &shared }) catch null;
        defer if (watch) |*w| w.cancel(io);
        var group: Io.Group = .init;
        for (workers) |*worker| group.async(io, work, .{ inputs, io, &shared, worker });
        try group.await(io);
        const done = @min(shared.next.load(.monotonic), inputs.count);
        if (inputs.until != null) std.debug.print("{d} inputs, from {d} to {d}, end no run\n", .{ done, inputs.from, inputs.from + done });
        return !shared.failed.load(.monotonic);
    }

    fn work(inputs: Inputs, io: Io, shared: *Shared, worker: *Worker) void {
        defer worker.number.store(idle, .monotonic);
        defer doing = .nothing;
        while (true) {
            if (inputs.until) |until| if (Io.Clock.awake.now(io).nanoseconds >= until.nanoseconds) return;
            const i = shared.next.fetchAdd(1, .monotonic);
            if (i >= inputs.count) return;
            worker.since.store(seconds(io), .monotonic);
            worker.number.store(i, .monotonic);
            inputs.one(i) catch |err| {
                std.debug.print("input {d}: {t}\n", .{ i, err });
                shared.failed.store(true, .monotonic);
                return;
            };
        }
    }

    fn one(inputs: Inputs, i: u64) !void {
        const gpa = std.heap.smp_allocator;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const edits = inputs.corpus.edits.items;
        if (i < edits.len) {
            doing = .{ .edit = i };
            return check(gpa, try inputs.corpus.edited(arena_state.allocator(), edits[@intCast(i)]));
        }
        const number = inputs.from + (i - edits.len);
        doing = .{ .input = number };
        try check(gpa, try inputs.corpus.input(arena_state.allocator(), number));
    }

    fn seconds(io: Io) i64 {
        return Io.Clock.awake.now(io).toSeconds();
    }

    /// Ends the program when a thread has been on one input for long.
    fn watchFor(io: Io, shared: *Shared) void {
        while (true) {
            io.sleep(.fromSeconds(1), .awake) catch return;
            for (shared.workers) |*worker| {
                const number = worker.number.load(.monotonic);
                if (number == idle or seconds(io) - worker.since.load(.monotonic) < hang_seconds) continue;
                std.debug.print("zigvet has been on input {d} for {d} s\n", .{ number, hang_seconds });
                std.process.exit(1);
            }
        }
    }
};

// ---- Shapes: a function's statements, over and over.

/// A function of a case whose statements can be repeated.
const Shape = struct {
    case: *const Case,
    /// The function's name.
    name: []const u8,
    /// The case up to the function's first statement, the statements but a
    /// `return` that ends them, and what is left of the file.
    before: []const u8,
    statements: []const Piece,
    after: []const u8,

    /// Whether each time over is a block of its own.
    const Form = enum { flat, blocks };

    /// The case with the statements written `count` times over. What they
    /// declare has another name each time.
    fn written(shape: Shape, arena: Allocator, form: Form, count: usize) Allocator.Error![:0]const u8 {
        var declared: std.StringHashMapUnmanaged(void) = .empty;
        for (shape.statements[0..shape.statements.len -| 1], shape.statements[1..]) |token, next| {
            const declares = token.tag == .keyword_const or token.tag == .keyword_var;
            if (declares and next.tag == .identifier) try declared.put(arena, nameOf(next), {});
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, shape.before);
        for (0..count) |time| {
            if (form == .blocks) try out.appendSlice(arena, " if (more()) { ");
            for (shape.statements, 0..) |token, i| {
                const named = token.tag == .identifier and (i == 0 or shape.statements[i - 1].tag != .period) and declared.contains(nameOf(token));
                if (named) {
                    try out.print(arena, "{s}_{d}{s}", .{ nameOf(token), time, token.text[nameOf(token).len..] });
                } else try out.appendSlice(arena, token.text);
            }
            if (form == .blocks) try out.appendSlice(arena, " }");
        }
        try out.appendSlice(arena, shape.after);
        return arena.dupeSentinel(u8, out.items, 0);
    }

    /// How often its statements are written to be as long as `length`.
    fn times(shape: Shape) usize {
        var once: usize = 0;
        for (shape.statements) |token| once += token.text.len;
        return @max(4, length / once);
    }

    fn nameOf(token: Piece) []const u8 {
        return std.mem.trimEnd(u8, token.text, " \n");
    }

    fn all(arena: Allocator, corpus: *const Corpus) Allocator.Error![]const Shape {
        var shapes_found: std.ArrayList(Shape) = .empty;
        for (corpus.cases) |*case| {
            const tree = try Ast.parse(arena, case.source, .{});
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                if (tree.nodeTag(node) != .fn_decl) continue;
                try shapes_found.append(arena, try of(arena, case, &tree, node) orelse continue);
            }
        }
        return shapes_found.items;
    }

    fn of(arena: Allocator, case: *const Case, tree: *const Ast, fn_decl: Ast.Node.Index) Allocator.Error!?Shape {
        const proto, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [2]Ast.Node.Index = undefined;
        const all_statements = tree.blockStatements(&buffer, body) orelse return null;
        if (all_statements.len == 0) return null;
        const last = all_statements[all_statements.len - 1];
        const statements = if (tree.nodeTag(last) == .@"return") all_statements[0 .. all_statements.len - 1] else all_statements;
        if (statements.len == 0) return null;
        const start = tree.tokenStart(tree.firstToken(statements[0]));
        const end_token = if (statements.len < all_statements.len) tree.firstToken(last) else tree.lastToken(body);
        const end = tree.tokenStart(end_token);
        const text = try arena.dupeSentinel(u8, case.source[start..end], 0);
        return .{
            .case = case,
            .name = tree.tokenSlice(tree.nodeMainToken(proto) + 1),
            .before = case.source[0..start],
            .statements = try Corpus.piecesOf(arena, text),
            .after = case.source[end..],
        };
    }
};

/// How long the statements of a shape are, all their times together, in
/// bytes: at first, and then four times that.
const length = 12 << 10;

/// How many times longer four times the statements may take: 4 is a walk
/// over the function, 16 one over it again for each statement.
const most_growth = 12;

/// Whether the time of each shape grows with its length: of the longest
/// function of each case, or of every function, flat and in blocks.
fn shapes(gpa: Allocator, io: Io, corpus: *const Corpus, which: enum { longest, all }) !bool {
    // Windows counts a thread's time in steps longer than a shape takes.
    // How the time grows is the same on every system.
    if (@import("builtin").target.os.tag == .windows) return true;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const every = try Shape.all(arena_state.allocator(), corpus);
    const all = if (which == .all) every else try longest(arena_state.allocator(), every);
    const forms: []const Shape.Form = if (which == .all) &.{ .flat, .blocks } else &.{.flat};
    var next: std.atomic.Value(usize) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);
    var group: Io.Group = .init;
    for (0..@min(8, std.Thread.getCpuCount() catch 1)) |_| group.async(io, growths, .{ io, all, forms, &next, &failed });
    try group.await(io);
    return !failed.load(.monotonic);
}

/// The longest of each case's.
fn longest(arena: Allocator, all: []const Shape) Allocator.Error![]const Shape {
    var kept: std.ArrayList(Shape) = .empty;
    for (all) |shape| {
        const last = if (kept.items.len > 0) &kept.items[kept.items.len - 1] else null;
        if (last != null and last.?.case == shape.case) {
            if (shape.statements.len > last.?.statements.len) last.?.* = shape;
        } else try kept.append(arena, shape);
    }
    return kept.items;
}

fn growths(io: Io, all: []const Shape, forms: []const Shape.Form, next: *std.atomic.Value(usize), failed: *std.atomic.Value(bool)) void {
    defer doing = .nothing;
    while (true) {
        const i = next.fetchAdd(1, .monotonic);
        if (i >= forms.len * all.len) return;
        const shape = all[i / forms.len];
        doing = .{ .shape = shape.name };
        const ok = grows(io, shape, forms[i % forms.len]) catch |err| ok: {
            std.debug.print("{s}: {s}: {t}\n", .{ shape.case.path, shape.name, err });
            break :ok false;
        };
        if (!ok) failed.store(true, .monotonic);
    }
}

/// Whether four times the statements of `shape` take no more than
/// `most_growth` times as long: the least each length takes, since what
/// else runs on the machine only adds to it.
fn grows(io: Io, shape: Shape, form: Shape.Form) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const times = shape.times();
    const short = try shape.written(arena, form, times);
    const long = try shape.written(arena, form, 4 * times);
    var least: [2]f64 = @splat(std.math.inf(f64));
    for (0..5) |_| {
        least[0] = @min(least[0], try cost(io, short));
        least[1] = @min(least[1], try cost(io, long));
        if (least[1] <= most_growth * least[0]) return true;
    }
    std.debug.print("{s}: {s}: its statements {d} times over take {d:.1} ms, and {d} times over {d:.1} ms, {d:.1} times as long: something reads the function again for each. " ++
        "`zig build fuzz -- shape {s} {s} {t}` prints it\n", .{ shape.case.path, shape.name, times, least[0], 4 * times, least[1], least[1] / least[0], shape.case.path, shape.name, form });
    return false;
}

/// The CPU time a run on `source` takes, in milliseconds.
fn cost(io: Io, source: [:0]const u8) !f64 {
    const start = Io.Clock.cpu_thread.now(io);
    try check(std.heap.smp_allocator, .{ .case = source, .caller = "" });
    return @as(f64, @floatFromInt(start.durationTo(Io.Clock.cpu_thread.now(io)).nanoseconds)) / 1e6;
}

//! Rule three, cancel: in a task's loop, an Io call whose error is dropped
//! with `catch {}` or `catch continue`, which swallows error.Canceled.
//!
//! `std.Io` delivers a cancelation request once: the next cancelation point
//! returns error.Canceled, and later ones succeed (`Io.recancel` re-arms it).
//! A `catch {}` around one in a task's loop takes that error and drops it,
//! so the task runs on, and whoever called `cancel` on it waits for good. It
//! compiles clean in every build mode, and nothing at run time says why.
//!
//! The same `catch {}` in code nothing cancels is harmless, and that is most
//! of it: a first version that looked everywhere made 94 reports over the
//! 0.17.0 lib directory and seven app repos, nearly all in search, cleanup
//! and test loops. What the syntax can see is where a task starts: a
//! function handed to `async` or `concurrent` (`io.concurrent(worker, ...)`,
//! `group.async(io, handle, ...)`). So only such a function, or one it calls
//! directly, in the same file, is looked in, and only its loops: the one
//! its path leads to (`Server.run`), and none where two have its name and
//! nothing tells which (#482). That made
//! two reports over the same code: a real bug, and a test task nothing
//! cancels.
//!
//! A wait is the exception (#427): dropped in a loop, it is reported in any
//! function that is given its Io, a parameter named `io`, task or not.
//! Such a function waits in its caller's task, which another file may
//! start, and its loop goes round again with the cancel spent whoever runs
//! it: a retry that backs off with a sleep, a teardown that polls a
//! counter, a gate that waits on a condition for a turn. A function with
//! an Io of its own (a thread's `self.io`, a test's `std.testing.io`) is
//! left as before: in any function, the same reading made 42 more reports
//! over the corpus, test helpers' polls and threads' loops that nothing is
//! seen to cancel.
//!
//! An Io call is known by name: one passed `io` or a field named `io`
//! (`self.io`), or called on one (`io.sleep(...)`). The Io may ride inside
//! an argument (#426): a struct literal's field (`.{ .io = io }`), or what
//! a helper given one returns (`options(io, host)`). Or by what it is
//! declared to return: a function of the file's own whose error set, as
//! written, names error.Canceled (`InitError!Client` with
//! `const InitError = error{...} || Io.Cancelable;`). Or by its receiver's
//! type: a method of std.http.Client that uses the `io` the client holds
//! (`fetch`, `request`, the `connect...` ones and `initDefaultProxies`),
//! on a value the file declares as a `std.http.Client` or a pointer to
//! one, by that name or one the file gives it (#304). The call is passed
//! no `io`.
//!
//! Not reported: `cancel` and `await`, which drop the task's own result
//! rather than the caller's cancelation; anything in a `defer` or
//! `errdefer`, where the function is leaving anyway, or in a loop with a
//! `return` next, no loop or Io call on the way to it (#501); and handlers that use
//! the error or leave (`catch return`, `catch null`), which only the caller
//! can judge. Where the syntax does not show whether the callee's error set
//! holds error.Canceled, the hint says how to tell.
//!
//! A function a task calls inside one of its loops is where a handler that
//! leaves can drop it too: `catch |err| { if (err == error.Canceled) return;
//! ... }`, or a `switch (err)` prong `error.Canceled => return` or `=> {}`.
//! Leaving that function returns to the task's loop, which goes on with the
//! cancel spent, and naming the error shows the call can return it. So does
//! an Io call's `catch {}` there (#305), as the task's own loop's would;
//! one in a loop of the function's own is reported as a task's is. Not
//! reported: a handler that calls `recancel`, returns a value, which the
//! loop may read (`while (tick())`), or hands the error on
//! (`error.Canceled => |e| return e`); and the same handler in the task's
//! own function, where returning ends the task.
//!
//! And in any function, a wait whose every error is returned as another
//! (#238):
//!
//!     io.sleep(.fromSeconds(5), .awake) catch return error.Timeout;
//!
//! error.Canceled is the one error `sleep` has, so a canceled task says it
//! timed out, and a caller that would stop on error.Canceled retries. A
//! wait is an Io call named `sleep`, `wait`, `waitTimeout`, `lock`,
//! `lockShared`, `checkCancel`, `futexWait` or `futexWaitTimeout`: std.Io's
//! are declared to return error.Canceled alone, or it and a timeout. The
//! handler is `return error.X`, by itself, as the last statement of a
//! block, or as the `else` of a `switch` on the error caught; or, when the
//! catch is itself returned, `error.X` alone (`return f(io) catch |err|
//! switch (err) { ..., else => error.X };`). Not reported: `X` of
//! `Canceled`, and a handler that names error.Canceled or calls `recancel`.
//!
//! Any other Io call (a read, an open, a rescan) has many errors, and its
//! `catch return error.X` is everywhere, std's own code included, in code
//! nothing cancels: 196 more reports over the corpus. It is reported only
//! in a function whose error set is written out (#271), `error{
//! OutOfMemory, Bad }![]u8`, a name the file declares as one (`const Error
//! = error{...};`) or a merge of such: the signature says which errors it
//! has. Without error.Canceled it promises the caller no cancel, and with
//! it (#524) it promises one, so either way a cancel that comes back as
//! something else is lost on the caller. Most functions that name it let
//! it through elsewhere, and miss it at the one call.
//! Not reported: an inferred set (`!T`), or one from elsewhere, alone or
//! in a merge (`||`) no other part of which names error.Canceled, as it
//! may hold it; a test; and `concurrent`, which fails only for want of a
//! thread. The set comes from the syntax, the call's from its name.
//!
//! Nor is any call, a wait's or another's, dropped, renamed or answered,
//! that goes to a function whose error set is written out without
//! error.Canceled (`fn connect(io: Io) ConnectError!u32`, #295): no cancel
//! comes back through it, and the hint would not compile. The function and
//! the set may each be in another file checked in the same run (#563),
//! which `errors.Elsewhere` reads; one in a file imported by path that was
//! not given cannot be read, and the call is left alone. Of a function in a
//! module nothing is known, and the call is reported, unless its handler
//! has a `switch` on the error with no `else` and no error.Canceled: that
//! compiles only where the set has none.
//!
//! A handler calls `recancel` when it calls it itself or calls a function
//! of the file's own whose body does, one call deep (#313): a helper every
//! handler in a file shares, `keepCancel(io, err)`. And it lets the cancel
//! through when it hands the error to a function of the file's own under
//! `try`, before the value it returns for the others, and that function
//! returns a cancel (#536): `try skipOrFail(err); return null;`.
//!
//! And in any function, a wait whose handler returns a value in its place
//! (#284), a handler of the same shapes:
//!
//!     l.mutex.lock(io) catch return false;
//!
//! The caller is answered as though the wait had finished ("not held", for
//! a lock that is), and the cancel is spent: a task that calls this in its
//! loop runs on past it, and whoever canceled it waits for the loop to end
//! by itself. The value is one written out: `true`, `false`, `null`, a
//! number, a character, a string or an enum tag. Not reported: a value
//! computed (`catch return s.fail(...)` is mostly an error under another
//! name); a handler that names error.Canceled or calls `recancel`; and a
//! function passed by name to a call (`io.concurrent(poll, ...)`,
//! `fx.spawn(poll, ...)`), whose result is how a task answers its cancel,
//! or a callback's caller's to read. It is the function that is passed,
//! and not another of its name, or a field (#534).
//!
//! Any other Io call so answered (#428) is reported under the same set
//! written out as one renamed (#271): `exists` answers "no such key" to a
//! canceled task, from a signature that says which errors it has. In a
//! function with no error set, or an inferred
//! one, it is left alone: read there too, it made 186 reports over the
//! corpus, 110 of them from a function with no error set at all, the
//! `exists(path) bool` of build scripts and tools that nothing cancels.
//!
//! The `else |err|` of an `if` on the call is a catch by another
//! spelling, and is read as one for a rename and for an answer (#428).
//!
//! Nor a `null` that every call of the function ends a task on (#287): a
//! queue's `next` whose null means "canceled", called only by tasks, as
//!
//!     while (q.next()) |item| { ... }
//!
//! with nothing after the loop but a `return`, or as `q.next() orelse
//! return`, or `orelse break` out of such a loop. The null is how the
//! cancel reaches the task, and the task returns on it. Its calls are known
//! only for a function neither `pub` nor `export`, whose name the file uses
//! for nothing else; and a task that waits in a `defer`, or in the value it
//! returns, would wait with the cancel spent, so it does not count.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const errors = @import("errors.zig");
const expect = @import("expect.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const unrun = @import("unrun.zig");
const Types = types.Types;

/// Appends a finding for every Io call whose error is dropped in a task's
/// loop. Everything is allocated with `arena`. `across` holds what the
/// other files checked declare.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding), across: ?errors.Elsewhere) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t, .across = across };

    // Where tasks start: every function handed to `async` or `concurrent`.
    var started: std.ArrayList(Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (startsTask(tree, call.ast.fn_expr)) try started.appendSlice(arena, call.ast.params);
    }
    try rule.mapped();
    try rule.waitsDropped();
    if (started.items.len == 0) return;

    // The file's functions by name, and the ones a task runs: a task's own,
    // and what it calls directly.
    try rule.nameFunctions();
    var tasks: std.array_hash_map.Auto(Node.Index, void) = .empty;
    for (started.items) |param| if (rule.functionOf(param)) |task| try tasks.put(arena, task, {});
    var run: std.array_hash_map.Auto(Node.Index, void) = .empty;
    for (tasks.keys()) |task| {
        try run.put(arena, task, {});
        var called: std.ArrayList(Node.Index) = .empty;
        try rule.calls(tree.nodeData(task).node_and_node[1], &called);
        for (called.items) |callee| try run.put(arena, callee, {});
    }
    for (run.keys()) |function| try rule.walk(tree.nodeData(function).node_and_node[1], false, false);

    // What a task calls inside one of its loops, and the first task found
    // to: a handler there that leaves on error.Canceled, or drops it with
    // `catch {}`, lets the loop go on.
    var looped: std.array_hash_map.Auto(Node.Index, Node.Index) = .empty;
    for (tasks.keys()) |task| {
        var called: std.ArrayList(Node.Index) = .empty;
        try rule.loopCalls(tree.nodeData(task).node_and_node[1], false, &called);
        for (called.items) |callee| {
            if (tasks.contains(callee)) continue;
            const gop = try looped.getOrPut(arena, callee);
            if (!gop.found_existing) gop.value_ptr.* = task;
        }
    }
    for (looped.keys(), looped.values()) |callee, task| {
        try rule.spent(tree.nodeData(callee).node_and_node[1], .{ .callee = types.fnName(tree, callee), .task = types.fnName(tree, task) });
    }
}

/// Whether `fn_expr` is an Io's `async` or `concurrent`, which runs what it
/// is handed as a task.
fn startsTask(tree: *const Ast, fn_expr: Node.Index) bool {
    if (tree.nodeTag(fn_expr) != .field_access) return false;
    return syntax.lastNameIs(tree, fn_expr, "async") or syntax.lastNameIs(tree, fn_expr, "concurrent");
}

fn isLoop(tag: Node.Tag) bool {
    return switch (tag) {
        .while_simple, .while_cont, .@"while", .for_simple, .@"for" => true,
        else => false,
    };
}

/// What the file's uses of its functions show of each: by the function,
/// or by its name for a path that does not show whose it is.
const Uses = struct {
    functions: std.AutoHashMapUnmanaged(Node.Index, bool) = .empty,
    names: std.StringHashMapUnmanaged(bool) = .empty,

    /// Adds `use`, a name or a path that may be a function's, and whether
    /// it is so. A name alone is a function's only when one around it is
    /// declared by it, and else a local's, of whatever value.
    fn add(u: *Uses, arena: Allocator, t: Types, use: Node.Index, so: bool) Allocator.Error!void {
        const all = if (t.callee(use)) |found|
            (try u.functions.getOrPutValue(arena, found[0], true)).value_ptr
        else if (t.tree.nodeTag(use) == .field_access)
            (try u.names.getOrPutValue(arena, syntax.lastName(t.tree, use).?, true)).value_ptr
        else
            return;
        all.* = all.* and so;
    }

    /// Whether `function` is used, and so in every use that may be of it.
    fn of(u: Uses, tree: *const Ast, function: Node.Index) bool {
        const itself = u.functions.get(function);
        const named = u.names.get(types.fnName(tree, function));
        return (itself orelse true) and (named orelse true) and (itself != null or named != null);
    }
};

/// What of `argument`, one of a call's, may name a function: itself, or
/// what the `const` it names is given (`const poll = Worker.poll;`). Null
/// for a value, or a field of one: `stat.size` is no function named `size`.
fn asFunction(t: Types, argument: Node.Index) ?Node.Index {
    const tree = t.tree;
    var at = argument;
    for (0..8) |_| switch (tree.nodeTag(at)) {
        .identifier => {
            if (t.callee(at) != null) return at;
            at = t.constInit(at) orelse return null;
        },
        .field_access => return if (isValue(t, tree.nodeData(at).node_and_token[0])) null else at,
        else => return null,
    };
    return null;
}

/// Whether `node`, which a name is reached through, is a value, and not a
/// type or a namespace, as the file shows it: it starts at a name the file
/// writes a type for, a `var`, or a local that a `try`, a `catch` or an
/// `orelse` gives.
fn isValue(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    var root = node;
    while (tree.nodeTag(root) == .field_access) root = tree.nodeData(root).node_and_token[0];
    if (tree.nodeTag(root) != .identifier) return false;
    if (t.typeOf(root, 0)) |of| return !syntax.isName(tree, of, "type");
    const decl = t.localDecl(root, tree.tokenSlice(tree.nodeMainToken(root))) orelse return false;
    if (tree.tokenTag(decl.ast.mut_token) == .keyword_var) return true;
    return switch (tree.nodeTag(decl.ast.init_node.unwrap() orelse return true)) {
        .@"try", .@"catch", .@"orelse" => true,
        else => false,
    };
}

/// The waits of std.Io, by name: each is declared to return error.Canceled
/// alone, or it and a timeout.
const waits = [_][]const u8{ "sleep", "wait", "waitTimeout", "lock", "lockShared", "checkCancel", "futexWait", "futexWaitTimeout" };

/// std.http.Client's methods that use the `io` the client holds, to
/// connect or to lock its pool: each error set has error.Canceled (Zig
/// 0.17.1).
const client_calls: std.StaticStringMap(void) = .initComptime(.{
    .{"fetch"},             .{"request"},     .{"connect"},        .{"connectTcp"},
    .{"connectTcpOptions"}, .{"connectUnix"}, .{"connectProxied"}, .{"initDefaultProxies"},
});

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    /// The file's types, for the calls that need them: `fileTypes`.
    types: Types,
    /// For a function another file declares: `cannotCancel`.
    across: ?errors.Elsewhere,
    /// The file's functions by name: null for a name more than one has.
    functions: std.StringHashMapUnmanaged(?Node.Index) = .empty,
    /// Whether the file writes `Cancel` anywhere: `returnsCanceled`.
    writes_cancel: ?bool = null,
    /// Each catch `waitsDropped` reported, which a task's walk may come to
    /// again and is to report once.
    waited: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
    /// The functions handed to a call: `isHanded`. Null until it is asked.
    handed: ?Uses = null,
    /// Which end a task on a null wherever they are used: `endsTasks`. Null
    /// until it is asked.
    ending: ?Uses = null,
    /// By a parameter's name, whether its function returns a cancel handed
    /// to it as that one: `passesUp`.
    passing: std.AutoHashMapUnmanaged(Ast.TokenIndex, bool) = .empty,
    /// By a task's body, whether it waits in a `defer`: `defersWait`.
    deferring: std.AutoHashMapUnmanaged(Node.Index, bool) = .empty,

    /// Reports every wait whose error is dropped in a loop, with
    /// `catch {}` or `catch continue`, in a function that is given its Io,
    /// a parameter named `io` (#427). Such a function waits in its
    /// caller's task, which another file may start, and the loop goes
    /// round again with the cancel spent whoever runs it. A function that
    /// takes no Io has one of its own (a thread's, a test's
    /// `std.testing.io`), which the syntax shows nothing to cancel. Not in
    /// a `defer`, where the function is leaving, and not in a test.
    fn waitsDropped(r: *Rule) Allocator.Error!void {
        const tree = r.tree;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .@"catch" or !drops(tree, node)) continue;
            const callee = try r.ioCall(tree.nodeData(node).node_and_node[0]) orelse continue;
            if (!isWait(syntax.lastName(tree, callee) orelse "")) continue;
            const function = loopedIn(r.types, node) orelse continue;
            if (!takesIo(tree, function)) continue;
            if (try r.returnsNext(node)) continue;
            try r.dropped(node, null);
            try r.waited.put(r.arena, node, {});
        }
    }

    /// Reports every Io call whose handler returns another error in place
    /// of whatever the call returned: a wait in any function, and any other
    /// Io call in a function whose error set is written out (`Promise`,
    /// #271, #524). And one whose handler returns a value in its
    /// place, in a function no call is handed (`isHanded`): a wait (#284),
    /// and any other Io call under the same written-out set (#428). The
    /// handler is a `catch`'s, or the `else |err|` branch of an `if` on the
    /// call. A `defer` cannot return, so none of these is in one.
    fn mapped(r: *Rule) Allocator.Error!void {
        const tree = r.tree;
        const returned = try returnedCatches(r.arena, tree);
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const taken = Taken.of(tree, node) orelse continue;
            const handler = taken.handler;
            const callee = try r.ioCall(taken.call) orelse continue;
            // A callee with no name (`steps[0](io)`, `pick()(io)`) is no wait.
            const name = syntax.lastName(tree, callee) orelse "";
            const wait = isWait(name);
            // `concurrent` fails only for want of a thread.
            if (!wait and std.mem.eql(u8, name, "concurrent")) continue;
            const instead = returnedFor(tree, handler, taken.capture, returned.contains(node)) orelse continue;
            if (namesCanceled(r.types, handler)) continue;
            if (try r.rearmsThrough(handler)) continue;
            if (try r.passesUp(taken, instead)) continue;
            if (try r.cannotCancel(callee)) continue;
            if (namesEveryError(r.types, taken)) continue;
            if (tree.nodeTag(instead) == .error_value) {
                try r.renamed(taken, callee, wait, tree.getNodeSource(instead));
            } else if (isAnswer(tree, instead)) {
                try r.answered(taken, callee, wait, tree.getNodeSource(instead));
            }
        }
    }

    /// Whether `node` calls a function of the file's own whose body calls
    /// `recancel` (#313): a helper every handler in a file shares, as
    /// `keepCancel(io, err)` with `if (err == error.Canceled)
    /// io.recancel();` in it, arms the cancel again as the call written in
    /// the handler does. One call deep.
    fn rearmsThrough(r: *Rule, node: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |call| {
            if (r.types.callee(call.ast.fn_expr)) |found| {
                const fn_decl, _ = found;
                if (r.types.mentions(tree.nodeData(fn_decl).node_and_node[1], "recancel")) return true;
            }
        }
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| if (try r.rearmsThrough(child)) return true;
        return false;
    }

    /// Whether the handler of `taken`, before it returns `instead`, hands
    /// the error caught to a function of the file that returns a cancel,
    /// under `try`, so that `instead` is for the other errors (#536):
    /// `try skipOrFail(err); return null;`.
    fn passesUp(r: *Rule, taken: Taken, instead: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const t = r.types;
        var earlier = paths.before(t, instead, taken.handler);
        while (earlier.next()) |statement| {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, triedFirst(tree, statement) orelse continue) orelse continue;
            const function, const receiver = t.callee(call.ast.fn_expr) orelse continue;
            for (call.ast.params, receiver..) |param, index| {
                if (paths.caughtBy(t, param) != taken.node) continue;
                const helper: Helper = .{ .t = t, .param = types.paramName(tree, function, index) orelse continue };
                const known = try r.passing.getOrPut(r.arena, helper.param);
                if (!known.found_existing) known.value_ptr.* = helper.end(tree.nodeData(function).node_and_node[1], false) == .returned;
                if (known.value_ptr.*) return true;
            }
        }
        return false;
    }

    /// What to do about the error of `callee` that the catch `node` drops:
    /// return it as the function around it can, or arm the cancel again.
    fn dropHint(r: *Rule, node: Node.Index, callee: Node.Index) Allocator.Error![]const u8 {
        const tree = r.tree;
        const fn_decl = r.types.enclosingFn(node);
        const fails = if (fn_decl) |f| types.canFail(tree, f) else true;
        const leave = if (fails) "|e| return e" else if (fn_decl != null and returnsVoid(tree, fn_decl.?)) "return" else "return ...";
        if (r.onlyCanceled(callee)) {
            if (fails) return "return error.Canceled: `try` the call, which has no other error; or call `io.recancel()` after handling it";
            return r.arena.print("return on error.Canceled, the call's only error (`catch {s}`), or call `io.recancel()` after handling it", .{leave});
        }
        return r.arena.print("if its error set holds error.Canceled, return on that (`catch |err| switch (err) {{ error.Canceled => {s}, else => {{}} }}`, or `{s}` when it has no other error), or call `io.recancel()` after handling it", .{ leave, if (fails) "try" else try r.arena.print("catch {s}", .{leave}) });
    }

    /// Whether `callee`'s error is shown to be error.Canceled alone: a wait
    /// that no other type of std's has a method of the name of, or a
    /// function of the file's own whose set is written so. A `switch` on
    /// such an error has no other prong to write (#471).
    fn onlyCanceled(r: *Rule, callee: Node.Index) bool {
        const tree = r.tree;
        const name = syntax.lastName(tree, callee) orelse return false;
        const t = r.types;
        if (t.callee(callee)) |found| {
            const set = t.aliased(errors.setOf(tree, found[0]) orelse return false);
            if (tree.nodeTag(set) == .error_set_decl) return tree.lastToken(set) - tree.firstToken(set) <= 4 and errors.holds(t, set, .canceled);
            return t.namesStd(set, &.{ "std", "Io", "Cancelable" }, 0);
        }
        for ([_][]const u8{ "sleep", "checkCancel", "futexWait", "futexWaitTimeout", "lockShared" }) |n| if (std.mem.eql(u8, name, n)) return true;
        return false;
    }

    /// Whether `callee` names a function whose error set, written out, has
    /// no error.Canceled: no cancel comes back through it to be dropped,
    /// renamed or answered for. A function of the file's own (#295), or of
    /// another file checked (#563). One of a file imported by path that is
    /// not checked cannot be read, and is taken for one that has none.
    fn cannotCancel(r: *Rule, callee: Node.Index) Allocator.Error!bool {
        const function = if (r.types.callee(callee)) |own|
            errors.Declared{ .t = r.types, .across = r.across, .node = own[0] }
        else switch (try (r.across orelse return false).function(r.arena, r.types, callee) orelse return false) {
            .declared => |declared| declared,
            .unchecked => return true,
        };
        const set = errors.setOf(function.t.tree, function.node) orelse return false;
        return errors.lacks(r.arena, function.with(set), .canceled);
    }

    /// The callee of `node` if it is an Io call: one `ioCallee` knows by
    /// name; a function of the file's own whose error set, as written,
    /// names error.Canceled, whose Io rides inside an argument, a struct
    /// literal's field or what a helper returns (#426); or a method of
    /// std.http.Client that uses the `io` the client holds, on a value the
    /// file declares as one (`client: *std.http.Client`), which is passed
    /// no `io` (#304).
    fn ioCall(r: *Rule, node: Node.Index) Allocator.Error!?Node.Index {
        const tree = r.tree;
        if (ioCallee(tree, node)) |callee| return callee;
        var made = node;
        while (tree.nodeTag(made) == .grouped_expression) made = tree.nodeData(made).node_and_token[0];
        var buffer: [1]Node.Index = undefined;
        const callee = (tree.fullCall(&buffer, made) orelse return null).ast.fn_expr;
        if (try r.returnsCanceled(callee)) return callee;
        if (tree.nodeTag(callee) != .field_access) return null;
        const receiver, const name = tree.nodeData(callee).node_and_token;
        if (!client_calls.has(tree.tokenSlice(name))) return null;
        const t = r.types;
        const written = t.typeOf(receiver, 0) orelse return null;
        return if (t.namesStd(types.pointee(tree, written) orelse written, &.{ "std", "http", "Client" }, 0)) callee else null;
    }

    /// Whether `callee` names a function of the file's own whose error set,
    /// as written, names error.Canceled (#426): the call can return it
    /// whether or not an `io` is among its arguments. Never `cancel` or
    /// `await`, as in `ioCallee`. Asked only of a file that writes
    /// `Cancel` somewhere, since most do not, and need no types made.
    fn returnsCanceled(r: *Rule, callee: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        if (r.writes_cancel == null) r.writes_cancel = std.mem.find(u8, tree.source, "Cancel") != null;
        if (!r.writes_cancel.?) return false;
        const name = syntax.lastName(tree, callee) orelse return false;
        if (std.mem.eql(u8, name, "cancel") or std.mem.eql(u8, name, "await")) return false;
        const t = r.types;
        const fn_decl, _ = t.callee(callee) orelse return false;
        return errors.holds(t, errors.setOf(tree, fn_decl) orelse return false, .canceled);
    }

    /// Reports the Io call whose error is `taken`, `callee`, whose handler
    /// returns `instead`, another error: a wait in any function, and
    /// another call in a function whose error set is written out (#271).
    fn renamed(r: *Rule, taken: Taken, callee: Node.Index, wait: bool, instead: []const u8) Allocator.Error!void {
        const tree = r.tree;
        const promise = if (r.types.enclosingFn(taken.node)) |function| try Promise.of(r.arena, r.types, function) else null;
        if (!wait and promise == null) return;
        const gains = if (promise) |set| try set.gains(r.arena) else "; the function's error set gains error.Canceled";
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(taken.at),
            .hint = try r.arena.print("let error.Canceled through as it is: {s}{s}", .{ try r.letThrough(taken, callee, wait, instead), gains }),
            .detail = .{ .cancel = .{
                .callee = tree.getNodeSource(callee),
                .handler = try r.arena.print("return {s}", .{instead}),
                .mapped = instead,
            } },
        });
    }

    /// Reports the Io call whose error is `taken`, `callee`, whose handler
    /// returns `answer` in its place. A wait in any function (#284): to
    /// the caller it reads as the wait's having finished, and the cancel
    /// is spent, so a task whose loop calls the function runs on past it.
    /// Any other Io call (#428) in a function whose error set is written
    /// out, as for one renamed (#271): `exists` answers "no such key" to a
    /// canceled task, from a signature that says which errors it has. Not
    /// in a function passed by name to a call (`isHanded`): a task's result
    /// is how it answers its cancel, and a callback's is its caller's to
    /// read.
    fn answered(r: *Rule, taken: Taken, callee: Node.Index, wait: bool, answer: []const u8) Allocator.Error!void {
        const tree = r.tree;
        const t = r.types;
        const function = t.enclosingFn(taken.node) orelse return;
        const promise = try Promise.of(r.arena, t, function);
        if (!wait and promise == null) return;
        if (try r.isHanded(function)) return;
        if (std.mem.eql(u8, answer, "null") and try r.endsTasks(function)) return;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(taken.at),
            .hint = if (types.canFail(tree, function))
                try r.arena.print("let error.Canceled through: {s}{s}; or call `io.recancel()` in the handler, before `return {s}`", .{ try r.letThrough(taken, callee, wait, answer), if (promise) |set| try set.gains(r.arena) else "", answer })
            else
                try r.arena.print("call `io.recancel()` in the handler, before `return {s}`, so the next wait returns error.Canceled; or let error.Canceled through, which the function's result needs an error set for", .{answer}),
            .detail = .{ .cancel = .{
                .callee = tree.getNodeSource(callee),
                .handler = try r.arena.print("return {s}", .{answer}),
                .answer = answer,
                .wait = wait,
            } },
        });
    }

    /// How to let the cancel of the call `callee` through and nothing else
    /// it returns, by the `catch` or `else` that has `instead` for it all.
    fn letThrough(r: *Rule, taken: Taken, callee: Node.Index, wait: bool, instead: []const u8) Allocator.Error![]const u8 {
        if (r.onlyCanceled(callee)) return "`try` the call, which has no other error";
        return r.arena.print("{s}`{s} |err| switch (err) {{ error.Canceled => |e| return e, else => return {s} }}`", .{
            if (wait) "`try` the call when that is its only error, or else " else "",
            r.tree.tokenSlice(taken.at),
            instead,
        });
    }

    /// Whether `function` is handed to a call, as a task or a callback is
    /// (`io.concurrent(poll, ...)`, `fx.spawn(poll, ...)`): the function
    /// itself, and not another thing with its name, such as a test's helper
    /// or a field (#534). Of one the file does not show, `Queue(u8).run`,
    /// any function so named may be it.
    fn isHanded(r: *Rule, function: Node.Index) Allocator.Error!bool {
        if (r.handed == null) {
            r.handed = .{};
            for (0..r.tree.nodes.len) |i| {
                var buffer: [1]Node.Index = undefined;
                const call = r.tree.fullCall(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
                for (call.ast.params) |param| {
                    try r.handed.?.add(r.arena, r.types, asFunction(r.types, param) orelse continue, true);
                }
            }
        }
        return r.handed.?.of(r.tree, function);
    }

    /// Whether every call of `function`, which answers a cancel with
    /// `null`, ends a task on that null (#287): the null is how the cancel
    /// reaches the task, and the task's return is its answer. The calls are
    /// known only for a function neither `pub` nor `export`, used for
    /// nothing but calls, and there must be one.
    fn endsTasks(r: *Rule, function: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
        if (proto.visib_token != null or proto.extern_export_inline_token != null) return false;
        if (r.ending == null) {
            try r.nameFunctions();
            r.ending = .{};
            for (0..tree.nodes.len) |i| {
                const node: Node.Index = @fromBackingInt(@intCast(i));
                if (!r.functions.contains(syntax.lastName(tree, node) orelse continue)) continue;
                try r.ending.?.add(r.arena, r.types, node, try r.endsTask(node));
            }
        }
        return r.ending.?.of(tree, function);
    }

    /// Whether `ref`, a function's name, is called in a function handed to
    /// a call (a task's own), where a null result ends it: as the condition
    /// of a `while (ref()) |x|` that ends the task, or as
    /// `ref() orelse return`, or `orelse break` out of such a loop. Not in
    /// a task that waits in a `defer`, which would wait with the cancel
    /// spent.
    fn endsTask(r: *Rule, ref: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const t = r.types;
        const call = t.parents[@backingInt(ref)].unwrap() orelse return false;
        var call_buffer: [1]Node.Index = undefined;
        if ((tree.fullCall(&call_buffer, call) orelse return false).ast.fn_expr != ref) return false;
        const task = t.enclosingFn(call) orelse return false;
        if (!try r.isHanded(task)) return false;
        const body = tree.nodeData(task).node_and_node[1];
        if (try r.defersWait(body)) return false;
        const use = t.parents[@backingInt(call)].unwrap() orelse return false;
        if (tree.fullWhile(use)) |loop| {
            return loop.ast.cond_expr == call and loop.ast.else_expr == .none and r.endsBody(body, use);
        }
        if (tree.nodeTag(use) != .@"orelse" or tree.nodeData(use).node_and_node[0] != call) return false;
        const handler = tree.nodeData(use).node_and_node[1];
        return switch (tree.nodeTag(handler)) {
            .@"return" => !r.holdsWait(handler),
            .@"break" => if (brokenLoop(t, handler)) |loop| r.endsBody(body, loop) else false,
            else => false,
        };
    }

    /// Whether `loop` is a statement of `body`, a task's, with nothing after
    /// it but a `return` that does not wait: leaving the loop ends the task.
    fn endsBody(r: *const Rule, body: Node.Index, loop: Node.Index) bool {
        var buffer: [2]Node.Index = undefined;
        const statements = r.tree.blockStatements(&buffer, body) orelse return false;
        const at = std.mem.findScalar(Node.Index, statements, loop) orelse return false;
        for (statements[at + 1 ..]) |statement| {
            if (r.tree.nodeTag(statement) != .@"return" or r.holdsWait(statement)) return false;
        }
        return true;
    }

    /// Whether `node` holds a wait, outside nested functions and types.
    fn holdsWait(r: *const Rule, node: Node.Index) bool {
        var nodes = r.types.within(node, .and_defers);
        while (nodes.next()) |n| {
            const callee = ioCallee(r.tree, n) orelse continue;
            if (isWait(syntax.lastName(r.tree, callee) orelse "")) return true;
        }
        return false;
    }

    /// Whether a `defer` in `body`, a task's, waits. Read once for each,
    /// however many calls there are in it.
    fn defersWait(r: *Rule, body: Node.Index) Allocator.Error!bool {
        const known = try r.deferring.getOrPut(r.arena, body);
        if (known.found_existing) return known.value_ptr.*;
        known.value_ptr.* = false;
        var nodes = r.types.within(body, .and_defers);
        while (nodes.next()) |n| {
            if (r.tree.nodeTag(n) == .@"defer" and r.holdsWait(n)) known.value_ptr.* = true;
        }
        return known.value_ptr.*;
    }

    /// Reports what `node` drops in a loop and outside a `defer`. Nested
    /// functions and types are not the task's code.
    fn walk(r: *Rule, node: Node.Index, deferred: bool, looping: bool) Allocator.Error!void {
        const tree = r.tree;
        if (children.isNested(tree.nodeTag(node))) return;
        const in_defer = deferred or switch (tree.nodeTag(node)) {
            .@"defer", .@"errdefer" => true,
            else => false,
        };
        const in_loop = looping or isLoop(tree.nodeTag(node));
        if (tree.nodeTag(node) == .@"catch" and in_loop and !in_defer) {
            if (!try r.returnsNext(node)) try r.dropped(node, null);
        }
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| try r.walk(child, in_defer, in_loop);
    }

    /// Appends every function of the file `node` calls inside a loop.
    fn loopCalls(r: *Rule, node: Node.Index, looping: bool, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        const tree = r.tree;
        if (children.isNested(tree.nodeTag(node))) return;
        const in_loop = looping or isLoop(tree.nodeTag(node));
        var buffer: [1]Node.Index = undefined;
        if (in_loop) if (tree.fullCall(&buffer, node)) |call| {
            if (r.functionOf(call.ast.fn_expr)) |callee| try out.append(r.arena, callee);
        };
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| try r.loopCalls(child, in_loop, out);
    }

    /// Where `spent` looks: in `callee`, which the loop in `task` calls,
    /// and whether in a `defer` or a loop of its own there.
    const Spent = struct {
        callee: []const u8,
        task: []const u8,
        deferred: bool = false,
        looping: bool = false,

        fn hint(s: Spent, arena: Allocator) Allocator.Error![]const u8 {
            return arena.print("{s} returns to the loop in {s}, which goes on with the cancel spent; return error.Canceled from {s} and `try` it in the loop, or call `io.recancel()`", .{ s.callee, s.task, s.callee });
        }
    };

    /// Reports, in `node`, of `at.callee`, which the loop in `at.task`
    /// calls, each handler that names error.Canceled and leaves without
    /// it, and each Io call's `catch {}` (#305), outside a `defer`. One in
    /// a loop of its own is `walk`'s, as a task's is.
    fn spent(r: *Rule, node: Node.Index, at: Spent) Allocator.Error!void {
        const tree = r.tree;
        if (children.isNested(tree.nodeTag(node))) return;
        var inner = at;
        inner.deferred = at.deferred or switch (tree.nodeTag(node)) {
            .@"defer", .@"errdefer" => true,
            else => false,
        };
        inner.looping = at.looping or isLoop(tree.nodeTag(node));
        if (tree.nodeTag(node) == .@"catch" and !inner.deferred) {
            if (leavesOnCanceled(tree, node)) |leaves| {
                if (!try r.rearmsThrough(tree.nodeData(node).node_and_node[1])) try r.left(node, leaves, try at.hint(r.arena));
            } else if (!inner.looping) {
                try r.dropped(node, try at.hint(r.arena));
            }
        }
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| try r.spent(child, inner);
    }

    /// Reports the handler of the catch `node` that names error.Canceled
    /// and leaves without it at `leaves`, with `advice` as its hint.
    fn left(r: *Rule, node: Node.Index, leaves: Node.Index, advice: []const u8) Allocator.Error!void {
        const tree = r.tree;
        var lhs = tree.nodeData(node).node_and_node[0];
        while (tree.nodeTag(lhs) == .grouped_expression) lhs = tree.nodeData(lhs).node_and_token[0];
        var buffer: [1]Node.Index = undefined;
        const call = if (tree.fullCall(&buffer, lhs)) |c| c.ast.fn_expr else lhs;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(leaves)),
            .hint = advice,
            .detail = .{ .cancel = .{
                .callee = tree.getNodeSource(call),
                .handler = try handlerText(r.arena, tree, leaves),
            } },
        });
    }

    /// Notes the file's functions by name.
    fn nameFunctions(r: *Rule) Allocator.Error!void {
        const tree = r.tree;
        if (r.functions.count() > 0) return;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .fn_decl) continue;
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const named = try r.functions.getOrPut(r.arena, types.fnName(tree, node));
            named.value_ptr.* = if (named.found_existing) null else node;
        }
    }

    /// The function of the file `node` names: by its path, as a call of it
    /// is (`Server.run`), or by its last name when that is one function's
    /// alone. With two of a name and no telling which, neither (#482).
    fn functionOf(r: *Rule, node: Node.Index) ?Node.Index {
        if (r.types.callee(node)) |found| return found[0];
        return r.functions.get(syntax.lastName(r.tree, node) orelse return null) orelse null;
    }

    /// Appends every function of the file `node` calls.
    fn calls(r: *Rule, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |call| {
            if (r.functionOf(call.ast.fn_expr)) |callee| try out.append(r.arena, callee);
        }
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| try r.calls(child, out);
    }

    /// Whether the function returns next once `node`, a catch in it, has
    /// dropped its error: the statements that follow, out through the
    /// blocks around it, come to a `return` with nothing on the way that
    /// `goesOn`. The cancel is lost and its task ends all the same (#501).
    fn returnsNext(r: *Rule, node: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        if (tree.nodeTag(tree.nodeData(node).node_and_node[1]) == .@"continue") return false;
        var child = node;
        while (r.types.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            if (isLoop(tree.nodeTag(parent)) or tree.nodeTag(parent) == .fn_decl) return false;
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, parent) orelse continue;
            const at = std.mem.findScalar(Node.Index, statements, child) orelse continue;
            for (statements[at + 1 ..]) |next| {
                if (tree.nodeTag(next) == .@"return") return true;
                if (try r.goesOn(next)) return false;
            }
        }
        return false;
    }

    /// Whether `statement` holds an Io call, a loop, or a `continue` or a
    /// `break`, which lead back to one or past the `return`.
    fn goesOn(r: *Rule, statement: Node.Index) Allocator.Error!bool {
        var nodes = r.types.within(statement, .and_defers);
        while (nodes.next()) |node| {
            const tag = r.tree.nodeTag(node);
            if (isLoop(tag) or tag == .@"continue" or tag == .@"break") return true;
            if (try r.ioCall(node) != null) return true;
        }
        return false;
    }

    /// Reports `lhs catch rhs` when `rhs` drops the error and `lhs` is an
    /// Io call, with `advice` as its hint.
    fn dropped(r: *Rule, node: Node.Index, advice: ?[]const u8) Allocator.Error!void {
        const tree = r.tree;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const catch_token = tree.nodeMainToken(node);
        if (!drops(tree, node) or r.waited.contains(node)) return;
        const callee = try r.ioCall(lhs) orelse return;
        if (try r.cannotCancel(callee)) return;
        const last = tree.lastToken(rhs);
        const end = tree.tokenStart(last) + tree.tokenSlice(last).len;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(catch_token),
            .hint = advice orelse try r.dropHint(node, callee),
            .detail = .{ .cancel = .{
                .callee = tree.getNodeSource(callee),
                .handler = tree.source[tree.tokenStart(catch_token)..end],
            } },
        });
    }
};

/// An error taken from a call and handled: `call catch handler`, or
/// `if (call) ... else |err| handler` (#428), a catch by another spelling.
const Taken = struct {
    /// The `catch`, or the `if`.
    node: Node.Index,
    /// The `catch` or the `else`, where the report is.
    at: Ast.TokenIndex,
    call: Node.Index,
    handler: Node.Index,
    /// The name the error is given, if it is given one.
    capture: ?[]const u8,

    fn of(tree: *const Ast, node: Node.Index) ?Taken {
        if (tree.nodeTag(node) == .@"catch") {
            const call, const handler = tree.nodeData(node).node_and_node;
            const at = tree.nodeMainToken(node);
            const capture = if (tree.tokenTag(at + 1) == .pipe) tree.tokenSlice(at + 2) else null;
            return .{ .node = node, .at = at, .call = call, .handler = handler, .capture = capture };
        }
        const full = tree.fullIf(node) orelse return null;
        const name = tree.tokenSlice(full.error_token orelse return null);
        return .{
            .node = node,
            .at = full.else_token,
            .call = full.ast.cond_expr,
            .handler = full.ast.else_expr.unwrap().?,
            .capture = if (std.mem.eql(u8, name, "_")) null else name,
        };
    }
};

/// Whether the handler of `taken`, which does not name error.Canceled, has a
/// `switch` on the error caught with no `else` (#563). It compiles only where
/// its prongs name every error the call can return, so a cancel is none of
/// them, whatever file or module declares the call.
fn namesEveryError(t: Types, taken: Taken) bool {
    const tree = t.tree;
    const capture = taken.capture orelse return false;
    var nodes = t.within(taken.handler, .and_defers);
    while (nodes.next()) |node| {
        const full = tree.fullSwitch(node) orelse continue;
        if (!syntax.isName(tree, full.ast.condition, capture)) continue;
        const has_else = for (full.ast.cases) |case| {
            if (tree.fullSwitchCase(case).?.ast.values.len == 0) break true;
        } else false;
        if (!has_else) return true;
    }
    return false;
}

/// What `statement` tries whatever else it does: `f(err)` of
/// `try f(err);`, `_ = try f(err);`, `const skip = try f(err);` and
/// `if (try f(err)) ...`.
fn triedFirst(tree: *const Ast, statement: Node.Index) ?Node.Index {
    const value = if (tree.nodeTag(statement) == .assign)
        tree.nodeData(statement).node_and_node[1]
    else if (tree.fullVarDecl(statement)) |decl|
        decl.ast.init_node.unwrap() orelse return null
    else if (tree.fullIf(statement)) |full|
        full.ast.cond_expr
    else
        statement;
    return if (tree.nodeTag(value) == .@"try") tree.nodeData(value).node else null;
}

/// What a function does with error.Canceled, handed to it as one of its
/// parameters (#536). It is read in the order it runs: of a `switch` on
/// the parameter, the prong a cancel takes, and of an `if` that compares
/// it, the branch. Where that does not tell, it may go either way, and one
/// that returns the cancel is enough.
const Helper = struct {
    t: Types,
    /// The parameter's name.
    param: Ast.TokenIndex,

    /// How the function ends at a node, or that it goes on after it.
    const End = enum {
        returned,
        lost,
        goes_on,

        fn either(a: End, b: End) End {
            if (a == .returned or b == .returned) return .returned;
            return if (a == b) a else .goes_on;
        }
    };

    /// How the function ends at `node`: a statement of it, or with `value`
    /// what it returns.
    fn end(h: Helper, node: Node.Index, value: bool) End {
        const tree = h.t.tree;
        if (tree.nodeTag(node) == .@"return") return h.end(tree.nodeData(node).opt_node.unwrap() orelse return .lost, true);
        var buffer: [2]Node.Index = undefined;
        if (tree.blockStatements(&buffer, node)) |statements| {
            for (statements) |statement| {
                const ended = h.end(statement, false);
                if (ended != .goes_on) return ended;
            }
            return .goes_on;
        }
        if (tree.fullSwitch(node)) |full| return h.switched(full, value);
        if (tree.fullIf(node)) |full| return h.branched(full, value);
        if (value) return if (h.isCancel(node)) .returned else .lost;
        // A loop, or a `return` inside an expression.
        var nodes = h.t.within(node, .no_defers);
        while (nodes.next()) |inner| {
            if (tree.nodeTag(inner) != .@"return") continue;
            if (h.isCancel(tree.nodeData(inner).opt_node.unwrap() orelse continue)) return .returned;
        }
        return .goes_on;
    }

    fn switched(h: Helper, full: Ast.full.Switch, value: bool) End {
        const tree = h.t.tree;
        const on_it = h.isIt(full.ast.condition);
        var all: ?End = null;
        var otherwise: ?End = null;
        for (full.ast.cases) |case| {
            const prong = tree.fullSwitchCase(case).?;
            const ended = h.end(prong.ast.target_expr, value);
            for (prong.ast.values) |named| if (on_it and isCanceled(tree, named)) return ended;
            if (prong.ast.values.len == 0) otherwise = ended;
            all = if (all) |others| others.either(ended) else ended;
        }
        return (if (on_it) otherwise else all) orelse .goes_on;
    }

    fn branched(h: Helper, full: Ast.full.If, value: bool) End {
        const then = h.end(full.ast.then_expr, value);
        const other: End = if (full.ast.else_expr.unwrap()) |node| h.end(node, value) else .goes_on;
        return if (h.holds(full.ast.cond_expr)) |so| (if (so) then else other) else then.either(other);
    }

    /// Whether `condition` holds, where it compares the parameter with
    /// errors written out: `err == error.Canceled or err == error.Timeout`.
    fn holds(h: Helper, condition: Node.Index) ?bool {
        const tree = h.t.tree;
        switch (tree.nodeTag(condition)) {
            .grouped_expression => return h.holds(tree.nodeData(condition).node_and_token[0]),
            .bool_not => return !(h.holds(tree.nodeData(condition).node) orelse return null),
            .bool_or, .bool_and => |tag| {
                // A true side settles an `or`, and a false one an `and`.
                const settles = tag == .bool_or;
                const lhs, const rhs = tree.nodeData(condition).node_and_node;
                const left = h.holds(lhs);
                const right = h.holds(rhs);
                if (left == settles or right == settles) return settles;
                return if (left == null or right == null) null else !settles;
            },
            .equal_equal, .bang_equal => |tag| {
                const lhs, const rhs = tree.nodeData(condition).node_and_node;
                const against = if (h.isIt(lhs)) rhs else if (h.isIt(rhs)) lhs else return null;
                if (tree.nodeTag(against) != .error_value) return null;
                return isCanceled(tree, against) == (tag == .equal_equal);
            },
            else => return null,
        }
    }

    /// Whether `node`, what the function returns, may be the cancel:
    /// `error.Canceled`, the parameter, a cast of either, or what a call
    /// handed the parameter gives.
    fn isCancel(h: Helper, node: Node.Index) bool {
        const tree = h.t.tree;
        var at = node;
        while (true) switch (tree.nodeTag(at)) {
            .grouped_expression => at = tree.nodeData(at).node_and_token[0],
            .builtin_call_two, .builtin_call_two_comma => {
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, at).?;
                if (params.len == 0) return false;
                at = params[params.len - 1];
            },
            else => break,
        };
        if (isCanceled(tree, at) or h.isIt(at)) return true;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, at) orelse return false;
        for (call.ast.params) |param| if (h.isIt(param)) return true;
        return false;
    }

    /// Whether `node` is the parameter, or a prong's capture of it.
    fn isIt(h: Helper, node: Node.Index) bool {
        return syntax.isName(h.t.tree, paths.switchedOn(h.t, node), h.t.tree.tokenSlice(h.param));
    }
};

/// Whether the catch `node` drops what it caught: `catch {}`,
/// `catch |_| {}` or `catch continue`.
fn drops(tree: *const Ast, node: Node.Index) bool {
    const rhs = tree.nodeData(node).node_and_node[1];
    const catch_token = tree.nodeMainToken(node);
    // `catch |err|` would not compile with an empty handler; `|_|` does.
    if (tree.tokenTag(catch_token + 1) == .pipe and !std.mem.eql(u8, tree.tokenSlice(catch_token + 2), "_")) return false;
    return switch (tree.nodeTag(rhs)) {
        .block_two, .block_two_semicolon => blk: {
            const first, const second = tree.nodeData(rhs).opt_node_and_opt_node;
            break :blk first == .none and second == .none;
        },
        .@"continue" => true,
        else => false,
    };
}

/// The function `node` is in, when it is in a loop of that function and
/// in no `defer` or `errdefer` on the way to it. Null otherwise, and in a
/// test, which is no function.
fn loopedIn(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    var looping = false;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        switch (tree.nodeTag(parent)) {
            .@"defer", .@"errdefer" => return null,
            .fn_decl => return if (looping) parent else null,
            else => |tag| looping = looping or isLoop(tag),
        }
    }
    return null;
}

/// Whether `fn_decl` is given its Io: a parameter named `io`.
fn takesIo(tree: *const Ast, fn_decl: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        if (std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), "io")) return true;
    }
    return false;
}

/// The callee of `node` if it is an Io call: passed `io` or a field named
/// `io`, alone or inside an argument (`carriesIo`), or called on one.
/// Never `cancel` or `await`.
fn ioCallee(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) == .grouped_expression) return ioCallee(tree, tree.nodeData(node).node_and_token[0]);
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    const callee = call.ast.fn_expr;
    if (tree.nodeTag(callee) == .field_access) {
        const receiver, const name = tree.nodeData(callee).node_and_token;
        if (std.mem.eql(u8, tree.tokenSlice(name), "cancel") or std.mem.eql(u8, tree.tokenSlice(name), "await")) return null;
        if (namesIo(tree, receiver)) return callee;
    }
    for (call.ast.params) |param| if (carriesIo(tree, param)) return callee;
    return null;
}

/// Whether the argument `node` is an Io or carries one into the call
/// (#426): `io` or `self.io` itself, a struct literal with one for a
/// field (`.{ .io = io, .host = host }`), or what a call given one returns
/// (`options(io, host)`), a helper that builds such a struct.
fn carriesIo(tree: *const Ast, node: Node.Index) bool {
    if (namesIo(tree, node)) return true;
    var fields: [2]Node.Index = undefined;
    if (tree.fullStructInit(&fields, node)) |init| {
        for (init.ast.fields) |value| if (namesIo(tree, value)) return true;
        return false;
    }
    var buffer: [1]Node.Index = undefined;
    const helper = tree.fullCall(&buffer, node) orelse return false;
    for (helper.ast.params) |param| if (namesIo(tree, param)) return true;
    return false;
}

fn isWait(name: []const u8) bool {
    for (waits) |wait| if (std.mem.eql(u8, name, wait)) return true;
    return false;
}

/// What `handler` returns for whatever was caught: the `X` of `return X`,
/// by itself, as the last statement of a block, or as the `else` of a
/// `switch` on `capture`, the error caught. When the catch is itself
/// returned (`returned`), `error.X` alone is returned too:
/// `return f(io) catch |err| switch (err) { ..., else => error.X };`.
fn returnedFor(tree: *const Ast, handler: Node.Index, capture: ?[]const u8, returned: bool) ?Node.Index {
    if (returned and tree.nodeTag(handler) == .error_value) return handler;
    if (tree.nodeTag(handler) == .@"return") return tree.nodeData(handler).opt_node.unwrap();
    var buffer: [2]Node.Index = undefined;
    if (tree.blockStatements(&buffer, handler)) |statements| {
        return if (statements.len > 0) returnedFor(tree, statements[statements.len - 1], capture, false) else null;
    }
    const full = tree.fullSwitch(handler) orelse return null;
    if (!syntax.isName(tree, full.ast.condition, capture orelse return null)) return null;
    for (full.ast.cases) |case| {
        const prong = tree.fullSwitchCase(case).?;
        if (prong.ast.values.len == 0) return returnedFor(tree, prong.ast.target_expr, capture, returned);
    }
    return null;
}

/// A value written out that is no error: `false`, `null`, `0`, `-1`,
/// `'x'`, `"none"`, `.stale` (#284). What it means is the function's; to
/// its caller it reads as the wait's having finished.
fn isAnswer(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal => true,
        .negation => tree.nodeTag(tree.nodeData(node).node) == .number_literal,
        .identifier => for ([_][]const u8{ "true", "false", "null" }) |word| {
            if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), word)) break true;
        } else false,
        else => false,
    };
}

/// Every catch that is the value of a `return`: `return f(io) catch ...`.
fn returnedCatches(arena: Allocator, tree: *const Ast) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, void) {
    var catches: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .@"return") continue;
        var value = tree.nodeData(node).opt_node.unwrap() orelse continue;
        while (tree.nodeTag(value) == .grouped_expression) value = tree.nodeData(value).node_and_token[0];
        if (tree.nodeTag(value) == .@"catch") try catches.put(arena, value, {});
    }
    return catches;
}

/// What a function's error set, as written, tells its caller of a cancel.
const Promise = struct {
    /// The set: `error{ OutOfMemory, Bad }` of `error{ OutOfMemory, Bad
    /// }![]u8`.
    set: []const u8,
    /// Whether it names error.Canceled. The caller is told to expect a
    /// cancel then (#524), and that none comes otherwise. Either way one
    /// that the function returns as something else is lost on it.
    canceled: bool,

    /// Null where the set does not say: an inferred one (`!T`), no error
    /// at all, and a set from elsewhere, alone or in a merge that does not
    /// name error.Canceled in another part, as it may hold it.
    fn of(arena: Allocator, t: Types, fn_decl: Node.Index) Allocator.Error!?Promise {
        const written = errors.setOf(t.tree, fn_decl) orelse return null;
        const canceled = errors.holds(t, written, .canceled);
        if (!canceled and !try errors.lacks(arena, .{ .t = t, .across = null, .node = written }, .canceled)) return null;
        return .{ .set = t.tree.getNodeSource(written), .canceled = canceled };
    }

    /// What a hint that lets the cancel through goes on to say.
    fn gains(p: Promise, arena: Allocator) Allocator.Error![]const u8 {
        return if (p.canceled) "" else arena.print(", and add Canceled to `{s}`", .{p.set});
    }
};

fn returnsVoid(tree: *const Ast, fn_decl: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    return syntax.isName(tree, proto.ast.return_type.unwrap() orelse return false, "void");
}

/// The loop a bare `break` in its body leaves: the innermost around it.
/// Null for a labeled break or one with a value, which the syntax would
/// have to follow further, and for a break in a loop's `else`.
fn brokenLoop(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    const label, const value = tree.nodeData(node).opt_token_and_opt_node;
    if (label != .none or value != .none) return null;
    var child = node;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        if (children.isNested(tree.nodeTag(parent))) return null;
        const body = if (tree.fullWhile(parent)) |loop| loop.ast.then_expr else if (tree.fullFor(parent)) |loop| loop.ast.then_expr else {
            child = parent;
            continue;
        };
        return if (body == child) parent else null;
    }
    return null;
}

/// Whether `handler` names error.Canceled or calls `recancel`: it has
/// thought of the cancel, whatever it then does.
fn namesCanceled(t: Types, handler: Node.Index) bool {
    return t.mentions(handler, "Canceled") or t.mentions(handler, "recancel");
}

/// Whether `node` holds the name `recancel`: `io.recancel()`.
fn callsRecancel(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        if (std.mem.eql(u8, tree.tokenSlice(@intCast(token)), "recancel")) return true;
    }
    return false;
}

/// In `lhs catch |err| handler`, the part of the handler that names
/// error.Canceled and leaves without it: `if (err == error.Canceled)
/// return`, or a `switch (err)` prong `error.Canceled => return` or
/// `=> {}`, as the handler or one of its statements. Null when the handler
/// calls `recancel`, which arms the cancel again.
fn leavesOnCanceled(tree: *const Ast, node: Node.Index) ?Node.Index {
    const catch_token = tree.nodeMainToken(node);
    if (tree.tokenTag(catch_token + 1) != .pipe) return null;
    const capture = tree.tokenSlice(catch_token + 2);
    const handler = tree.nodeData(node).node_and_node[1];
    if (callsRecancel(tree, handler)) return null;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, handler) orelse (&handler)[0..1];
    for (statements) |statement| {
        if (tree.fullIf(statement)) |full| {
            if (testsCanceled(tree, full.ast.cond_expr, capture) and returnsBare(tree, full.ast.then_expr)) return statement;
        } else if (tree.fullSwitch(statement)) |full| {
            if (!syntax.isName(tree, full.ast.condition, capture)) continue;
            for (full.ast.cases) |case| {
                const prong = tree.fullSwitchCase(case).?;
                if (prong.payload_token != null) continue;
                const names_it = for (prong.ast.values) |value| {
                    if (isCanceled(tree, value)) break true;
                } else false;
                if (!names_it) continue;
                if (returnsBare(tree, prong.ast.target_expr) or isEmptyBlock(tree, prong.ast.target_expr)) return case;
            }
        }
    }
    return null;
}

/// What `leavesOnCanceled` found, on one line: `if (err == error.Canceled)
/// return`, `error.Canceled => {}`, or a block that ends in `return` as
/// `{ ... return; }`.
fn handlerText(arena: Allocator, tree: *const Ast, at: Node.Index) Allocator.Error![]const u8 {
    if (tree.fullIf(at)) |full| {
        return arena.print("if ({s}) {s}", .{ tree.getNodeSource(full.ast.cond_expr), leaving(tree, full.ast.then_expr) });
    }
    const prong = tree.fullSwitchCase(at).?;
    const first = tree.tokenStart(tree.firstToken(prong.ast.values[0]));
    const last = tree.lastToken(prong.ast.values[prong.ast.values.len - 1]);
    const values = tree.source[first .. tree.tokenStart(last) + tree.tokenSlice(last).len];
    return arena.print("{s} => {s}", .{ values, leaving(tree, prong.ast.target_expr) });
}

fn leaving(tree: *const Ast, node: Node.Index) []const u8 {
    if (tree.nodeTag(node) == .@"return") return "return";
    if (isEmptyBlock(tree, node)) return "{}";
    return "{ ... return; }";
}

/// `err == error.Canceled` or `error.Canceled == err`, with `err` named
/// `capture`.
fn testsCanceled(tree: *const Ast, node: Node.Index, capture: []const u8) bool {
    if (tree.nodeTag(node) != .equal_equal) return false;
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    return (syntax.isName(tree, lhs, capture) and isCanceled(tree, rhs)) or (isCanceled(tree, lhs) and syntax.isName(tree, rhs, capture));
}

fn isCanceled(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(node) == .error_value and std.mem.eql(u8, tree.tokenSlice(tree.lastToken(node)), "Canceled");
}

/// `return` with no value, alone or as a block's last statement.
fn returnsBare(tree: *const Ast, node: Node.Index) bool {
    if (tree.nodeTag(node) == .@"return") return tree.nodeData(node).opt_node == .none;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, node) orelse return false;
    return statements.len > 0 and returnsBare(tree, statements[statements.len - 1]);
}

fn isEmptyBlock(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .block_two, .block_two_semicolon => tree.nodeData(node).opt_node_and_opt_node[0] == .none,
        else => false,
    };
}

/// `io`, or a field named `io`.
fn namesIo(tree: *const Ast, node: Node.Index) bool {
    const name = switch (tree.nodeTag(node)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
        .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
        else => return false,
    };
    return std.mem.eql(u8, name, "io");
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col callee handler`, in source order.
fn expectDropped(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const c = finding.detail.cancel;
        const kind = if (c.mapped.len > 0) "mapped: " else if (c.answer.len > 0) "answered: " else "";
        try out.writer.print("{d}:{d} {s} {s}{s}\n", .{ loc.line + 1, loc.column + 1, c.callee, kind, c.handler });
    }
    try expect.findings(@src(), expected, out.written());
}

/// What each finding over `source` hints, in source order.
fn expectHints(source: [:0]const u8, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    try std.testing.expectEqual(expected.len, findings.items.len);
    for (expected, findings.items) |hint, finding| try std.testing.expectEqualStrings(hint, finding.hint);
}

test "in a task's loop, an Io call whose error is dropped" {
    try expectDropped(
        \\fn start(io: Io, g: *Group, s: *S) !void { _ = try io.concurrent(worker, .{io}); g.async(io, Self.write, .{s}); _ = io.async(serve, .{io}); }
        \\fn worker(io: Io) void { while (true) io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        \\fn write(self: *S, line: File, bytes: []const u8) void { while (true) line.writeStreamingAll(self.io, bytes) catch {}; }
        \\fn serve(io: Io, dir: Dir) void { while (true) list(io, dir); }
        \\fn list(io: Io, dir: Dir) void { for (names) |n| { _ = dir.statFile(io, n, .{}) catch continue; (io.sleep(.fromMilliseconds(1), .awake)) catch |_| {}; } }
    ,
        \\2:78 io.sleep catch {}
        \\3:110 line.writeStreamingAll catch {}
        \\5:81 dir.statFile catch continue
        \\5:138 io.sleep catch |_| {}
        \\
    );
}

test "a drop in a task's loop that another wait, or the loop's next turn, comes after (#501)" {
    try expectDropped(
        \\fn start(io: Io, f: File) !void { _ = try io.concurrent(first, .{ io, f }); _ = try io.concurrent(turn, .{ io, f }); _ = try io.concurrent(skip, .{ io, f }); _ = try io.concurrent(retry, .{io}); _ = try io.concurrent(calls, .{io}); }
        \\fn first(io: Io, f: File) void { while (true) { if (stop()) { f.writeStreamingAll(io, "a") catch {}; f.sync(io) catch {}; return; } } }
        \\fn turn(io: Io, f: File) void { while (true) { if (stop()) { f.writeStreamingAll(io, "a") catch {}; } step(); } }
        \\fn skip(io: Io, f: File) void { while (true) { f.writeStreamingAll(io, "a") catch continue; return; } }
        \\fn retry(io: Io) void { while (true) { connect() catch { io.sleep(.fromMilliseconds(9), .awake) catch {}; continue; }; return; } }
        // Returned from, it goes on in the loop of the task that called it.
        \\fn tick(io: Io) void { if (stop()) { io.sleep(.fromMilliseconds(9), .awake) catch {}; return; } }
        \\fn calls(io: Io) void { while (more()) tick(io); }
    ,
        \\2:92 f.writeStreamingAll catch {}
        \\3:91 f.writeStreamingAll catch {}
        \\4:77 f.writeStreamingAll catch continue
        \\5:97 io.sleep catch {}
        \\6:77 io.sleep catch {}
        \\
    );
}

test "not reported: a drop the task returns after (#501)" {
    try expectDropped(
        \\fn start(io: Io, f: File) !void { _ = try io.concurrent(last, .{ io, f }); _ = try io.concurrent(out, .{ io, f }); }
        \\fn last(io: Io, f: File) void { while (true) { if (stop()) { f.writeStreamingAll(io, "bye") catch {}; return; } } }
        \\fn out(io: Io, f: File) void { while (true) { if (stop()) { if (loud()) { f.writeStreamingAll(io, "bye") catch {}; } count(); return; } } }
        \\fn untasked(io: Io) void { while (true) { if (stop()) { io.sleep(.fromMilliseconds(9), .awake) catch {}; return; } } }
    , "");
}

test "in a function a task's loop calls, a handler that names error.Canceled and returns (#66)" {
    try expectDropped(
        \\fn start(io: Io, s: *Sub) !void { _ = try io.concurrent(janitorLoop, .{s}); }
        \\fn janitorLoop(s: *Sub) Io.Cancelable!void { while (true) { try s.io.sleep(.fromMilliseconds(1), .awake); s.flush(); } }
        \\fn flush(s: *Sub) void {
        \\    s.sub.modifyAckDeadline(s.chunk) catch |err| { if (err == error.Canceled) return; log(err); };
        \\    s.sendIds() catch |err| switch (err) { error.Canceled => return, else => log(err) };
        \\    (s.other()) catch |e| switch (e) { error.Timeout, error.Canceled => {}, else => {} };
        \\    s.last() catch |err| if (error.Canceled == err) { log(err); return; } else log(err);
        \\}
    ,
        \\4:52 s.sub.modifyAckDeadline if (err == error.Canceled) return
        \\5:44 s.sendIds error.Canceled => return
        \\6:40 s.other error.Timeout, error.Canceled => {}
        \\7:26 s.last if (error.Canceled == err) { ... return; }
        \\
    );
}

test "not reported: the task's own handler, a call outside its loops, recancel, a value, the error handed on" {
    try expectDropped(
        \\fn start(io: Io, s: *Sub) !void { _ = try io.concurrent(task, .{s}); }
        \\fn task(s: *Sub) void {
        \\    outside(s);
        \\    while (true) {
        \\        s.io.sleep(.fromMilliseconds(1), .awake) catch |err| { if (err == error.Canceled) return; };
        \\        if (!tick(s)) return;
        \\        rearmed(s);
        \\        handed(s) catch return;
        \\        deferred(s);
        \\    }
        \\}
        \\fn outside(s: *Sub) void { s.io.sleep(.fromMilliseconds(1), .awake) catch |err| { if (err == error.Canceled) return; }; }
        \\fn tick(s: *Sub) bool { s.io.sleep(.fromMilliseconds(1), .awake) catch |err| { if (err == error.Canceled) return false; }; return true; }
        \\fn rearmed(s: *Sub) void { s.io.sleep(.fromMilliseconds(1), .awake) catch |err| { if (err == error.Canceled) { s.io.recancel(); return; } }; }
        \\fn handed(s: *Sub) !void { s.io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) { error.Canceled => |e| return e }; }
        \\fn deferred(s: *Sub) void { defer s.io.sleep(.fromMilliseconds(1), .awake) catch |err| { if (err == error.Canceled) return; }; }
    , "");
}

test "a wait whose every error is returned as another, in any function (#238)" {
    try expectDropped(
        \\fn pause(io: Io) error{Timeout}!void { io.sleep(.fromSeconds(5), .awake) catch return error.Timeout; }
        \\fn lookup(io: Io, l: *Lookup) !void { l.done.waitTimeout(io, .{ .duration = l.left }) catch return error.Timeout; }
        \\fn backoff(io: Io, ms: u64) !void { (wrapped.sleep(io, ms)) catch |_| return error.Unreachable; }
        \\fn held(s: *S) !void { s.cond.wait(s.io, &s.mutex) catch { s.waiters -= 1; return error.Closed; }; }
        \\fn each(io: Io, e: *Io.Event, t: Io.Timeout) !void { e.waitTimeout(io, t) catch |err| switch (err) { error.Timeout => return error.Timeout, else => return error.Failed }; }
        \\test "in a test too" { std.testing.io.sleep(.fromSeconds(1), .awake) catch return error.Slow; }
    ,
        \\1:74 io.sleep mapped: return error.Timeout
        \\2:87 l.done.waitTimeout mapped: return error.Timeout
        \\3:61 wrapped.sleep mapped: return error.Unreachable
        \\4:52 s.cond.wait mapped: return error.Closed
        \\5:75 e.waitTimeout mapped: return error.Failed
        \\6:70 std.testing.io.sleep mapped: return error.Slow
        \\
    );
}

test "not reported: error.Canceled kept, named or re-armed, no wait, no Io (#238)" {
    try expectDropped(
        \\fn kept(io: Io) !void { io.sleep(.fromSeconds(5), .awake) catch return error.Canceled; }
        \\fn handed(io: Io) !void { io.sleep(.fromSeconds(5), .awake) catch |err| return err; }
        \\fn named(io: Io, e: *Io.Event, t: Io.Timeout) !void { e.waitTimeout(io, t) catch |err| switch (err) { error.Canceled => |c| return c, else => return error.Timeout }; }
        \\fn tested(io: Io) !void { io.sleep(.fromSeconds(5), .awake) catch |err| { if (err == error.Canceled) return err; return error.Timeout; }; }
        \\fn rearmed(io: Io) !void { io.sleep(.fromSeconds(5), .awake) catch { io.recancel(); return error.Timeout; }; }
        \\fn bare(io: Io) void { io.sleep(.fromSeconds(5), .awake) catch return; }
        \\fn onOther(io: Io, mode: Mode) !void { io.sleep(.fromSeconds(5), .awake) catch |err| switch (mode) { .a => log(err), else => return error.Timeout }; }
        \\fn noElse(io: Io, e: *Io.Event, t: Io.Timeout) !void { e.waitTimeout(io, t) catch |err| switch (err) { error.Timeout => return error.Late }; }
        \\fn read(io: Io, file: Io.File) !u64 { return file.length(io) catch return error.ReadFailed; }
        \\fn opened(io: Io, dir: Io.Dir) !Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\fn thread(c: *std.Thread.Condition, m: *std.Thread.Mutex) !void { c.timedWait(m, 5) catch return error.Timeout; }
        \\fn noIo(e: *Event) !void { e.wait() catch return error.Timeout; }
        \\fn awaited(io: Io, g: *Io.Group) !void { g.await(io) catch return error.Failed; }
    , "");
}

test "a wait whose handler returns a value in its place, in any function but a task's own (#284)" {
    try expectDropped(
        \\fn isHeld(l: *Lease, io: Io) bool { l.mutex.lock(io) catch return false; defer l.mutex.unlock(io); return l.held; }
        \\fn find(t: *Table, io: Io, k: u32) ?Entry { t.mutex.lock(io) catch return null; defer t.mutex.unlock(io); return t.get(k); }
        \\fn count(t: *Table, io: Io) usize { t.mutex.lock(io) catch { t.misses += 1; return 0; }; defer t.mutex.unlock(io); return t.len; }
        \\fn state(t: *Table, io: Io) State { t.mutex.lock(io) catch |err| switch (err) { else => return .stale }; defer t.mutex.unlock(io); return t.state; }
        \\fn tick(io: Io) !bool { io.sleep(.fromMilliseconds(1), .awake) catch return true; return false; }
        \\fn offset(s: *S) i64 { s.done.waitTimeout(s.io, .none) catch return -1; return s.at; }
        \\fn start(io: Io) !void { _ = try io.concurrent(other, .{io}); }
    ,
        \\1:54 l.mutex.lock answered: return false
        \\2:62 t.mutex.lock answered: return null
        \\3:54 t.mutex.lock answered: return 0
        \\4:54 t.mutex.lock answered: return .stale
        \\5:64 io.sleep answered: return true
        \\6:56 s.done.waitTimeout answered: return -1
        \\
    );
}

test "not reported: a value in a task's own function or a callback, re-armed or Canceled named, computed, no wait (#284)" {
    try expectDropped(
        \\fn start(io: Io, w: *W, fx: *Fx) !void { _ = try io.concurrent(worker, .{ w, io }); try fx.spawn(Probe.health, .{w}); }
        \\fn worker(w: *W, io: Io) usize { while (true) { io.sleep(.fromMilliseconds(1), .awake) catch return 0; w.n += 1; } }
        \\const Probe = struct { fn health(io: Io, w: *W) Health { io.sleep(.fromSeconds(1), .awake) catch return .unknown; return w.health(); } };
        \\fn rearmed(l: *Lease, io: Io) bool { l.mutex.lock(io) catch { io.recancel(); return false; }; defer l.mutex.unlock(io); return l.held; }
        \\fn named(io: Io) bool { io.sleep(.fromSeconds(1), .awake) catch |err| switch (err) { error.Canceled => return false }; return true; }
        \\fn computed(l: *Lease, io: Io) bool { l.mutex.lock(io) catch return l.fallback; defer l.mutex.unlock(io); return l.held; }
        \\fn read(io: Io, file: Io.File) u64 { return file.length(io) catch return 0; }
        \\fn thread(m: *std.Thread.Mutex) bool { m.lock() catch return false; return true; }
    , "");
}

test "a wait answered in a function whose name something else is handed by (#534)" {
    try expectDropped(
        \\fn size(io: Io) ?u64 { io.sleep(.fromSeconds(1), .awake) catch return 0; return 1; }
        \\test "size" { const run = struct { fn size(gpa: Allocator) !void { gpa.free(try gpa.alloc(u8, 1)); } }; try std.testing.checkAllAllocationFailures(std.testing.allocator, run.size, .{}); }
        \\const Dir = struct {
        \\    count: u32,
        \\    fn bytes(d: *Dir, io: Io) ?u64 { d.mutex.lock(io) catch return 0; return 1; }
        \\    fn width(d: *Dir, io: Io) ?u64 { d.mutex.lock(io) catch return 0; return 1; }
        \\    fn depth(d: *Dir, io: Io) ?u64 { d.mutex.lock(io) catch return 0; return 1; }
        \\    fn total(d: *Dir, io: Io) ?u64 { d.mutex.lock(io) catch return 0; return 1; }
        \\    fn level(d: *Dir, io: Io) ?u64 { d.mutex.lock(io) catch return 0; return 1; }
        \\};
        \\fn grow(file: File, io: Io, buf: *Buf, stat: Stat) !void {
        \\    const at = try file.stat(io);
        \\    try buf.resize(at.bytes);
        \\    try buf.resize(stat.width);
        \\    const depth = at.depth;
        \\    try buf.resize(depth);
        \\    var last = file.kept();
        \\    last = at;
        \\    try buf.resize(last.total);
        \\    const kept = file.stat(io) catch return;
        \\    try buf.resize(kept.of.level);
        \\}
    ,
        \\1:58 io.sleep answered: return 0
        \\5:55 d.mutex.lock answered: return 0
        \\6:55 d.mutex.lock answered: return 0
        \\7:55 d.mutex.lock answered: return 0
        \\8:55 d.mutex.lock answered: return 0
        \\9:55 d.mutex.lock answered: return 0
        \\
    );
}

test "not reported: a value in a function handed to a call by a path or another name (#534)" {
    try expectDropped(
        \\fn Queue(comptime T: type) type { return struct { fn run(q: *T, io: Io) bool { io.sleep(.fromSeconds(1), .awake) catch return false; return q.more; } }; }
        \\const Server = struct { const Worker = struct { fn work(w: *Worker, io: Io) bool { w.mutex.lock(io) catch return false; return w.more; } }; };
        \\const Bee = struct { fn buzz(b: *Bee, io: Io) bool { b.mutex.lock(io) catch return false; return b.more; } };
        \\const Fly = struct { fn poll(f: *Fly, io: Io) bool { f.mutex.lock(io) catch return false; return f.more; } fn land(f: *Fly, io: Io) bool { f.mutex.lock(io) catch return false; return f.more; } };
        \\const landing = Fly.land;
        \\fn start(io: Io, fx: *Fx, comptime T: type) !void {
        \\    _ = try io.concurrent(Queue(u8).run, .{ q, io });
        \\    try fx.spawn(Server.Worker.work, .{ w, io });
        \\    try fx.spawn(T.buzz, .{ b, io });
        \\    const task = Fly.poll;
        \\    try fx.spawn(task, .{ f, io });
        \\    try fx.spawn(landing, .{ f, io });
        \\    const tick = struct { fn tick(i: Io) bool { i.sleep(.fromSeconds(1), .awake) catch return false; return true; } }.tick;
        \\    try fx.spawn(tick, .{io});
        \\}
    , "");
}

test "not reported: the error caught is handed under try to a function that returns a cancel (#536)" {
    try expectDropped(
        \\fn returned(err: anyerror) Io.Cancelable!void { return switch (err) { error.Canceled => error.Canceled, else => {} }; }
        \\fn a(io: Io) Io.Cancelable!?u32 { io.sleep(.zero, .awake) catch |err| { try returned(err); return null; }; return 1; }
        \\fn pronged(n: u32, err: anyerror) !void { log(n); switch (err) { error.OutOfMemory, error.Canceled => |e| return e, else => {} } }
        \\fn b(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { log(err); _ = try pronged(1, err); return null; }; return 1; }
        \\fn compared(err: anyerror) !void { if (err == error.OutOfMemory or (err == error.Canceled)) { log(err); return err; } }
        \\fn c(io: Io) !?u32 { if (io.sleep(.zero, .awake)) {} else |err| { try compared(err); return null; } return 1; }
        \\fn skipped(err: anyerror) !void { if (err != error.FileNotFound and !(err == error.AccessDenied)) return @as(Error!void, @errorCast(err)); }
        \\fn d(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| switch (err) { error.Bad => return 0, else => |e| { try skipped(e); return null; } }; return 1; }
        \\const Walk = struct {
        \\    skips: u32,
        \\    fn skip(w: *Walk, err: anyerror) !bool { switch (err) { error.FileNotFound => w.skips += 1, else => |e| return e } return true; }
        \\    fn e(w: *Walk, io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { if (try w.skip(err)) return null; return error.Unreadable; }; return 1; }
        \\    fn f(w: *Walk, io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { const more = try Walk.skip(w, err); log(more); return error.Unreadable; }; return 1; }
        \\};
        \\fn listed(err: anyerror) !void { for (fatal) |one| { if (err == one) return err; } }
        \\fn h(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try listed(err); return null; }; return 1; }
        \\fn judged(err: anyerror) !void { if (isFatal(err)) return err; }
        \\fn j(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try judged(err); return null; }; return 1; }
        \\fn wrapped(diag: *Diag, err: anyerror) !void { return diag.failOrSkip(err); }
        \\fn i(io: Io, diag: *Diag) !?u32 { io.sleep(.zero, .awake) catch |err| { try wrapped(diag, err); return null; }; return 1; }
        \\fn asked(mode: Mode, err: anyerror) !void { switch (mode) { .strict => return err, .loose => {} } if (quiet) return; return if (mode == .any) err else error.Canceled; }
        \\fn g(io: Io, mode: Mode) !?u32 { io.sleep(.zero, .awake) catch |err| { try asked(mode, err); return null; }; return 1; }
    , "");
}

test "the error caught is handed to a function, and the cancel is lost all the same (#536)" {
    try expectDropped(
        \\fn up(err: anyerror) Io.Cancelable!void { return switch (err) { error.Canceled => error.Canceled, else => {} }; }
        \\fn a(io: Io) ?u32 { io.sleep(.zero, .awake) catch |err| { up(err) catch {}; return null; }; return 1; }
        \\fn unnamed(err: anyerror) !void { switch (err) { error.OutOfMemory => |e| return e, else => {} } }
        \\fn b(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try unnamed(err); return null; }; return 1; }
        \\fn dropped(err: anyerror) !void { if (err == error.Canceled) return; return err; }
        \\fn c(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try dropped(err); return null; }; return 1; }
        \\fn renamed(err: anyerror) !void { return switch (err) { error.Canceled => error.Skipped, else => err }; }
        \\fn d(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try renamed(err); return null; }; return 1; }
        \\fn e(io: Io, quiet: bool) !?u32 { io.sleep(.zero, .awake) catch |err| { if (!quiet) try up(err); return null; }; return 1; }
        \\fn f(io: Io, last: anyerror) !?u32 { io.sleep(.zero, .awake) catch { try up(last); return null; }; return 1; }
        \\fn g(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try elsewhere.up(err); return null; }; return 1; }
        \\fn h(io: Io) !?u32 { work() catch |other| { io.sleep(.zero, .awake) catch |err| { log(err); try up(other); return null; }; }; return 1; }
        \\fn others(n: u32, err: anyerror) !void { log(err); if (n > 1) return error.TooMany; }
        \\fn i(io: Io) !?u32 { io.sleep(.zero, .awake) catch |err| { try others(1, err); return null; }; return 1; }
    ,
        \\2:45 io.sleep answered: return null
        \\4:46 io.sleep answered: return null
        \\6:46 io.sleep answered: return null
        \\8:46 io.sleep answered: return null
        \\9:59 io.sleep answered: return null
        \\10:62 io.sleep answered: return null
        \\11:46 io.sleep answered: return null
        \\12:69 io.sleep answered: return null
        \\14:46 io.sleep answered: return null
        \\
    );
}

test "an Io call that is no wait, answered with a value under a set written out without Canceled (#428)" {
    try expectDropped(
        \\const std = @import("std");
        \\const KeyError = error{InvalidKey};
        \\pub fn exists(io: Io, dir: Io.Dir, key: []const u8) KeyError!bool { dir.access(io, key, .{}) catch return false; return true; }
        \\fn size(io: Io, dir: Io.Dir) (error{Gone} || std.mem.Allocator.Error)!?u64 { const stat = dir.statFile(io, "a", .{}) catch |err| { note(err); return null; }; return stat.size; }
        \\const Store = struct { io: Io, dir: Io.Dir, fn state(s: *Store) error{Closed}!State { s.dir.access(s.io, "a", .{}) catch return .not_run; return .run; } };
    ,
        \\3:94 dir.access answered: return false
        \\4:118 dir.statFile answered: return null
        \\5:116 s.dir.access answered: return .not_run
        \\
    );
}

test "an Io call that is no wait, its cancel returned as something else from a set that names Canceled (#524)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Io = std.Io;
        \\fn listed(io: Io, dir: Io.Dir) error{ Canceled, Bad }!bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn other(io: Io, dir: Io.Dir) error{ Canceled, Missing }!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\fn merged(io: Io, dir: Io.Dir) (error{Missing} || Io.Cancelable)!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\const Mine = error{ Missing, Canceled };
        \\fn named(io: Io, dir: Io.Dir) (std.mem.Allocator.Error || Mine)!?Io.File { return dir.openFile(io, "a", .{}) catch return null; }
        // Named in one part, whatever the other holds.
        \\const Other = @import("other.zig").Error;
        \\fn half(io: Io, dir: Io.Dir) (Other || Io.Cancelable)!bool { if (dir.access(io, "a", .{})) |_| { return true; } else |_| return false; }
        // Let through at one call and not at the next.
        \\fn second(io: Io, dir: Io.Dir) Mine!void { dir.access(io, "a", .{}) catch |err| switch (err) { error.Canceled => |e| return e, else => return error.Missing }; dir.access(io, "b", .{}) catch return error.Missing; }
    ,
        \\3:87 dir.access answered: return false
        \\4:102 dir.openFile mapped: return error.Missing
        \\5:110 dir.openFile mapped: return error.Missing
        \\7:110 dir.openFile answered: return null
        \\9:113 dir.access answered: return false
        \\10:185 dir.access mapped: return error.Missing
        \\
    );
}

test "a hint adds Canceled to a set written out without it, and says nothing of one that names it (#524)" {
    try expectHints(
        \\fn without(io: Io, dir: Io.Dir) error{Bad}!bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn named(io: Io, dir: Io.Dir) error{ Bad, Canceled }!bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn withoutIt(io: Io, dir: Io.Dir) error{Bad}!void { dir.access(io, "a", .{}) catch return error.Bad; }
        \\fn namedIt(io: Io, dir: Io.Dir) error{ Bad, Canceled }!void { dir.access(io, "a", .{}) catch return error.Bad; }
    , &.{
        "let error.Canceled through: `catch |err| switch (err) { error.Canceled => |e| return e, else => return false }`, and add Canceled to `error{Bad}`; or call `io.recancel()` in the handler, before `return false`",
        "let error.Canceled through: `catch |err| switch (err) { error.Canceled => |e| return e, else => return false }`; or call `io.recancel()` in the handler, before `return false`",
        "let error.Canceled through as it is: `catch |err| switch (err) { error.Canceled => |e| return e, else => return error.Bad }`, and add Canceled to `error{Bad}`",
        "let error.Canceled through as it is: `catch |err| switch (err) { error.Canceled => |e| return e, else => return error.Bad }`",
    });
}

test "a wait's hint, by what the function's result has room for" {
    try expectHints(
        \\fn inferred(io: Io) !void { io.sleep(.fromSeconds(1), .awake) catch return error.Timeout; }
        \\fn without(io: Io) error{Timeout}!void { io.sleep(.fromSeconds(1), .awake) catch return error.Timeout; }
        \\fn named(io: Io) error{ Canceled, Timeout }!void { io.sleep(.fromSeconds(1), .awake) catch return error.Timeout; }
        \\fn either(e: *Io.Event, io: Io) error{Late}!bool { e.waitTimeout(io, .none) catch return false; return true; }
        \\fn none(e: *Io.Event, io: Io) bool { e.waitTimeout(io, .none) catch return false; return true; }
    , &.{
        "let error.Canceled through as it is: `try` the call, which has no other error; the function's error set gains error.Canceled",
        "let error.Canceled through as it is: `try` the call, which has no other error, and add Canceled to `error{Timeout}`",
        "let error.Canceled through as it is: `try` the call, which has no other error",
        "let error.Canceled through: `try` the call when that is its only error, or else `catch |err| switch (err) { error.Canceled => |e| return e, else => return false }`, and add Canceled to `error{Late}`; or call `io.recancel()` in the handler, before `return false`",
        "call `io.recancel()` in the handler, before `return false`, so the next wait returns error.Canceled; or let error.Canceled through, which the function's result needs an error set for",
    });
}

test "not reported: from a set that names Canceled, the cancel let through or re-armed, a task's own answer, or concurrent (#524)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Io = std.Io;
        \\fn passed(io: Io, dir: Io.Dir) error{ Canceled, Bad }!bool { dir.access(io, "a", .{}) catch |err| switch (err) { error.Canceled => |e| return e, else => return false }; return true; }
        \\fn rearmed(io: Io, dir: Io.Dir) error{ Canceled, Bad }!bool { dir.access(io, "a", .{}) catch { io.recancel(); return false; }; return true; }
        \\fn start(io: Io, dir: Io.Dir) !void { _ = try io.concurrent(task, .{ io, dir }); }
        \\fn task(io: Io, dir: Io.Dir) error{ Canceled, Bad }!bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn spawned(io: Io) error{ Canceled, Busy }!void { _ = io.concurrent(task, .{}) catch return error.Busy; }
        \\fn own(io: Io) error{Late}!void { _ = io; }
        \\fn called(io: Io) error{ Canceled, Bad }!bool { own(io) catch return false; return true; }
    , "");
}

test "an else that takes the error is read as a catch: answered, or returned as another (#428)" {
    try expectDropped(
        \\const KeyError = error{InvalidKey};
        // No wait, under a set written out: a value, and another error.
        \\pub fn held(io: Io, dir: Io.Dir, key: []const u8) KeyError!bool { if (dir.access(io, key, .{})) { return true; } else |_| { return false; } }
        \\fn probe(io: Io, dir: Io.Dir) error{FileSystem}!void { if (dir.access(io, "a", .{})) |_| {} else |err| switch (err) { error.FileNotFound => {}, else => return error.FileSystem } }
        \\fn home(io: Io, dir: Io.Dir) error{NoHome}!Io.Dir { return if (dir.openDir(io, "~", .{})) |d| d else |_| return error.NoHome; }
        // A wait, in any function.
        \\fn turn(m: *Io.Mutex, io: Io) bool { if (m.lock(io)) |_| { return true; } else |_| return false; }
        \\fn locked(m: *Io.Mutex, io: Io) !void { if (m.lock(io)) |_| {} else |_| return error.Busy; }
    ,
        \\2:114 dir.access answered: return false
        \\3:93 dir.access mapped: return error.FileSystem
        \\4:97 dir.openDir mapped: return error.NoHome
        \\5:75 m.lock answered: return false
        \\6:64 m.lock mapped: return error.Busy
        \\
    );
}

test "not reported: no wait answered with a value where no set is written out, or one that may hold Canceled; an else that keeps the cancel or returns nothing (#428)" {
    try expectDropped(
        \\const std = @import("std");
        // A value, with nothing written that rules Canceled out.
        \\pub fn there(io: Io, dir: Io.Dir, key: []const u8) bool { dir.access(io, key, .{}) catch return false; return true; }
        \\fn inferred(io: Io, dir: Io.Dir) !bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn elsewhere(io: Io, dir: Io.Dir) Io.Dir.AccessError!bool { dir.access(io, "a", .{}) catch return false; return true; }
        // Under a set written out: a task's own function, Canceled named, re-armed, computed.
        \\fn start(io: Io, dir: Io.Dir) !void { _ = try io.concurrent(task, .{ io, dir }); }
        \\fn task(io: Io, dir: Io.Dir) error{Bad}!bool { dir.access(io, "a", .{}) catch return false; return true; }
        \\fn named(io: Io, dir: Io.Dir) error{Bad}!bool { dir.access(io, "a", .{}) catch |err| switch (err) { error.Canceled => return false, else => return true }; return true; }
        \\fn rearmed(io: Io, dir: Io.Dir) error{Bad}!bool { dir.access(io, "a", .{}) catch { io.recancel(); return false; }; return true; }
        \\fn computed(io: Io, dir: Io.Dir, s: *S) error{Bad}!bool { dir.access(io, "a", .{}) catch return s.fallback; return true; }
        // An else: the same function with no set written, a plain value, a branch that leaves nothing, and one that keeps the cancel.
        \\pub fn thereElse(io: Io, dir: Io.Dir, key: []const u8) bool { if (dir.access(io, key, .{})) { return true; } else |_| { return false; } }
        \\fn canceled(io: Io) error{Bad}!bool { const was = if (io.sleep(.fromSeconds(1), .awake)) |_| false else |_| true; return was; }
        \\fn falls(io: Io, dir: Io.Dir) error{Bad}!void { if (dir.access(io, "a", .{})) |_| {} else |_| {} }
        \\fn keeps(m: *Io.Mutex, io: Io) error{Canceled}!bool { if (m.lock(io)) |_| { return true; } else |err| switch (err) { error.Canceled => |e| return e } }
        \\fn value(io: Io, ok: anyerror!bool) error{Bad}!bool { _ = io; if (ok) |v| { return v; } else |_| { return false; } }
    , "");
}

test "not reported: a null every caller ends its task on (#287)" {
    try expectDropped(
        \\fn start(io: Io, q: *Q, fx: *Fx) !void {
        \\    _ = try io.concurrent(looped, .{q});
        \\    _ = try io.concurrent(returned, .{q});
        \\    _ = try io.concurrent(broke, .{q});
        \\    try fx.spawn(spawned, .{q});
        \\}
        \\const Q = struct {
        \\    io: Io, mutex: Io.Mutex, wake: Io.Condition, done: Io.Event, item: ?u32,
        \\    fn next(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\};
        \\fn looped(q: *Q) void { defer q.done.set(q.io); while (q.next()) |item| use(item); }
        \\fn b(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn returned(q: *Q) void { while (true) { const item = b(q) orelse return; use(item); } }
        \\fn c(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn broke(q: *Q) usize { var n: usize = 0; outer: while (true) { const item = c(q) orelse break; n += item; } return n; }
        \\fn d(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch { q.misses += 1; return null; }; return q.item; }
        \\fn spawned(q: *Q) void { while (d(q)) |item| { use(item); } }
    , "");
}

test "not reported: such a null, where another function or a local has the name (#534)" {
    try expectDropped(
        \\fn start(io: Io, q: *Q) !void { _ = try io.concurrent(run, .{q}); }
        \\const Q = struct { fn job(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; } };
        \\const List = struct { fn job(l: *List) ?u32 { return l.first; } };
        \\fn run(q: *Q) void { while (true) { const job = q.job() orelse return; use(job); } }
        \\fn first(l: *List) ?u32 { return l.job(); }
    , "");
}

test "a null a caller goes on past, or that callers elsewhere may (#287)" {
    try expectDropped(
        \\fn start(io: Io, q: *Q) !void {
        \\    _ = try io.concurrent(retried, .{q});
        \\    _ = try io.concurrent(skipped, .{q});
        \\    _ = try io.concurrent(after, .{q});
        \\    _ = try io.concurrent(deferred, .{q});
        \\    _ = try io.concurrent(otherwise, .{q});
        \\    _ = try io.concurrent(inner, .{q});
        \\    _ = try io.concurrent(dropped, .{q});
        \\    _ = try io.concurrent(shown, .{q});
        \\    _ = try io.concurrent(taken, .{q});
        \\    _ = try io.concurrent(ticks, .{q});
        \\    _ = try io.concurrent(lastWait, .{q});
        \\    _ = try io.concurrent(leftWait, .{q});
        \\    _ = try io.concurrent(logged, .{q});
        \\    plain(q);
        \\}
        \\fn a(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn retried(q: *Q) void { while (true) { while (a(q)) |item| use(item); } }
        \\fn b(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn skipped(q: *Q) void { while (true) { const item = b(q) orelse continue; use(item); } }
        \\fn c(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn after(q: *Q) void { while (c(q)) |item| use(item); q.io.sleep(.fromSeconds(1), .awake) catch {}; }
        \\fn d(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn deferred(q: *Q) void { defer q.done.wait(q.io) catch {}; while (d(q)) |item| use(item); }
        \\fn e(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn otherwise(q: *Q) void { while (e(q)) |item| use(item) else q.retry(); }
        \\fn f(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn inner(q: *Q) void { while (true) { while (true) { const item = f(q) orelse break; use(item); } } }
        \\fn g(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn dropped(q: *Q) void { while (true) _ = g(q); }
        \\fn h(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn plain(q: *Q) void { while (h(q)) |item| use(item); }
        \\pub fn i(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn shown(q: *Q) void { while (i(q)) |item| use(item); }
        \\fn j(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\const later = &j;
        \\fn taken(q: *Q) void { while (j(q)) |item| use(item); }
        \\fn k(q: *Q) bool { q.wake.wait(q.io, &q.mutex) catch return false; return true; }
        \\fn ticks(q: *Q) void { while (k(q)) {} }
        \\fn m(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn n(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn lastWait(q: *Q) Io.Cancelable!void { while (n(q)) |item| use(item); return q.done.wait(q.io); }
        \\fn o(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn leftWait(q: *Q) Io.Cancelable!void { while (true) { const item = o(q) orelse return q.done.wait(q.io); use(item); } }
        \\fn p(q: *Q) ?u32 { q.wake.wait(q.io, &q.mutex) catch return null; return q.item; }
        \\fn logged(q: *Q) void { while (p(q)) |item| use(item); q.report(); }
    ,
        \\17:48 q.wake.wait answered: return null
        \\19:48 q.wake.wait answered: return null
        \\21:48 q.wake.wait answered: return null
        \\23:48 q.wake.wait answered: return null
        \\25:48 q.wake.wait answered: return null
        \\27:48 q.wake.wait answered: return null
        \\29:48 q.wake.wait answered: return null
        \\31:48 q.wake.wait answered: return null
        \\33:52 q.wake.wait answered: return null
        \\35:48 q.wake.wait answered: return null
        \\38:48 q.wake.wait answered: return false
        \\40:48 q.wake.wait answered: return null
        \\41:48 q.wake.wait answered: return null
        \\43:48 q.wake.wait answered: return null
        \\45:48 q.wake.wait answered: return null
        \\
    );
}

test "any Io call returned as another error in a set written out without Canceled (#271)" {
    try expectDropped(
        \\fn load(io: Io, gpa: Allocator) error{ OutOfMemory, Bad }![]u8 { return Io.Dir.cwd().readFileAlloc(io, "a", gpa, .unlimited) catch |err| switch (err) { error.OutOfMemory => error.OutOfMemory, else => error.Bad }; }
        \\fn reload(b: *Bundle, gpa: Allocator, io: Io, now: Io.Timestamp) error{ OutOfMemory, Unavailable }!void { b.rescan(gpa, io, now) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return error.Unavailable }; }
        \\const LoadError = error{Unreadable};
        \\fn named(io: Io, dir: Io.Dir) LoadError!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unreadable; }
        \\const Store = struct { io: Io, dir: Io.Dir, const Error = error{Missing}; fn open(s: *Store) Error!void { s.dir.access(s.io, "a", .{}) catch return error.Missing; } };
        \\fn paused(io: Io) error{Timeout}!void { return io.sleep(.fromSeconds(1), .awake) catch error.Timeout; }
    ,
        \\1:126 Io.Dir.cwd().readFileAlloc mapped: return error.Bad
        \\2:130 b.rescan mapped: return error.Unavailable
        \\4:85 dir.openFile mapped: return error.Unreadable
        \\5:136 s.dir.access mapped: return error.Missing
        \\6:82 io.sleep mapped: return error.Timeout
        \\
    );
}

test "not reported: an Io call that is no wait, in a set that may hold Canceled, in a test, or concurrent (#271)" {
    try expectDropped(
        \\fn inferred(io: Io, dir: Io.Dir) !Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\const Mine = @import("mine.zig");
        \\fn merged(io: Io, dir: Io.Dir) (Mine.Cancelable || error{Missing})!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\fn elsewhere(io: Io, dir: Io.Dir) Io.File.OpenError!Io.File { return dir.openFile(io, "a", .{}) catch return error.FileNotFound; }
        \\const Alias = Io.File.OpenError;
        \\fn aliased(io: Io, dir: Io.Dir) Alias!Io.File { return dir.openFile(io, "a", .{}) catch return error.FileNotFound; }
        \\fn spawned(io: Io) error{Busy}!void { _ = io.concurrent(task, .{}) catch return error.Busy; }
        \\fn notReturned(io: Io, dir: Io.Dir) error{Missing}!void { const f = dir.openFile(io, "a", .{}) catch |err| switch (err) { else => error.Missing }; if (f) |file| file.close(io) else |_| {} }
        \\test "in a test" { _ = std.testing.io; _ = Io.Dir.cwd().openFile(std.testing.io, "a", .{}) catch return error.Missing; }
    , "");
}

test "a merge of sets known whole, none with Canceled, is a set written out (#425)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const Merged = error{SpoolFailed} || Allocator.Error;
        \\fn merged(file: Io.File, io: Io, bytes: []const u8) Merged!void { file.writePositionalAll(io, bytes, 0) catch return error.SpoolFailed; }
        \\fn written(file: Io.File, io: Io, bytes: []const u8) (error{SpoolFailed} || Allocator.Error)!void { file.writePositionalAll(io, bytes, 0) catch return error.SpoolFailed; }
        \\fn full(file: Io.File, io: Io, bytes: []const u8) (std.mem.Allocator.Error || error{SpoolFailed})!void { file.writePositionalAll(io, bytes, 0) catch return error.SpoolFailed; }
        \\const Plain = error{SpoolFailed};
        \\const Both = Plain || error{Late};
        \\const Three = (Both || Allocator.Error) || error{Full};
        \\const Again = Three;
        \\fn again(file: Io.File, io: Io, bytes: []const u8) Again!void { file.writePositionalAll(io, bytes, 0) catch return error.SpoolFailed; }
    ,
        \\4:105 file.writePositionalAll mapped: return error.SpoolFailed
        \\5:139 file.writePositionalAll mapped: return error.SpoolFailed
        \\6:144 file.writePositionalAll mapped: return error.SpoolFailed
        \\11:103 file.writePositionalAll mapped: return error.SpoolFailed
        \\
    );
}

test "a set named through the type of the file that declares it is a set written out (#566)" {
    try expectDropped(
        \\const Allocator = @import("std").mem.Allocator;
        \\const Extractor = struct {
        \\    const Error = error{ Unavailable, OutOfMemory };
        \\    const Inner = struct { const Error = error{Late}; };
        \\    fn open(dir: Io.Dir, io: Io) Extractor.Error!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unavailable; }
        \\};
        \\fn merged(dir: Io.Dir, io: Io) (Extractor.Error || Allocator.Error)!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unavailable; }
        \\fn exists(dir: Io.Dir, io: Io) Extractor.Error!bool { dir.access(io, "a", .{}) catch return false; return true; }
        // One the type does not declare, one of a type another file declares, and one a type names of another file.
        \\const Far = @import("far.zig");
        \\const Near = struct { const Error = Far.Error; };
        \\fn missing(dir: Io.Dir, io: Io) Extractor.Missing!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unavailable; }
        \\fn far(dir: Io.Dir, io: Io) Far.Error!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unavailable; }
        \\fn near(dir: Io.Dir, io: Io) Near.Error!Io.File { return dir.openFile(io, "a", .{}) catch return error.Unavailable; }
    ,
        \\5:94 dir.openFile mapped: return error.Unavailable
        \\7:113 dir.openFile mapped: return error.Unavailable
        \\8:80 dir.access answered: return false
        \\
    );
}

test "not reported: a merge with a part that may hold Canceled: from elsewhere, not std's, a call, or names that go round (#425)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const Other = @import("other.zig").Error;
        \\fn elsewhere(io: Io, dir: Io.Dir) (error{Missing} || Other)!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\const Pool = @import("pool.zig").Allocator;
        \\fn pooled(io: Io, dir: Io.Dir) (error{Missing} || Pool.Error)!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\fn generic(io: Io, dir: Io.Dir) (error{Missing} || Errors(Io.File))!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        // A name the file does not declare: a parameter's.
        \\fn given(comptime E: type, io: Io, dir: Io.Dir) E!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
        \\const Round = Around || error{Missing};
        \\const Around = Round;
        \\fn round(io: Io, dir: Io.Dir) Round!Io.File { return dir.openFile(io, "a", .{}) catch return error.Missing; }
    , "");
}

test "an Io inside an argument, a struct literal or a helper's result, and a callee declared to return Canceled (#426)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Io = std.Io;
        \\const Client = struct { const Options = struct { io: Io, host: []const u8 }; const InitError = error{ TlsAlert, EndOfStream } || Io.Cancelable; fn init(o: Options) InitError!Client { try o.io.checkCancel(); return .{}; } };
        \\fn options(io: Io, host: []const u8) Client.Options { return .{ .io = io, .host = host }; }
        \\pub fn inLiteral(io: Io, host: []const u8) error{TlsFailed}!Client { return Client.init(.{ .io = io, .host = host }) catch return error.TlsFailed; }
        \\pub fn inHelper(io: Io, host: []const u8) error{TlsFailed}!Client { return Client.init(options(io, host)) catch |err| { log(err); return error.TlsFailed; }; }
        // Declared to return Canceled, by a name, a type's name or in the signature, with no Io in sight.
        \\pub fn held(c: *Conn) error{TlsFailed}!Client { return Client.init(c.options) catch return error.TlsFailed; }
        \\fn shake(c: *Conn) Client.InitError!void { _ = c; }
        \\pub fn byType(c: *Conn) error{Down}!void { return shake(c) catch return error.Down; }
        \\fn listed(c: *Conn) error{ Canceled, Refused }!void { _ = c; }
        \\pub fn byList(c: *Conn) error{Down}!void { return listed(c) catch return error.Down; }
        // A callee nothing shows: a struct with an Io among its fields, a helper given one.
        \\pub fn other(s: *Server, host: []const u8) error{Down}!void { tls.connect(.{ .host = host, .io = s.io }) catch return error.Down; }
        \\pub fn built(s: *Server, host: []const u8) error{Down}!void { tls.connect(s.options(s.io, host)) catch return error.Down; }
        // Dropped in a task's loop, as a call passed `io` is.
        \\fn worker(c: *Conn) void { while (true) { shake(c) catch {}; } }
        \\fn start(io: Io, c: *Conn) void { _ = io.concurrent(worker, .{c}) catch return; }
    ,
        \\5:118 Client.init mapped: return error.TlsFailed
        \\6:107 Client.init mapped: return error.TlsFailed
        \\7:79 Client.init mapped: return error.TlsFailed
        \\9:60 shake mapped: return error.Down
        \\11:61 listed mapped: return error.Down
        \\12:106 tls.connect mapped: return error.Down
        \\13:98 tls.connect mapped: return error.Down
        \\14:52 shake catch {}
        \\
    );
}

test "not reported: no Io in the argument, a helper given none, two calls deep, or a callee with no Canceled written (#426)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Io = std.Io;
        // A callee of the file's own whose set, written out, has no Canceled (#295), whatever rides in its argument.
        \\fn dial(o: Options) error{Refused}!void { _ = o; }
        \\pub fn a(io: Io) error{Down}!void { dial(.{ .io = io }) catch return error.Down; }
        // A struct with no Io, a helper given none, and an Io two calls deep.
        \\pub fn b(host: []const u8) error{Down}!void { tls.connect(.{ .host = host }) catch return error.Down; }
        \\pub fn c(host: []const u8) error{Down}!void { tls.connect(options(host)) catch return error.Down; }
        \\pub fn d(io: Io, host: []const u8) error{Down}!void { tls.connect(wrap(options(io, host))) catch return error.Down; }
        // A set inferred shows nothing, and `cancel` and `await` are the task's own result.
        \\fn inferred(c: *Conn) !void { _ = c; }
        \\pub fn e(c: *Conn) error{Down}!void { inferred(c) catch return error.Down; }
        \\const Job = struct { fn cancel(j: *Job) Io.Cancelable!void { _ = j; } fn await(j: *Job) Io.Cancelable!void { _ = j; } };
        \\pub fn f(j: *Job) error{Down}!void { j.cancel() catch return error.Down; j.await() catch return error.Down; }
        // A Cancelable that is not std's, and the function's own set inferred.
        \\const Mine = struct { const Cancelable = error{Stopped}; };
        \\fn mine(c: *Conn) Mine.Cancelable!void { _ = c; }
        \\pub fn g(c: *Conn) error{Down}!void { mine(c) catch return error.Down; }
        \\fn shake(c: *Conn) Io.Cancelable!void { _ = c; }
        \\pub fn h(c: *Conn) !void { shake(c) catch return error.Down; }
    , "");
}

test "not reported: a callee of the file's own whose error set, written out, has no Canceled (#295)" {
    try expectDropped(
        \\const ConnectError = error{ ConnectionRefused, ConnectionTimedOut };
        \\fn connect(io: Io, port: u16) ConnectError!u32 { _ = io; return port; }
        \\pub fn open(io: Io, port: u16) error{CannotOpen}!u32 { return connect(io, port) catch return error.CannotOpen; }
        \\fn inline_(io: Io) error{Refused}!u32 { _ = io; return 1; }
        \\fn viaInline(io: Io) error{Down}!u32 { return inline_(io) catch return error.Down; }
        \\const Conn = struct { io: Io, fn dial(c: *Conn, io: Io) error{Refused}!void { _ = c; _ = io; } fn start(c: *Conn) error{Down}!void { c.dial(c.io) catch return error.Down; } };
        \\fn sleep(io: Io, ms: u64) error{Timeout}!void { _ = io; _ = ms; }
        \\fn pause(io: Io) error{Late}!void { sleep(io, 5) catch return error.Late; }
        \\fn lock(io: Io) error{Busy}!void { _ = io; }
        \\fn held(io: Io) bool { lock(io) catch return false; return true; }
        // A merge known whole is written out too (#425).
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\fn fill(io: Io, gpa: Allocator) (error{Refused} || Allocator.Error)!u32 { _ = io; _ = gpa; return 1; }
        \\fn viaMerge(io: Io, gpa: Allocator) error{Down}!u32 { return fill(io, gpa) catch return error.Down; }
    , "");
}

test "not reported: dropped in a task's loop, or in what it calls there, with no Canceled in the callee's set (#563)" {
    try expectDropped(
        \\const E = error{Bad};
        \\const Client = struct { const Error = error{Down} || E; };
        \\fn step(io: Io) E!void { _ = io; }
        \\fn dial(io: Io) Client.Error!void { _ = io; }
        \\fn helper(io: Io) void { step(io) catch {}; dial(io) catch {}; }
        \\fn task(io: Io) void { while (true) { step(io) catch {}; dial(io) catch continue; helper(io); } }
        \\fn start(io: Io) !void { _ = try io.concurrent(task, .{io}); }
        \\fn sleep(io: Io) E!void { _ = io; }
        \\fn poll(io: Io) void { while (true) sleep(io) catch {}; }
    , "");
}

test "a handler that switches over every error the call has, and names no Canceled, shows that it has none (#563)" {
    try expectDropped(
        \\const lib = @import("lib");
        \\fn all(io: Io) error{OutOfMemory}![]const u8 { return lib.read(io) catch |err| { switch (err) { error.NoHome => {}, error.OutOfMemory => return error.OutOfMemory } return ""; }; }
        \\fn waited(io: Io) bool { lib.sleep(io) catch |err| { log(switch (err) { error.Late, error.Early => 1 }); return false; }; return true; }
        // An `else`, which takes a cancel with the rest; a switch on something else; and one on some of the errors.
        \\fn some(io: Io) error{OutOfMemory}![]const u8 { return lib.read(io) catch |err| { switch (err) { error.NoHome => {}, else => log(err) } return ""; }; }
        \\fn other(io: Io, mode: Mode) error{OutOfMemory}![]const u8 { return lib.read(io) catch |err| { switch (mode) { .a => log(err), .b => {} } return ""; }; }
        \\fn narrowed(io: Io) error{OutOfMemory}![]const u8 { return lib.read(io) catch |err| { switch (err) { error.A, error.B => |e| switch (e) { error.A => {}, error.B => {} }, else => {} } return ""; }; }
    ,
        \\4:69 lib.read answered: return ""
        \\5:82 lib.read answered: return ""
        \\6:73 lib.read answered: return ""
        \\
    );
}

/// Runs the rule over `sources`, each a path and its source, checked
/// together as one run checks them, and compares one line per finding, as
/// `expectDropped` with the path before it. One that does not parse is
/// among those checked, and not checked itself.
fn expectDroppedAcross(sources: []const [2][:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summaries = try arena.alloc(unrun.Summary, sources.len);
    const texts = try arena.alloc(?[:0]const u8, sources.len);
    for (sources, summaries, texts) |file, *summary, *text| {
        var tree = try Ast.parse(gpa, file[1], .{});
        defer tree.deinit(gpa);
        summary.* = try unrun.summarize(gpa, arena, try std.Io.Dir.path.resolveAlloc(arena, &.{file[0]}), &tree);
        text.* = file[1];
    }
    var resolver: unrun.Resolver = try .init(arena, summaries);
    var files: errors.Files = try .init(arena, texts);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (sources, 0..) |file, f| {
        var tree = try Ast.parse(gpa, file[1], .{});
        defer tree.deinit(gpa);
        if (tree.errors.len > 0) continue;
        var findings: std.ArrayList(Finding) = .empty;
        try check(arena, try .init(arena, &tree), &findings, .{ .files = &files, .resolver = &resolver, .file = f });
        std.mem.sort(Finding, findings.items, {}, Finding.before);
        for (findings.items) |finding| {
            const loc = report.location(file[1], finding.offset);
            const c = finding.detail.cancel;
            try out.writer.print("{s}:{d}:{d} {s} {s}\n", .{ file[0], loc.line + 1, loc.column + 1, c.callee, c.handler });
        }
    }
    try expect.findings(@src(), expected, out.written());
}

const paths_source =
    \\const std = @import("std");
    \\const sets = @import("sets.zig");
    \\pub const PathError = error{ NoHome, Unreadable, OutOfMemory };
    \\pub fn read(io: std.Io) PathError![]const u8 { _ = io; return ""; }
    \\pub fn inferred(io: std.Io) ![]const u8 { _ = io; return ""; }
    \\pub fn listed(io: std.Io) (PathError || std.Io.Cancelable)![]const u8 { _ = io; return ""; }
    \\pub fn merged(io: std.Io) (PathError || std.mem.Allocator.Error)![]const u8 { _ = io; return ""; }
    \\pub fn third(io: std.Io) sets.Bad![]const u8 { _ = io; return ""; }
    \\pub fn thirdOf(io: std.Io) (sets.Of.Error || sets.Bad)![]const u8 { _ = io; return ""; }
    \\pub fn thirdCanceled(io: std.Io) (sets.Bad || sets.Stop)![]const u8 { _ = io; return ""; }
    \\pub fn round(io: std.Io) sets.Round![]const u8 { _ = io; return ""; }
    \\pub fn system(io: std.Io) std.Io.File.OpenError![]const u8 { _ = io; return ""; }
    \\pub const Store = struct {
    \\    const Error = PathError;
    \\    pub fn read(s: *Store, io: std.Io) Store.Error![]const u8 { _ = s; _ = io; return ""; }
    \\    pub fn load(s: *Store, io: std.Io) ![]const u8 { _ = s; _ = io; return ""; }
    \\};
    \\
;

const sets_source =
    \\const std = @import("std");
    \\const paths = @import("paths.zig");
    \\pub const Bad = error{Bad};
    \\pub const Stop = std.Io.Cancelable;
    \\pub const Of = struct { pub const Error = error{ Worse, Worst }; };
    \\pub const Round = Around;
    \\const Around = Round;
    \\
;

test "not reported: a callee of another file checked whose error set, written out, has no Canceled (#563)" {
    try expectDroppedAcross(&.{
        .{ "src/paths.zig", paths_source },
        .{ "src/sets.zig", sets_source },
        .{
            "src/main.zig",
            \\const paths = @import("paths.zig");
            \\const read = paths.read;
            \\const Store = paths.Store;
            \\fn a(io: Io) error{Down}![]const u8 { return paths.read(io) catch return ""; }
            \\fn b(io: Io) error{Down}![]const u8 { return paths.merged(io) catch return error.Down; }
            \\fn c(io: Io) error{Down}![]const u8 { return paths.third(io) catch return error.Down; }
            \\fn d(io: Io) error{Down}![]const u8 { return paths.thirdOf(io) catch return error.Down; }
            \\fn e(io: Io) error{Down}![]const u8 { return read(io) catch return error.Down; }
            // A method, the type written as the file's own name for it, or through the import.
            \\fn f(io: Io, s: *Store) error{Down}![]const u8 { return s.read(io) catch return error.Down; }
            \\fn g(io: Io, s: paths.Store) error{Down}![]const u8 { return s.read(io) catch return error.Down; }
            // A function of this file whose set is another's.
            \\fn own(io: Io) paths.PathError!void { _ = io; }
            \\fn h(io: Io) error{Down}!void { return own(io) catch return error.Down; }
            // Dropped in a task's loop.
            \\fn task(io: Io, s: *Store) void { while (true) { _ = paths.read(io) catch {}; _ = s.read(io) catch continue; } }
            \\fn start(io: Io, s: *Store) !void { _ = try io.concurrent(task, .{ io, s }); }
            \\
        },
    }, "");
}

test "a callee of another file that may return Canceled, or that nothing shows (#563)" {
    try expectDroppedAcross(&.{
        .{ "src/paths.zig", paths_source },
        .{ "src/sets.zig", sets_source },
        .{ "src/broken.zig", "pub fn read(io: Io) error{Bad}!void { _ = io; }\nconst broken = ;\n" },
        .{
            "src/main.zig",
            \\const paths = @import("paths.zig");
            \\const broken = @import("broken.zig");
            \\const lib = @import("lib");
            \\fn a(io: Io) error{Down}![]const u8 { return paths.inferred(io) catch return error.Down; }
            \\fn b(io: Io) error{Down}![]const u8 { return paths.listed(io) catch return error.Down; }
            \\fn c(io: Io) error{Down}![]const u8 { return paths.thirdCanceled(io) catch return error.Down; }
            \\fn d(io: Io) error{Down}![]const u8 { return paths.round(io) catch return error.Down; }
            \\fn e(io: Io) error{Down}![]const u8 { return paths.system(io) catch return error.Down; }
            \\fn f(io: Io, s: *paths.Store) error{Down}![]const u8 { return s.load(io) catch return error.Down; }
            // A function the file does not have, one of a file that does not parse, and one of a module.
            \\fn g(io: Io) error{Down}![]const u8 { return paths.missing(io) catch return error.Down; }
            \\fn h(io: Io) error{Down}!void { broken.read(io) catch return error.Down; }
            \\fn i(io: Io) error{Down}!void { lib.read(io) catch return error.Down; }
            \\
        },
    },
        \\src/main.zig:4:65 paths.inferred return error.Down
        \\src/main.zig:5:63 paths.listed return error.Down
        \\src/main.zig:6:70 paths.thirdCanceled return error.Down
        \\src/main.zig:7:62 paths.round return error.Down
        \\src/main.zig:8:63 paths.system return error.Down
        \\src/main.zig:9:74 s.load return error.Down
        \\src/main.zig:10:64 paths.missing return error.Down
        \\src/main.zig:11:49 broken.read return error.Down
        \\src/main.zig:12:46 lib.read return error.Down
        \\
    );
}

test "not reported: a callee, or its set, of a file imported by path that is not checked (#563)" {
    try expectDroppedAcross(&.{.{
        "src/main.zig",
        \\const paths = @import("paths.zig");
        \\const Store = @import("Store.zig");
        \\fn a(io: Io) error{Down}![]const u8 { return paths.read(io) catch return ""; }
        \\fn b(io: Io, s: *Store) error{Down}![]const u8 { return s.read(io) catch return error.Down; }
        \\fn own(io: Io) (paths.PathError || error{Bad})!void { _ = io; }
        \\fn c(io: Io) error{Down}!void { own(io) catch return error.Down; }
        // A part that names Canceled tells, whatever the other is.
        \\fn both(io: Io) (paths.PathError || error{Canceled})!void { _ = io; }
        \\fn d(io: Io) error{Down}!void { both(io) catch return error.Down; }
        \\
    }},
        \\src/main.zig:8:42 both return error.Down
        \\
    );
}

test "a callee of the file's own whose error set may hold Canceled (#295)" {
    try expectDropped(
        \\fn inferred(io: Io) !u32 { _ = io; return 1; }
        \\fn a(io: Io) error{Bad}!u32 { return inferred(io) catch return error.Bad; }
        \\fn listed(io: Io) error{ Canceled, Refused }!u32 { _ = io; return 1; }
        \\fn b(io: Io) error{Bad}!u32 { return listed(io) catch return error.Bad; }
        \\fn any(io: Io) anyerror!u32 { _ = io; return 1; }
        \\fn c(io: Io) error{Bad}!u32 { return any(io) catch return error.Bad; }
        \\fn merged(io: Io) (Io.Cancelable || error{Refused})!u32 { _ = io; return 1; }
        \\fn d(io: Io) error{Bad}!u32 { return merged(io) catch return error.Bad; }
        // Names that go round, which show nothing.
        \\const Round = Around;
        \\const Around = Round;
        \\fn round(io: Io) Round!u32 { _ = io; return 1; }
        \\fn e(io: Io) error{Bad}!u32 { return round(io) catch return error.Bad; }
    ,
        \\2:51 inferred mapped: return error.Bad
        \\4:49 listed mapped: return error.Bad
        \\6:46 any mapped: return error.Bad
        \\8:49 merged mapped: return error.Bad
        \\12:48 round mapped: return error.Bad
        \\
    );
}

test "a callee with no name: no wait, but an Io call all the same (#288)" {
    try expectDropped(
        \\fn indexed(io: Io) error{Timeout}!void { steps[0](io) catch return error.Timeout; }
        \\fn picked(io: Io) error{Timeout}!void { pick()(io) catch return error.Timeout; }
        \\fn inferred(io: Io, f: *const fn (Io) Io.Cancelable!void) !void { f.*(io) catch return error.Timeout; }
        \\fn answered(io: Io) bool { steps[0](io) catch return false; return true; }
        \\fn start(io: Io) !void { _ = try io.concurrent(task, .{io}); }
        \\fn task(io: Io) void { while (true) steps[0](io) catch {}; }
    ,
        \\1:55 steps[0] mapped: return error.Timeout
        \\2:52 pick() mapped: return error.Timeout
        \\6:50 steps[0] catch {}
        \\
    );
}

test "a wait dropped in a loop of a function given its Io, task or not (#427)" {
    try expectDropped(
        \\const std = @import("std");
        \\const Io = std.Io;
        \\pub fn sleep(io: Io, ms: u32) Io.Cancelable!void { try io.sleep(.fromMilliseconds(ms), .awake); }
        \\pub fn waitStd(io: Io, busy: *Busy) void { while (busy.load(.acquire) > 0) io.sleep(.fromMilliseconds(10), .awake) catch {}; }
        \\pub fn waitWrapped(io: Io, busy: *Busy) void { while (busy.load(.acquire) > 0) sleep(io, 10) catch {}; }
        \\pub fn turn(io: Io) error{Overloaded}!void { var left: u32 = 3; while (gate.running >= gate.at_once) { if (left == 0) return error.Overloaded; left -= 1; gate.ended.waitTimeout(io, &gate.mutex, .{}) catch {}; } }
        \\fn retry(io: Io, conn: *Conn) !void { for (0..3) |n| { if (conn.send()) return; io.sleep(.fromMilliseconds(n), .awake) catch continue; } }
        \\fn worded(gpa: Allocator, io: Io) void { _ = gpa; while (true) io.sleep(.fromMilliseconds(1), .awake) catch |_| {}; }
        // A task's own loop is reported once.
        \\fn worker(io: Io) void { while (true) io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        \\fn start(io: Io) !void { _ = try io.concurrent(worker, .{io}); }
    ,
        \\4:116 io.sleep catch {}
        \\5:94 sleep catch {}
        \\6:200 gate.ended.waitTimeout catch {}
        \\7:120 io.sleep catch continue
        \\8:103 io.sleep catch |_| {}
        \\9:78 io.sleep catch {}
        \\
    );
}

test "not reported: a wait dropped in a loop by a function with an Io of its own, in a defer, in a test, once, or no wait (#427)" {
    try expectDropped(
        \\const std = @import("std");
        // A thread's own Io, a test's, and a test.
        \\fn run(self: *Worker) void { while (!self.done) self.io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        \\fn poll(count: u32) void { while (tally.load() < count) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        \\test "polls" { const io = std.testing.io; while (true) io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        // Given its Io: once, in a defer, a call that is no wait, and a handler that leaves.
        \\fn once(io: Io) void { io.sleep(.fromMilliseconds(1), .awake) catch {}; }
        \\fn leaving(io: Io) void { while (true) { defer io.sleep(.fromMilliseconds(1), .awake) catch {}; } }
        \\fn reads(io: Io, dir: Dir) void { while (true) dir.deleteTree(io, "x") catch {}; }
        \\fn handles(io: Io) void { while (true) io.sleep(.fromMilliseconds(1), .awake) catch return; }
        // A wait of the file's own whose set, written out, has no Canceled (#295).
        \\fn lock(io: Io) error{Busy}!void { _ = io; }
        \\fn spin(io: Io) void { while (true) lock(io) catch {}; }
    , "");
}

test "not reported: outside tasks and their loops, cancel and await, defer, handlers that do something" {
    // Nothing here is handed to `async` or `concurrent`, so nothing is a
    // task, and the call is no wait (#427).
    try expectDropped(
        \\fn worker(io: Io, dir: Dir) void { while (true) dir.deleteTree(io, "x") catch {}; }
    , "");
    try expectDropped(
        \\fn start(io: Io) !void { _ = try io.concurrent(task, .{io}); }
        \\fn task(io: Io, f: *Future, dir: Dir, list: *List) !void {
        \\    io.sleep(.fromMilliseconds(1), .awake) catch {};
        \\    while (true) {
        \\        _ = f.cancel(io) catch {};
        \\        f.await(io) catch {};
        \\        defer io.sleep(.fromMilliseconds(1), .awake) catch {};
        \\        errdefer dir.deleteTree(io, "x") catch {};
        \\        io.sleep(.fromMilliseconds(1), .awake) catch return;
        \\        io.sleep(.fromMilliseconds(1), .awake) catch |err| return err;
        \\        io.sleep(.fromMilliseconds(1), .awake) catch { log("slept badly"); };
        \\        list.append(gpa, 1) catch {};
        \\        const Inner = struct { fn f(i: Io) void { while (true) i.sleep(.fromMilliseconds(1), .awake) catch {}; } };
        \\        _ = Inner;
        \\    }
        \\}
    , "");
}

test "a task is looked up by its path, with two functions of its name (#482)" {
    try expectDropped(
        \\const Server = struct {
        \\    fn run(io: Io, f: Io.File) void { while (true) f.writeStreamingAll(io, "x") catch {}; }
        \\};
        \\const Client = struct {
        \\    fn run(c: *Client, io: Io, f: Io.File) void { _ = c; for (0..3) |_| f.writeStreamingAll(io, "y") catch {}; }
        \\};
        \\pub fn start(io: Io, f: Io.File, c: *Client) !void { var t = try io.concurrent(Server.run, .{ io, f }); defer t.cancel(io); c.run(io, f); }
    ,
        \\2:81 f.writeStreamingAll catch {}
        \\
    );
}

test "not reported: a task no telling which of two functions is (#482)" {
    try expectDropped(
        \\const Server = struct {
        \\    fn run(io: Io, f: Io.File) void { while (true) f.writeStreamingAll(io, "x") catch {}; }
        \\};
        \\const Client = struct {
        \\    fn run(io: Io, f: Io.File) void { while (true) f.writeStreamingAll(io, "x") catch {}; }
        \\};
        \\pub fn start(io: Io, f: Io.File) !void { _ = try io.concurrent(other.run, .{ io, f }); }
    , "");
}

//! What zigvet reports, and how it writes it. The text form is
//! `path:line:col: <rule>: <message>`, then the fix hint on its own line,
//! each on one however many the code it quotes is on (quoted.zig).
//! An allow comment that suppresses nothing has `allow` in the rule's place,
//! and a parse error `error`. For CI the same reports can be written as
//! GitHub Actions workflow commands or as JSON.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const quoted = @import("quoted.zig");

/// Every rule, by the one lowercase word that names it in reports and in
/// allow comments.
pub const Rule = enum { escape, alias, cancel, fit, refill, owner, kept, torn, twice, sweep, unlock, wipe, freed, grow, copy, flush, cached, unrun, leak, hoard, positional, race, wrap, narrow, counter, opath, tail, buckets, handed, hollow, remainder, parsed, orphan, nameless, gone, capped, lenient, unclosed, stale, unset, skipped, moot, unseen, shallow, mixed, untested, unequal, digits, backward, lost, seeded, overrun, shifted };

/// Where a value made on the stack leaves the function that made it, or,
/// for `outer_local` and `branch_local`, the turn of the loop or the
/// branch of the `if` that made it.
pub const Sink = enum {
    @"return",
    field,
    global,
    out_param,
    /// A local declared outside the loop whose capture it points into.
    outer_local,
    /// A local that outlives the `if` whose capture it points into (#270).
    branch_local,
    /// A local that outlives the block of the local it points into (#278).
    block_local,
    /// A list or map that outlives the turn of the loop, through a call
    /// that keeps what it is given: `list.append(gpa, entry.path)` (#386).
    container,
    /// The same, keeping stack memory made in the turn:
    /// `list.append(gpa, &.{ x, y })` (#410).
    turn_container,
    /// A list or map reached through a parameter, which outlives the
    /// function, keeping a temporary: `out.append(gpa, &.{ x, y })` (#411).
    outward_container,

    pub fn text(sink: Sink) []const u8 {
        return switch (sink) {
            .out_param => "out param",
            .outer_local => "outer local",
            .branch_local => "branch local",
            .block_local => "block local",
            .turn_container => "turn container",
            .outward_container => "outward container",
            else => @tagName(sink),
        };
    }
};

pub const Finding = struct {
    /// The byte in the source the report points at.
    offset: usize,
    /// One line on how to fix it.
    hint: []const u8,
    detail: Detail,

    pub const Detail = union(enum) {
        escape: Escape,
        alias: Alias,
        cancel: Cancel,
        fit: Fit,
        refill: Refill,
        owner: Owner,
        kept: Kept,
        torn: Torn,
        twice: Twice,
        sweep: Sweep,
        unlock: Unlock,
        wipe: Wipe,
        freed: Freed,
        grow: Grow,
        copy: Copy,
        flush: Flush,
        cached: Cached,
        unrun: Unrun,
        leak: Leak,
        hoard: Hoard,
        positional: Positional,
        race: Race,
        wrap: Wrap,
        narrow: Narrow,
        counter: Counter,
        opath: Opath,
        tail: Tail,
        buckets: Buckets,
        handed: Handed,
        hollow: Hollow,
        remainder: Remainder,
        parsed: Parsed,
        orphan: Orphan,
        nameless: Nameless,
        gone: Gone,
        capped: Capped,
        lenient: Lenient,
        unclosed: Unclosed,
        stale: Stale,
        unset: Unset,
        skipped: Skipped,
        moot: Moot,
        unseen: Unseen,
        shallow: Shallow,
        mixed: Mixed,
        untested: Untested,
        unequal: Unequal,
        digits: Digits,
        backward: Backward,
        lost: Lost,
        seeded: Seeded,
        overrun: Overrun,
        shifted: Shifted,
        allow: Allow,
    };

    pub const Escape = struct {
        /// What is made on the stack, such as "anonymous array".
        what: []const u8,
        /// The name of the function it leaves.
        function: []const u8,
        sink: Sink,
        /// The local it is stored to, for `Sink.outer_local`.
        local: []const u8 = "",
        /// For `Sink.container`, `Sink.turn_container` and
        /// `Sink.outward_container`: the call that keeps it, as written
        /// (`list.append`). For `Sink.container`,
        /// also the walker or iterator that lends it
        /// (`walker`), and whether that frees it on `deinit()`, as a
        /// walker does.
        via: []const u8 = "",
        lender: []const u8 = "",
        frees: bool = false,
    };

    pub const Seeded = struct {
        /// `random.uintLessThan(usize, 1000)`
        draw: []const u8,
        /// The function whose data the seed names.
        function: []const u8,
        /// Whether it stores that through a parameter, and does not return
        /// it.
        writes: bool,
        /// Whether the draw is of an index std draws as a `usize`.
        index: bool,
        /// How many more such draws there are for it.
        others: usize,
    };

    pub const Overrun = union(enum) {
        vector: ToVector,
        numbers: OfVectors,
    };

    /// A few bytes taken for a vector.
    pub const ToVector = struct {
        /// `@ptrCast(dst[0..8])`
        cast: []const u8,
        /// `@Vector(8, u8)`
        vector: []const u8,
        /// The bytes the vector's lanes hold.
        held: u64,
        /// Those Zig's own x86_64 backend moves for it.
        moved: u64,
        use: Use,

        pub const Use = enum {
            /// What `bytesToValue` gives: loaded, with no pointer to it.
            value,
            /// A pointer read through, and never stored to.
            loads,
            stores,
            /// A pointer to many of them, or a slice.
            steps,
        };
    };

    /// Vectors with padding taken for their numbers.
    pub const OfVectors = struct {
        /// `@ptrCast(points)`
        cast: []const u8,
        /// `@Vector(2, f32)`
        vector: []const u8,
        /// The bytes a vector's lanes hold.
        held: u64,
        /// Those from one to the next, to LLVM and to Zig's own x86_64
        /// backend.
        apart: u64,
        apart_own: u64,
        /// What their bytes are given to, `writeAll`; null for a pointer to
        /// their numbers.
        to: ?[]const u8,
    };

    pub const Lost = struct {
        /// The call that adds, as written: `r.refs.attachments.append`.
        callee: []const u8,
        /// How its failure is dropped: `catch {}`.
        handler: []const u8,
        /// What it adds to: `r.refs.attachments`.
        place: []const u8,
        function: []const u8,
        /// The function that could return the error, and the line it calls
        /// this one on. Null where this one could.
        caller: ?struct { name: []const u8, line: usize },
    };

    pub const Alias = struct {
        /// What the element reads, as written.
        read: []const u8,
        /// Where the initializer is stored, as written.
        target: []const u8,
        /// What an earlier element stored that the read overlaps.
        stored: []const u8,
    };

    pub const Cancel = struct {
        /// The Io call, as written: `io.sleep`.
        callee: []const u8,
        /// What drops its error, as written: `catch {}`.
        handler: []const u8,
        /// The error a handler returns in place of whatever the call
        /// returned, as written: `error.Timeout`. Empty for an error
        /// dropped (#238).
        mapped: []const u8 = "",
        /// The value a handler returns in its place, as written: `false`.
        /// Empty unless it is a value (#284).
        answer: []const u8 = "",
        /// Whether the call is a wait. One that is not, answered with a
        /// value, finished no wait, and is not said to have (#428).
        wait: bool = true,
    };

    pub const Fit = struct {
        /// The call that prints, as written: `std.fmt.bufPrint`.
        callee: []const u8,
        /// The replacement field that prints the number, as written: `{d}`.
        placeholder: []const u8,
        /// The number's type as the file writes it: `f64`, `u128`. Null
        /// for an anytype parameter or a field of one, whose type the
        /// caller picks.
        number: ?[]const u8,
        /// The number, as written.
        value: []const u8,
        /// The most bytes it can print in.
        need: u64,
        /// The most bytes the whole call can print, what is compared with
        /// `capacity`: the format string's literal text and every number
        /// fit can size, at its longest. `need` when it is the only thing
        /// the line prints.
        line: u64,
        /// The buffer, as written: `&buf`.
        buffer: []const u8,
        /// How many bytes the buffer holds.
        capacity: u64,
    };

    pub const Refill = struct {
        /// The place freed, as written: `self.items`.
        place: []const u8,
        /// What can fail before it is refilled, as written: `gpa.alloc`.
        fails: []const u8,
    };

    pub const Owner = struct {
        /// The function that frees the argument when it fails, as written:
        /// `self.keep`.
        callee: []const u8,
        /// The argument, a name.
        argument: []const u8,
    };

    pub const Kept = struct {
        /// The name the errdefer frees.
        name: []const u8,
        /// What holds it after the store, as written: `self.names`.
        holder: []const u8,
        /// What fails after the store: `self.sizes.append fails`, or
        /// `it returns error.Busy`.
        fails: []const u8,
    };

    pub const Torn = struct {
        /// The optional or union the initializer is built in, as written:
        /// `self.pending`.
        place: []const u8,
        /// What can fail inside it, as written: `self.gpa.dupe`.
        fails: []const u8,
    };

    pub const Twice = struct {
        /// The call written out by hand, as written: `gpa.destroy(conn)`.
        call: []const u8,
        /// What fails after it, for an errdefer's: `it returns
        /// error.BadConfig`, or `self.spawn fails`. Empty for a defer's,
        /// which runs however its block is left.
        fails: []const u8,
    };

    pub const Sweep = struct {
        /// The list the loop walks, as written: `self.queue`.
        list: []const u8,
        /// What can fail in the loop, as written: `self.send`.
        fails: []const u8,
        /// What empties the list after the loop, as written.
        reset: []const u8,
    };

    pub const Unlock = struct {
        /// What is locked, as written: `self.mutex`.
        lock: []const u8,
        /// What can fail before the unlock, as written: `self.flush`, or
        /// `error.Closed`.
        fails: []const u8,
    };

    pub const Wipe = struct {
        /// The local wiped, as written: `secret`.
        local: []const u8,
    };

    pub const Freed = struct {
        /// What is returned, as written: `list.items`, or for a parse
        /// `std.json.parseFromSlice(...)`.
        returned: []const u8,
        /// The deferred call that frees it, as written: `list.deinit(gpa)`.
        release: []const u8,
        /// The `const` that holds it until the `return`, if one does:
        /// `parsed`.
        through: []const u8 = "",
        /// For a parse, the input its strings can point into, as written:
        /// `json`.
        borrowed: []const u8 = "",
        /// For a method's result, what ties it to what is freed, as the
        /// message reads: "`finish`'s doc comment ties to `call`".
        owner: []const u8 = "",
        /// For a reset in a loop (#356), the arena reset, as written:
        /// `arena`. Then `release` is the reset, `arena.reset(.free_all)`,
        /// and `returned` what the loop walks, `try words(a)`.
        arena: []const u8 = "",
        /// For a reset in a loop, the line of what the loop walks, from 1.
        line: usize = 0,
    };

    pub const Grow = struct {
        /// The call that can move the memory, as written: `list.append`.
        call: []const u8,
        /// What it can move, quoted: "`list.items`", or "`map`'s entries".
        moved: []const u8,
        /// The local that points into it, or empty for a `for` over it.
        pointer: []const u8,
        /// A reader's buffer, whose bytes move and have others read over
        /// their old place, rather than being freed (#188).
        rebased: bool = false,
        /// The method that grows the list, when `pointer` names a method
        /// whose doc says the slice it returns stays valid (#189).
        grower: []const u8 = "",
        /// When `call` is of a function of the file's own, the call that
        /// grows the list, in it or in one it hands the list on to, as
        /// written there: `s.items.append` (#273).
        through: []const u8 = "",
        /// The function `through` is in, when it is not the one called.
        function: []const u8 = "",
        /// The argument that says a function the file does not declare can
        /// grow the list: `&out` (#540).
        handed: []const u8 = "",
        /// What points into the list in the statement `call` is in, and is
        /// worked out before `call` runs (#540). `pointer` is empty then.
        early: ?Early = null,

        pub const Early = struct {
            /// As written: `out.items`.
            text: []const u8,
            role: Role,
            /// What it is an argument of, or is called on it: `put`.
            called: []const u8 = "",

            pub const Role = enum { argument, receiver, target, value };
        };
    };

    pub const Copy = struct {
        /// The interface copied, as written: `aw.writer`.
        interface: []const u8,
        /// What its methods find from its address, as written: `aw`.
        parent: []const u8,
    };

    pub const Flush = struct {
        /// The writer, as declared: `fw`.
        writer: []const u8,
        /// The buffer it collects in, as written: `&buf`.
        buffer: []const u8,
        /// The flush another way out has, as written, when the finding is
        /// a `return` that leaves without one: `w.flush()`. Empty for a
        /// writer never flushed (#424).
        flushed: []const u8 = "",
    };

    pub const Cached = struct {
        /// The directory listed, the path asked after, or the program
        /// run, as written: `"test"`.
        path: []const u8,
        shape: Shape,
        /// For `fed` and `fed_dir`, why the run is cached: its output is
        /// kept, and not that it is checked.
        kept: bool = false,

        pub const Shape = enum {
            /// Listed to decide what to build.
            listed,
            /// Walked, with a dependency on it but on none under it.
            walked,
            /// Asked whether it is there (#240).
            probed,
            /// Run while configuring (#344).
            ran,
            /// A variable of the environment read while configuring
            /// (#433): `path` is its name, as written.
            read,
            /// Given as a plain string to a run step Zig caches (#434).
            fed,
            /// A directory of the build root given to one: it is cached
            /// by its path.
            fed_dir,
        };
    };

    pub const Unrun = struct {
        /// How many tests the file has at the top level.
        tests: usize,
        /// For a test step whose root file holds no test (#432), in the
        /// build script: that file, as the script names it. Empty for a
        /// file whose tests never run.
        root: []const u8 = "",
    };

    pub const Leak = struct {
        /// The local left unreleased: `stmt`.
        local: []const u8,
        /// Its release by hand, as written: `stmt.finalize()`.
        release: []const u8,
        /// What can fail before it, as written: `stmt.bind`, or
        /// `error.Closed`.
        fails: []const u8,
    };

    pub const Hoard = struct {
        /// The call that takes the memory, as written: `seen.append`.
        call: []const u8,
        /// The allocator it takes it from, as written at the call:
        /// `std.heap.page_allocator`, or `gpa`.
        allocator: []const u8,
        /// The fuzz target the call is in, by name.
        target: []const u8,
    };

    pub const Positional = struct {
        /// A writer on stdout or stderr, or a reader on stdin.
        kind: Kind,
        /// The call that makes it, as written up to its arguments:
        /// `std.Io.File.stdout().writer(...)`, `.init(...)`.
        call: []const u8,
        /// `stdout` or `stderr` for a writer, `stdin` for a reader.
        stream: []const u8,
        /// What makes a streaming one instead: `writerStreaming`.
        fix: []const u8,

        pub const Kind = enum { reader, writer };
    };

    pub const Race = struct {
        /// The read that copies the global, as written: `registry == null`,
        /// `if (registry) |r|`.
        read: []const u8,
        /// The container-level optional it copies: `registry`.
        global: []const u8,
        /// The field of its payload other threads change atomically, as a
        /// path from the payload: `mutex`, `inner.count`.
        field: []const u8,
        /// That field's type, as written: `std.Io.Mutex`.
        field_type: []const u8,
    };

    pub const Wrap = struct {
        /// The comparison that tests for wraparound, as written:
        /// `end < off.*`.
        check: []const u8,
        /// The sum it tests, as written: `off.* + n`.
        sum: []const u8,
    };

    pub const Narrow = struct {
        /// The sum or product, as written: `offset + 4`.
        expression: []const u8,
        /// Its narrow operand, as written: `offset`.
        operand: []const u8,
        /// The operand's type, as written: `u16`.
        type: []const u8,
        /// The first value of the operand at which it overflows, when the
        /// constant reads as a number.
        overflows_at: ?u64,
        /// What widens it.
        into: Into = .index,

        /// For a call's argument, `use` is where the function takes the
        /// operand alone for a length or an offset, as written:
        /// `hsd.slice(len)`, `@as(u64, len)`, `buf[0..len]`.
        pub const Into = union(enum) {
            /// A slice's bound or an index, which takes a `usize`.
            index,
            /// A parameter of a function the file declares, declared
            /// wider: `ensure`, `amt` and `usize` for `amt: usize`.
            parameter: struct { function: []const u8, name: []const u8, type: []const u8, use: []const u8 },
            /// An argument of a call the file does not declare: `hsd.ensure`.
            argument: struct { callee: []const u8, use: []const u8 },
            /// A place declared wider that the sum is stored in: `sum` and
            /// `u32` for `const sum: u32 = a + 1;`, `self.num` for an
            /// assignment to a field declared `u32`.
            place: struct { name: []const u8, type: []const u8 },
            /// A field declared wider that a struct initializer gives the
            /// sum: `num` and `u32` for `.num = 1 + n` with `num: u32`.
            field: struct { name: []const u8, type: []const u8 },
            /// A call that names the wider type its value is to have:
            /// `std.mem.writeInt` and `u32` for
            /// `std.mem.writeInt(u32, out, 48000 * n, .little)`.
            named: struct { callee: []const u8, type: []const u8 },
        };
    };

    pub const Counter = struct {
        /// The counter, as written: `level`.
        counter: []const u8,
        /// Its type, as written: `u8`.
        type: []const u8,
        /// The `@min` call that gives it that type, as written, when none
        /// is (#516).
        typed_by: ?[]const u8 = null,
        /// The loop's test of it against a `.len`, as written:
        /// `level < line.len`.
        check: []const u8,
        /// The `.len`, as written: `line.len`.
        len: []const u8,
        /// The step that overflows, as written: `level += 1`.
        step: []const u8,
        /// The largest value its type holds: 255.
        max: u64,
    };

    pub const Opath = struct {
        /// The directory, as written: `d`, or `tmp.dir` for a `tmpDir`'s.
        dir: []const u8,
        use: Use,
        /// The call that needs its descriptor, as written:
        /// `as_file.sync(io)`.
        call: []const u8,
        /// The call that hands it to the function of the file that makes
        /// `call`, as written: `syncDir(io, slots)`. Empty when the
        /// function that opens it makes the call.
        handed: []const u8 = "",
        /// That function's name: `syncDir`.
        helper: []const u8 = "",

        /// What is done with the directory that an O_PATH descriptor
        /// refuses.
        pub const Use = enum { listed, synced, permissions, owner };
    };

    pub const Tail = struct {
        /// The modifier, as written: `.always_tail`.
        modifier: []const u8,
        /// What is called, as written: `rest`, or for a long callee its
        /// last name and `...`.
        callee: []const u8,
    };

    pub const Buckets = struct {
        /// The map, as written: `s.map`.
        map: []const u8,
        /// The insert that assumes room: `putAssumeCapacity`.
        insert: []const u8,
    };

    pub const Handed = struct {
        /// The local the errdefer frees: `url`.
        name: []const u8,
        /// The call that stores it, as written: `Pending.make`.
        callee: []const u8,
        /// The release a later errdefer makes, as written: `p.destroy`.
        release: []const u8,
        /// What fails with both armed: `gpa.alloc fails`.
        fails: []const u8,
    };

    pub const Hollow = struct {
        /// The optional given an undefined payload, as written: `dst.*`.
        place: []const u8,
        /// The payload's type, as written: `[]const u8`; null when the
        /// whole optional is given `undefined`.
        payload: ?[]const u8,
        /// What unwraps it after: `dst.*.?`, `if (dst.*)`.
        unwrap: []const u8,
        /// Whether the payload's type is a generic function's, which keeps
        /// its null in the payload only for some types.
        generic: bool,
    };

    pub const Remainder = struct {
        /// The subtraction, as written: `t - @divFloor(t, 86400) * 86400`,
        /// or `us - days * per_day` when the division is a local's.
        expression: []const u8,
        /// What is divided, as written: `t`.
        dividend: []const u8,
        /// What it is divided by, as written: `86400`.
        divisor: []const u8,
    };

    pub const Parsed = struct {
        /// The sum or difference, as written: `now_s - at`.
        expression: []const u8,
        /// Its parsed operand, as written: `at`.
        operand: []const u8,
        /// The type `parseInt` was asked for, as written: `i64`.
        type: []const u8,
    };

    pub const Orphan = struct {
        /// The call that makes the allocation, as written: `gpa.dupe`.
        made: []const u8,
        /// What can fail after it is made, as written: `list.append`.
        fails: []const u8,
        /// Made as an element of an initializer, where a later element
        /// is what fails (#237), not as a call's own argument.
        initializer: bool = false,
    };

    pub const Nameless = struct {
        /// The value named, as written: `code`.
        value: []const u8,
        /// Its type, an enum left open with `_`, as written: `Code`.
        type: []const u8,
        /// Named by a `{t}` in a format string, not by `@tagName` itself.
        placeholder: bool,
    };

    pub const Gone = struct {
        /// The read, as written: `s.id`.
        read: []const u8,
        /// What it reads through, as written: `s`.
        place: []const u8,
        /// The release before it, as written: `s.destroy()`.
        release: []const u8,
        /// The release's line, from 1.
        line: usize,
    };

    pub const Capped = union(enum) {
        /// Past what the narrow type of a `@min` call holds.
        min: OnMin,
        /// Below zero, from a `@max` call, which is unsigned (#574).
        max: OnMax,

        pub const OnMin = struct {
            /// The arithmetic, as written: `2 * @min(h.*, 11)`.
            expression: []const u8,
            /// The `@min` call, as written: `@min(h.*, 11)`.
            call: []const u8,
            /// Its first argument that is not a constant: `h.*`.
            operand: []const u8,
            /// The local the arithmetic is on, when it is not straight on the
            /// call: a `const` set to the call with no type written, which
            /// takes the call's type (#350).
            local: ?[]const u8 = null,
            /// The bits of the call's type: 4 for `u4`.
            bits: u16,
            /// The most the call can return: 11.
            largest: u64,
            /// The least the call returns for which the arithmetic is past its
            /// type: 8.
            from: u64,
            /// Whether that arithmetic is a shift, which drops bits in every
            /// build mode rather than overflowing.
            shifted: bool,
            /// An operand taken at the least it can be, when one is: `from` is
            /// then the most the overflow can wait for (#365).
            least: ?Least = null,

            pub const Least = struct {
                /// The operand, as written: `@sizeOf(Info)`.
                operand: []const u8,
                /// The least it can be, where the target or padding can make
                /// it more: 6.
                value: u64,
            };
        };

        pub const OnMax = struct {
            /// The arithmetic, as written: `@max(len, 1) - 16`.
            expression: []const u8,
            /// The `@max` call, as written: `@max(len, 1)`.
            call: []const u8,
            /// The local the arithmetic is on, when it is not straight on the
            /// call: one set to the call with no type written.
            local: ?[]const u8 = null,
            /// The least the call returns for which the arithmetic does not
            /// overflow: 16.
            enough: u64,
        };
    };

    pub const Lenient = struct {
        /// The call's callee, as written: `std.fmt.parseInt`.
        callee: []const u8,
        /// The text it reads, as written: `header_value`.
        text: []const u8,
        /// What the text is, by the name that says so.
        field: Field,
        /// Whether the call takes a sign, as `parseInt` does: then `+5` and
        /// `-0` get through as well as `0_5`, which `parseUnsigned` also
        /// takes.
        signed: bool,

        pub const Field = enum {
            /// Digits alone (RFC 9110).
            content_length,
            /// Hex digits alone, read in base 16 (RFC 9112).
            chunk_size,
            /// Two hex digits after `%` (RFC 3986).
            percent_escape,
            /// Digits alone after `&#` (XML 1.0).
            char_ref,
            /// Hex digits alone after `&#x` (XML 1.0).
            hex_char_ref,
            /// Two digits of a date or a time between separators: a month,
            /// a day, an hour, a minute or a second (RFC 3339).
            date_time,
            /// Four digits of a date beside a `-`: a year (RFC 3339).
            year,
            /// A field of a time split on `:`, of no fixed width: an hour,
            /// a minute or a second (RFC 3339).
            split_time,
        };
    };

    pub const Unclosed = struct {
        /// The local the handle is opened into: `file`.
        local: []const u8,
        /// The method that opens it: `openFile`.
        opener: []const u8,
        /// Whether it is opened once a turn of a loop.
        looped: bool,
    };

    pub const Stale = struct {
        /// The allocator local copied: `arena`.
        local: []const u8,
        /// What uses the original after the copy, as written: `keysOf(a)`.
        use: []const u8,
        /// What it uses it through: `a`, or `arena.allocator()`.
        through: []const u8,
        /// An `ArenaAllocator`, not a `FixedBufferAllocator`.
        arena: bool,
    };

    pub const Unset = struct {
        /// The local `create` made: `t`. Or the array made undefined.
        local: []const u8,
        /// The type it made, as written: `Thing`.
        made: []const u8 = "",
        /// The first field with a default never set through it, and the
        /// default as written.
        field: []const u8 = "",
        default: []const u8 = "",
        /// How many more fields with a default are never set.
        more: usize = 0,
        /// For an array read after the call that was to fill it failed
        /// (#435): that call's function, as written. Empty otherwise.
        filler: []const u8 = "",
    };

    pub const Moot = struct {
        /// The saturating operation, as written: `found -| 1`.
        expression: []const u8,
        /// Its operator: `-|`, `-|=`, `+|` or `+|=`.
        operator: []const u8,
        /// The test that rules its saturating case out, as written:
        /// `found != 0` of the assert, `found == 0` of
        /// `if (found == 0) unreachable;`.
        condition: []const u8,
        /// The assert's or the `if`'s line, from 1.
        line: usize,
        /// Whether it is `if (...) unreachable;` rather than an assert.
        unreachable_if: bool,
        /// Whether it saturates at its type's maximum (`+|`), not 0.
        up: bool,
    };

    pub const Shallow = struct {
        /// The name the box is held by: `t`.
        box: []const u8,
        /// The errdefer's release, as written: `gpa.destroy(t)`.
        release: []const u8,
        /// The function the fill called, as written: `Tree.build`.
        fill: []const u8,
        /// Where the fill stored, as written: `t.*`, `self.vx`.
        place: []const u8,
        /// What fails, as kept says it: `check fails`.
        fails: []const u8,
    };

    pub const Mixed = struct {
        /// The chain as Zig groups it: `(a | b) & c`.
        zig: []const u8,
        /// The same as C groups it: `a | (b & c)`.
        c: []const u8,
    };

    pub const Shifted = struct {
        /// The shift as Zig groups it: `(a - b) >> n`.
        zig: []const u8,
        /// The operator before it: `-`, `-%` or `-|`.
        minus: []const u8,
    };

    pub const Untested = struct {
        /// The optional the `if` unwraps, as written: `before`.
        optional: []const u8,
    };

    pub const Digits = struct {
        /// The step, as written: `n = n * 10 + (c - '0')`.
        step: []const u8,
        /// The number: `n`.
        number: []const u8,
        /// Its type, as written: `usize`.
        type: []const u8,
        /// The text the digits are read from, as written: `text`. Null for
        /// characters a call gives.
        text: ?[]const u8,
        /// The fewest digits that overflow the type: 20 for a `u64`. Null
        /// where the file does not show its width.
        from: ?u64,
    };

    pub const Backward = struct {
        /// The range, as written: `1..s.len`.
        range: []const u8,
        /// Its end: `s.len`, or `n` of `const n = s.len;`.
        end: []const u8,
        /// The slice whose length that is: `s`.
        slice: []const u8,
        /// Where it starts: 1.
        start: u64,
        /// How long the slice may be, which is less than that: 0.
        len: u64,
        /// The line of the call that hands a slice that short to the loop's
        /// function. Null for a function that the file does not call.
        line: ?usize,
    };

    pub const Unequal = struct {
        /// The function called: `expectEqual`.
        callee: []const u8,
        /// The argument that is an error, as written: `want`.
        err: []const u8,
        /// The one that is not: `parser.failure`.
        other: []const u8,
        /// Its type, as written: `?Error`.
        type: []const u8,
        /// Whether it may hold the same error: an optional of an error.
        both: bool,
    };

    pub const Unseen = struct {
        /// What is reported, as written: the `@hasDecl`, or a call of the
        /// generic function it is in.
        call: []const u8,
        /// What asks, as written: `@hasDecl`, or `std.meta.hasFn`.
        by: []const u8 = "@hasDecl",
        /// The declaration it names, which is not `pub`.
        name: []const u8,
        /// The declaration's line, from 1.
        line: usize,
        /// For a call of a generic function: the `@hasDecl` in it, as
        /// written, and its line.
        through: ?struct { check: []const u8, line: usize },
        /// For a function `std.json` asks its type for (#550), which is
        /// then what is reported: what becomes of the type's values.
        hook: ?enum { written, read } = null,
    };

    pub const Skipped = struct {
        /// The call the `errdefer` makes, as written: `std.debug.print`.
        /// For `unsaid`, what the `if` the `return` is under tests, as
        /// written: `dialect != .postgres`.
        call: []const u8,
        /// The `errdefer`'s line, from 1.
        line: usize = 0,
        /// Whether it logs an error, which the test runner counts a
        /// failure.
        fails: bool = false,
        /// A test that leaves by a bare `return` before it has tested
        /// anything, where it meant to skip (#439): no `errdefer` is in
        /// it.
        unsaid: bool = false,
    };

    /// An allow comment that suppresses nothing, and why.
    pub const Allow = union(enum) {
        /// Well formed, but nothing on the line below breaks the rule.
        stale: Rule,
        unknown_rule: []const u8,
        no_rule,
        no_reason,
        /// At the end of a line of code, where it applies to nothing.
        trailing,
    };

    /// Whether `a` is before `b` in the file, to sort by.
    pub fn before(_: void, a: Finding, b: Finding) bool {
        return a.offset < b.offset;
    }

    /// The rule an allow comment would name to suppress it. None for a
    /// report about an allow comment, which nothing can suppress.
    pub fn rule(finding: Finding) ?Rule {
        return switch (finding.detail) {
            .escape => .escape,
            .alias => .alias,
            .cancel => .cancel,
            .fit => .fit,
            .refill => .refill,
            .owner => .owner,
            .kept => .kept,
            .torn => .torn,
            .twice => .twice,
            .sweep => .sweep,
            .unlock => .unlock,
            .wipe => .wipe,
            .freed => .freed,
            .grow => .grow,
            .copy => .copy,
            .flush => .flush,
            .cached => .cached,
            .unrun => .unrun,
            .leak => .leak,
            .hoard => .hoard,
            .positional => .positional,
            .race => .race,
            .wrap => .wrap,
            .narrow => .narrow,
            .counter => .counter,
            .opath => .opath,
            .tail => .tail,
            .buckets => .buckets,
            .handed => .handed,
            .hollow => .hollow,
            .remainder => .remainder,
            .parsed => .parsed,
            .orphan => .orphan,
            .nameless => .nameless,
            .gone => .gone,
            .capped => .capped,
            .lenient => .lenient,
            .unclosed => .unclosed,
            .stale => .stale,
            .unset => .unset,
            .skipped => .skipped,
            .moot => .moot,
            .unseen => .unseen,
            .shallow => .shallow,
            .mixed => .mixed,
            .untested => .untested,
            .unequal => .unequal,
            .digits => .digits,
            .backward => .backward,
            .lost => .lost,
            .seeded => .seeded,
            .overrun => .overrun,
            .shifted => .shifted,
            .allow => null,
        };
    }
};

/// Where byte `offset` of `source` is, counted as `Ast.tokenLocation`
/// counts: lines and columns from 0, a column a byte.
pub fn location(source: []const u8, offset: usize) Ast.Location {
    var from_the_top: Locator = .{ .source = source };
    return from_the_top.at(offset);
}

/// `location` for one place after another of a file: each is counted on
/// from the line of the one before, so the findings of a file, in source
/// order, cost one reading of the file and not one each (#420). A place
/// before the last is counted again from the top.
pub const Locator = struct {
    source: []const u8,
    /// The line last asked for, counted from 0, and where it starts.
    line: usize = 0,
    line_start: usize = 0,
    /// Where that line ends; null before any is asked for.
    line_end: ?usize = null,

    pub fn at(l: *Locator, offset: usize) Ast.Location {
        const source = l.source;
        if (offset < l.line_start) l.* = .{ .source = source };
        const end = l.line_end orelse std.mem.findScalarPos(u8, source, l.line_start, '\n') orelse source.len;
        l.line_end = end;
        if (offset > end) {
            // On a later line. What lies between starts with the newline
            // that ends this one.
            const between = source[end..offset];
            l.line += std.mem.count(u8, between, "\n");
            l.line_start = end + (std.mem.findScalarLast(u8, between, '\n') orelse 0) + 1;
            l.line_end = std.mem.findScalarPos(u8, source, offset, '\n') orelse source.len;
        }
        return .{ .line = l.line, .column = offset - l.line_start, .line_start = l.line_start, .line_end = l.line_end.? };
    }
};

/// Every rule's name, for a message that lists them.
const rule_names = names: {
    var names: []const u8 = "";
    for (std.enums.values(Rule)) |r| names = names ++ (if (names.len > 0) ", " else "") ++ @tagName(r);
    break :names names;
};

/// What a lenient call takes beyond digits, for its field, unsigned and
/// signed (`parseUnsigned` takes a `_` between digits, `parseInt` a sign
/// too), what one of them reads as, and what the message calls them.
const LenientForms = struct { taken: []const u8, example: []const u8, them: []const u8 };

const lenient_forms = forms: {
    var table: [@typeInfo(Finding.Lenient.Field).@"enum".field_names.len][2]LenientForms = undefined;
    table[@backingInt(Finding.Lenient.Field.content_length)] = .{
        .{ .taken = "`0_5`", .example = "", .them = "it" },
        .{ .taken = "`+5`, `0_5` and `-0`", .example = "", .them = "them" },
    };
    table[@backingInt(Finding.Lenient.Field.chunk_size)] = table[@backingInt(Finding.Lenient.Field.content_length)];
    table[@backingInt(Finding.Lenient.Field.percent_escape)] = .{
        .{ .taken = "`+5` and `-0`", .example = "`%+5` reads as byte 5 and `%-0` as a NUL", .them = "them" },
        .{ .taken = "`+5` and `-0`", .example = "`%+5` reads as byte 5 and `%-0` as a NUL", .them = "them" },
    };
    table[@backingInt(Finding.Lenient.Field.char_ref)] = .{
        .{ .taken = "`0_65`", .example = "`&#0_65;` reads as `A`", .them = "it" },
        .{ .taken = "`+65`, `0_65` and `-0`", .example = "`&#+65;` reads as `A` and `&#-0;` as a NUL", .them = "them" },
    };
    table[@backingInt(Finding.Lenient.Field.hex_char_ref)] = .{
        .{ .taken = "`4_1`", .example = "`&#x4_1;` reads as `A`", .them = "it" },
        .{ .taken = "`+41`, `4_1` and `-0`", .example = "`&#x+41;` reads as `A` and `&#x-0;` as a NUL", .them = "them" },
    };
    // Two digits read with `parseUnsigned` are not reported: no room for
    // a `_` between digits.
    table[@backingInt(Finding.Lenient.Field.date_time)] = .{
        .{ .taken = "`+1` and `-0`", .example = "`2026-+1-05` reads as January 5 and `T-0:00` as midnight", .them = "them" },
        .{ .taken = "`+1` and `-0`", .example = "`2026-+1-05` reads as January 5 and `T-0:00` as midnight", .them = "them" },
    };
    table[@backingInt(Finding.Lenient.Field.year)] = .{
        .{ .taken = "`2_26`", .example = "`2_26-01-01` reads as the year 226", .them = "it" },
        .{ .taken = "`+226` and `2_26`", .example = "`+226-01-01` and `2_26-01-01` read as the year 226", .them = "them" },
    };
    // A field of a split has no width to leave `_` out.
    table[@backingInt(Finding.Lenient.Field.split_time)] = .{
        .{ .taken = "`0_5`", .example = "`9:0_5` reads as 9:05", .them = "it" },
        .{ .taken = "`+9`, `0_5` and `-0`", .example = "`+9:0_5` reads as 9:05 and `-0:00` as midnight", .them = "them" },
    };
    break :forms table;
};

/// A lenient finding's message.
fn writeLenient(w: *Writer, l: Finding.Lenient) Writer.Error!void {
    const f = lenient_forms[@backingInt(l.field)][@intFromBool(l.signed)];
    switch (l.field) {
        .content_length => try w.print("`{s}` reads `{s}`, a Content-Length, and takes {s} as well as digits, where it is digits alone (RFC 9110): a reader that refuses {s} or reads {s} otherwise, a proxy in front of an HTTP server, frames the same bytes as another message", .{ l.callee, l.text, f.taken, f.them, f.them }),
        .chunk_size => try w.print("`{s}` reads `{s}`, a chunk size, and takes {s} as well as hex digits, where it is hex digits alone (RFC 9112): a reader that refuses {s} or reads {s} otherwise, a proxy in front of an HTTP server, frames the same bytes as another message", .{ l.callee, l.text, f.taken, f.them, f.them }),
        .percent_escape => try w.print("`{s}` reads `{s}`, a percent-escape, and takes {s} as well as two hex digits, where it is two hex digits alone (RFC 3986): {s}, where a URL reader that refuses {s} reads the name, password or path otherwise", .{ l.callee, l.text, f.taken, f.example, f.them }),
        .char_ref => try w.print("`{s}` reads `{s}`, a character reference, and takes {s} as well as digits, where it is digits alone (XML 1.0): {s}, where a parser that refuses {s}, as XML has it, reads the document otherwise", .{ l.callee, l.text, f.taken, f.example, f.them }),
        .hex_char_ref => try w.print("`{s}` reads `{s}`, a character reference, and takes {s} as well as hex digits, where it is hex digits alone (XML 1.0): {s}, where a parser that refuses {s}, as XML has it, reads the document otherwise", .{ l.callee, l.text, f.taken, f.example, f.them }),
        .date_time => try w.print("`{s}` reads `{s}`, two digits of a date or a time, and takes {s} as well as digits, where it is two digits alone (RFC 3339): {s}, where a reader that refuses {s}, as RFC 3339 has it, finds no time in the same text", .{ l.callee, l.text, f.taken, f.example, f.them }),
        .year => try w.print("`{s}` reads `{s}`, a year, and takes {s} as well as digits, where it is four digits alone (RFC 3339): {s}, where a reader that refuses {s}, as RFC 3339 has it, finds no time in the same text", .{ l.callee, l.text, f.taken, f.example, f.them }),
        .split_time => try w.print("`{s}` reads `{s}`, a field of a time split on `:`, and takes {s} as well as digits, where it is digits alone (RFC 3339): {s}, where a reader that refuses {s}, as RFC 3339 has it, finds no time in the same text", .{ l.callee, l.text, f.taken, f.example, f.them }),
    }
}

/// Adds the message alone to `text`, on one line: no location, rule name
/// or hint.
pub fn appendMessage(text: *Writer.Allocating, finding: Finding) Writer.Error!void {
    const start = text.written().len;
    try writeMessage(&text.writer, finding);
    onOneLine(text, start);
}

/// Puts what `text` holds from `start` on one line.
fn onOneLine(text: *Writer.Allocating, start: usize) void {
    text.shrinkRetainingCapacity(start + quoted.oneLine(text.written()[start..]).len);
}

fn writeMessage(w: *Writer, finding: Finding) Writer.Error!void {
    switch (finding.detail) {
        .escape => |e| switch (e.sink) {
            .outer_local => try w.print("{s} made here leaves its turn of the loop through local '{s}'", .{
                e.what, e.local,
            }),
            .branch_local => try w.print("{s} made here leaves its branch of the if through local '{s}'", .{
                e.what, e.local,
            }),
            .block_local => try w.print("{s} made here leaves its block through local '{s}'", .{
                e.what, e.local,
            }),
            .container => try writeLent(w, e),
            .turn_container => try w.print("{s} made here is kept by `{s}` past its turn of the loop", .{
                e.what, e.via,
            }),
            .outward_container => try w.print("{s} made here leaves {s} through `{s}`", .{
                e.what, e.function, e.via,
            }),
            else => try w.print("{s} made here leaves {s} through {s}", .{
                e.what, e.function, e.sink.text(),
            }),
        },
        .alias => |a| try w.print("{s} read here, but the initializer is written straight into {s} and has already stored {s}", .{
            a.read, a.target, a.stored,
        }),
        .cancel => |c| try writeCancel(w, c),
        .fit => |f| try writeFit(w, f),
        .refill => |f| try w.print("`{s}` freed here still holds the freed memory if {s} fails before it is refilled", .{
            f.place, f.fails,
        }),
        .owner => |o| try w.print("{s} frees '{s}' itself when it fails, and an errdefer here frees it again", .{
            o.callee, o.argument,
        }),
        .kept => |k| try w.print("`{s}` freed here if {s}, but {s} already holds it", .{
            k.name, k.fails, k.holder,
        }),
        .torn => |t| try w.print("{s} is built in place, so if {s} fails it is left set over what was never made, and deinit frees it", .{
            t.place, t.fails,
        }),
        .twice => |t| try writeTwice(w, t),
        .sweep => |s| try w.print("freed here, but if {s} fails on a later turn, {s} still holds what earlier turns freed, since only `{s}` after the loop empties it", .{
            s.fails, s.list, s.reset,
        }),
        .unlock => |u| try w.print("{s} is locked here and left locked if {s} fails before it is unlocked", .{
            u.lock, u.fails,
        }),
        .wipe => |p| try w.print("nothing reads '{s}' after this `@memset`, so release builds drop it and what it held stays in memory", .{p.local}),
        .freed => |f| try writeFreed(w, f),
        .grow => |g| try writeGrow(w, g),
        .copy => |c| try w.print("copies `{s}`, whose methods find `{s}` from its address: the copy's first flush or refill reads what sits next to it as `{s}`", .{
            c.interface, c.parent, c.parent,
        }),
        .flush => |f| if (f.flushed.len > 0) try w.print("this `return` leaves with what was written through '{s}' still in `{s}`: `{s}` is on another way out, and the last of it is never written", .{
            f.writer, f.buffer, f.flushed,
        }) else try w.print("'{s}' keeps what is written through it in `{s}` until it is flushed, and nothing here flushes it or hands it on, so the last of it is never written", .{
            f.writer, f.buffer,
        }),
        .cached => |c| switch (c.shape) {
            .walked => try w.print("walks `{s}`, and `dependOnDirectoryContents` is not recursive, so a file added to a directory under it is not seen until something else changes the build", .{c.path}),
            .listed => try w.print("lists `{s}` to decide what to build, and nothing here tells Zig's configure cache, so a file added there is not seen until something else changes the build", .{c.path}),
            .probed => try w.print("asks whether `{s}` is there to decide what to build, and nothing here tells Zig's configure cache, so one made or removed later is not seen until something else changes the build", .{c.path}),
            .ran => try w.print("runs `{s}` while the build configures, and nothing here tells Zig's configure cache, so later builds reuse what it printed and do not run it until something else changes the build", .{c.path}),
            .read => try w.print("reads `{s}` from the environment while the build configures, and Zig's configure cache does not go by the environment, so later builds go on with the value this one saw until something else changes the build", .{c.path}),
            .fed, .fed_dir => try writeFed(w, c),
        },
        .unrun => |u| try writeUnrun(w, u),
        .leak => |l| try w.print("if {s} fails here, the function returns before `{s}` below, and '{s}' is never released", .{
            l.fails, l.release, l.local,
        }),
        .hoard => |h| try w.print("`{s}` takes memory from `{s}` that fuzz target '{s}' never gives back, so it piles up over every input, and the runner's leak check sees only std.testing.allocator", .{
            h.call, h.allocator, h.target,
        }),
        .positional => |p| switch (p.kind) {
            .writer => try w.print("`{s}` makes a positional writer on {s}: redirected to a file, it writes from byte 0 at a position of its own, over what else is written there (`> log 2>&1`, a shell's `echo`, `>>` on macOS)", .{
                p.call, p.stream,
            }),
            .reader => try w.print("`{s}` makes a positional reader on {s}: redirected from a file, it reads from byte 0 at a position of its own, so what was read from the file before it is read again (`{{ read -r header; prog; }} < input`)", .{
                p.call, p.stream,
            }),
        },
        .race => |r| try w.print("`{s}` copies all of `{s}` to read whether it is null, and `{s}` (`{s}`) with it: in Debug that copy is a plain read, a data race with the atomic writes other threads make to it", .{
            r.read, r.global, r.field, r.field_type,
        }),
        .wrap => |wr| try w.print("`{s}` tests whether `{s}` wrapped, but `+` does not wrap: an overflow panics in Debug and ReleaseSafe and is undefined in ReleaseFast, so the test is never true", .{
            wr.check, wr.sum,
        }),
        .narrow => |n| try writeNarrow(w, n),
        .counter => |c| try writeCounter(w, c),
        .opath => |o| try writeOpath(w, o),
        .tail => |t| try w.print("`@call({s}, {s}, ...)` is a tail call or a compile error, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, has no tail calls: every Debug build there fails, while LLVM's, on macOS and in every release mode, pass", .{ t.modifier, t.callee }),
        .buckets => |b| try w.print("`{s}.capacity()` counts buckets, and a hash map fills only its max load of them, 80% by default, before an insert must grow: tested as room for items, it says there is room when there is none, and {s} takes the map's `available` below zero, a panic in Debug and undefined behavior in ReleaseFast", .{ b.map, b.insert }),
        .handed => |h| try w.print("`{s}` freed here if {s}, and again by the errdefer's {s}, since {s} stored it in what {s} frees", .{ h.name, h.fails, h.release, h.callee, h.release }),
        .hollow => |h| try writeHollow(w, h),
        .parsed => |p| try w.print("`{s}` overflows for `{s}` at either end of {s}, and `{s}` is `parseInt`'s, any value the text holds, with nothing bounding it first: a panic in Debug and ReleaseSafe, a wrapped result in ReleaseFast, for whoever writes the text", .{ p.expression, p.operand, p.type, p.operand }),
        .orphan => |o| try writeOrphan(w, o),
        .nameless => |n| try writeNameless(w, n),
        .gone => |g| try w.print("`{s}` reads through `{s}` after `{s}` on line {d} released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since", .{ g.read, g.place, g.release, g.line }),
        .capped => |c| switch (c) {
            .min => |m| try writeCapped(w, m),
            .max => |m| try writeFloored(w, m),
        },
        .lenient => |l| try writeLenient(w, l),
        .unclosed => |u| try w.print("`{s}` is opened with `{s}` and never closed, returned, stored or handed on: {s} leaks a descriptor, and once enough are open an open fails with `error.ProcessFdQuotaExceeded`, far from here", .{ u.local, u.opener, if (u.looped) "each turn of the loop" else "each call" }),
        .stale => |s| try writeStale(w, s),
        .unset => |u| try writeUnset(w, u),
        .skipped => |s| try writeSkipped(w, s),
        .moot => |m| try writeMoot(w, m),
        .unseen => |u| try writeUnseen(w, u),
        .shallow => |s| try w.print("`{s}` frees the box `{s}` points to, not what `{s}` put in `{s}`: when {s} here, that leaks", .{ s.release, s.box, s.fill, s.place, s.fails }),
        .untested => |u| try w.print("nothing is expected when `{s}` is null: the `if` has no `else` and its body only expects, so the test passes with none of it run", .{u.optional}),
        .unequal => |u| try writeUnequal(w, u),
        .digits => |d| try writeDigits(w, d),
        .backward => |b| try writeBackward(w, b),
        .lost => |l| try writeLost(w, l),
        .seeded => |s| try writeSeeded(w, s),
        .overrun => |o| try writeOverrun(w, o),
        .mixed => |m| try w.print("Zig groups this as `{s}`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `{s}`", .{ m.zig, m.c }),
        .shifted => |s| try w.print("Zig groups this as `{s}`: a shift binds looser than `{s}`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it", .{ s.zig, s.minus }),
        .remainder => |r| try w.print("`{s}` is `@mod({s}, {s})` by hand, and its product overflows for `{s}` near its type's minimum, where `@mod` gives the answer: a panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast", .{ r.expression, r.dividend, r.divisor, r.dividend }),
        .allow => |a| try writeAllow(w, a),
    }
}

/// An allow comment's message: why it suppresses nothing.
fn writeAllow(w: *Writer, allow: Finding.Allow) Writer.Error!void {
    switch (allow) {
        .stale => |r| try w.print("suppresses nothing: no {t} finding on the line below it", .{r}),
        .unknown_rule => |name| try w.print("no rule named '{s}' (rules: {s})", .{ name, rule_names }),
        .no_rule => try w.writeAll("names no rule, so it suppresses nothing"),
        .no_reason => try w.writeAll("gives no reason, so it suppresses nothing"),
        .trailing => try w.writeAll("applies to the line below it, not its own line"),
    }
}

/// fit's message: the number, what it can need alone and, when the rest
/// of the format adds to it, with the rest, against what the buffer holds.
fn writeFed(w: *Writer, c: Finding.Cached) Writer.Error!void {
    const why: []const u8 = if (c.kept) "its output is kept" else "it is checked";
    const then: []const u8 = if (c.kept) "the build goes on with the old output" else "the check passes on what the last run saw";
    if (c.shape == .fed_dir) return w.print("this run is given the directory `{s}`, and {s}, so Zig caches it, by the directory's path and not by what is in it: a change to a file there does not run it again, and {s}", .{ c.path, why, then });
    try w.print("this run is given `{s}` as a plain string, and {s}, so Zig caches it by the inputs it was told of: a change to what is at the path does not run it again, and {s}", .{ c.path, why, then });
}

fn writeUnrun(w: *Writer, u: Finding.Unrun) Writer.Error!void {
    if (u.root.len > 0) return w.print("this tests `{s}`, a file with no test: a test binary's root is the test runner, so nothing of the file is analysed, and the step passes with \"All 0 tests passed\" whatever the file has come to hold", .{u.root});
    if (u.tests == 1) return w.writeAll("nothing the tests reach refers to this file, so its test never runs");
    try w.print("nothing the tests reach refers to this file, so its {d} tests never run", .{u.tests});
}

fn writeStale(w: *Writer, s: Finding.Stale) Writer.Error!void {
    try w.print("'{s}' is copied here, and `{s}` after it allocates through the original", .{ s.local, s.use });
    if (!std.mem.eql(u8, s.use, s.through)) try w.print(", by `{s}`", .{s.through});
    try w.writeAll(if (s.arena)
        ": a buffer the original adds then is not on the copy's list, so freeing the copy leaks it"
    else
        ": the copy's `end_index` stays where it was, so its next allocation hands out the same bytes again");
}

/// unset's message: what made the local, the field never set and its
/// default, and how many more.
fn writeUnset(w: *Writer, u: Finding.Unset) Writer.Error!void {
    if (u.filler.len > 0) return w.print("`{s}` is read here after `{s}` failed: it was handed over undefined to be filled, and that function can return an error part way through the loop that fills it, so the slots it did not reach are still undefined", .{ u.local, u.filler });
    try w.print("`{s}` is made by `create({s})` and filled field by field, but `{s}.{s}` is never set: only a struct literal applies its default (`{s}`), so it holds whatever bytes the allocator gave", .{ u.local, u.made, u.local, u.field, u.default });
    if (u.more == 1) try w.writeAll(", as does 1 more field with a default");
    if (u.more > 1) try w.print(", as do {d} more fields with defaults", .{u.more});
}

/// escape's message for an entry's name a walker or an iterator lends for
/// one turn, kept by a list or a map past it (#386).
fn writeLent(w: *Writer, e: Finding.Escape) Writer.Error!void {
    const after = if (e.frees) " and frees it on `deinit()`: what is kept reads another path, or freed memory" else ": what is kept reads another name";
    try w.print("`{s}` is kept by `{s}` past its turn of the loop, but `{s}` writes over it on its next call to `next()`{s}", .{ e.what, e.via, e.lender, after });
}

/// digits' message: the step, the text it reads, and how many digits its
/// number has room for.
fn writeDigits(w: *Writer, d: Finding.Digits) Writer.Error!void {
    if (d.text) |text| {
        try w.print("`{s}` reads as many digits as `{s}` holds", .{ d.step, text });
    } else try w.print("`{s}` reads digits for as long as they come", .{d.step});
    try w.print(", with nothing in the loop to bound them, and `{s}`, a `{s}`, can overflow from ", .{ d.number, d.type });
    if (d.from) |from| try w.print("{d} of them", .{from}) else try w.writeAll("enough of them");
    try w.writeAll(": a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text");
}

/// backward's message: what the range is, for how long a slice, and what
/// each build mode does then.
fn writeBackward(w: *Writer, b: Finding.Backward) Writer.Error!void {
    try w.print("`{s}` is `{d}..{d}` when `{s}` ", .{ b.range, b.start, b.len, b.slice });
    if (b.len == 0) try w.writeAll("is empty") else try w.print("holds {d}", .{b.len});
    try w.writeAll(", and nothing before the loop rules that out");
    if (b.line) |line| try w.print(", nor before the call on line {d}", .{line});
    try w.print(": a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `{s}`", .{b.slice});
}

/// seeded's message: what the seed names, and why it is not the same thing
/// everywhere.
fn writeSeeded(w: *Writer, s: Finding.Seeded) Writer.Error!void {
    try w.print("`{s}` {s} data made from a seed, and `{s}` draws {s}", .{ s.function, if (s.writes) "writes" else "returns", s.draw, if (s.index) "its index as a `usize`" else "a `usize`" });
    if (s.others > 0) try w.print(", as {d} more here do{s}", .{ s.others, if (s.others == 1) "es" else "" });
    try w.writeAll(": 8 bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as wasm32, where the same seed then gives other data");
}

/// overrun's message, for either way round.
fn writeOverrun(w: *Writer, overrun: Finding.Overrun) Writer.Error!void {
    switch (overrun) {
        .vector => |o| try writeToVector(w, o),
        .numbers => |o| try writeApart(w, o),
    }
}

/// overrun's message: what is moved for the vector, and what that does.
fn writeToVector(w: *Writer, o: Finding.ToVector) Writer.Error!void {
    const plural = if (o.held == 1) "" else "s";
    const past = o.moved - o.held;
    const them = if (o.held == 1) "it" else "them";
    if (o.use == .steps) {
        try w.print("`{s}` points at vectors of {d} byte{s}, `{s}`, which lie {d} apart to Zig's own x86_64 backend, the Debug default on x86_64 Linux: each after the first is read from or stored to the wrong place there", .{ o.cast, o.held, plural, o.vector, o.moved });
    } else {
        try w.print("`{s}` {s} a vector of {d} byte{s}, `{s}`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves {d} for it: ", .{ o.cast, if (o.use == .value) "loads" else "points at", o.held, plural, o.vector, o.moved });
        if (o.use == .stores) try w.print("a store overwrites the {d} after {s}, and a load faults", .{ past, them }) else try w.print("the {d} after {s} are read too, which faults", .{ past, them });
        try w.writeAll(" where a mapping ends");
    }
    try w.writeAll(", while LLVM's, in every release mode and on aarch64, is right");
}

/// overrun's other message: how much padding there is after each vector,
/// and what it gets into.
fn writeApart(w: *Writer, o: Finding.OfVectors) Writer.Error!void {
    try w.print("`{s}` ", .{o.cast});
    if (o.to) |to| try w.print("gives `{s}` the bytes of `{s}`", .{ to, o.vector }) else try w.print("takes vectors, `{s}`, for their numbers alone", .{o.vector});
    const then = if (o.to == null) "is among the numbers" else "goes along";
    const padding = o.apart - o.held;
    const own = o.apart_own - o.held;
    if (padding == 0) {
        return w.print(", and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the {d} byte{s} of each have {d} of padding after them, which {s} there, while LLVM, in every release mode and on aarch64, adds none", .{ o.held, if (o.held == 1) "" else "s", own, then });
    }
    try w.print(", and the {d} bytes of each have {d} of padding after them", .{ o.held, padding });
    if (own != padding) try w.print(", or {d} to Zig's own x86_64 backend", .{own});
    try w.print(", which {s}", .{then});
}

/// lost's message: what goes without what, and who could have been told.
fn writeLost(w: *Writer, l: Finding.Lost) Writer.Error!void {
    try w.print("`{s}` can run out of memory, and `{s}` drops that: `{s}` goes without what this was to add, and nothing says so, though `", .{ l.callee, l.handler, l.place });
    if (l.caller) |caller| {
        try w.print("{s}`, which calls `{s}` on line {d}, can return the error", .{ caller.name, l.function, caller.line });
    } else try w.print("{s}` can return the error", .{l.function});
}

/// unequal's message: the two arguments, and what they are taken as.
fn writeUnequal(w: *Writer, u: Finding.Unequal) Writer.Error!void {
    try w.print("`{s}` is an error and `{s}` a `{s}`, which `{s}` never finds equal: it takes the two as one type, an error union, with the error as its error and the other as its payload, and fails ", .{ u.err, u.other, u.type, u.callee });
    try w.writeAll(if (u.both) "even when both hold the same error" else "whatever they hold");
}

/// moot's message: the saturating case, the test that rules it out, and
/// what each build mode does with the two.
fn writeMoot(w: *Writer, m: Finding.Moot) Writer.Error!void {
    const stop = if (m.up) "its type's maximum" else "0";
    if (m.unreachable_if) {
        try w.print("`{s}` stops at {s}, a case `if ({s}) unreachable` on line {d} rules out: in ReleaseFast and ReleaseSmall `unreachable` is a promise the optimizer keeps by dropping the saturation, so where `{s}` was written to stop, it wraps, and in Debug and ReleaseSafe it panics first", .{ m.expression, stop, m.condition, m.line, m.operator });
    } else {
        try w.print("`{s}` stops at {s}, a case the assert on line {d} rules out (`{s}`): in ReleaseFast and ReleaseSmall an assert is a promise the optimizer keeps by dropping the saturation, so where `{s}` was written to stop, it wraps, and in Debug and ReleaseSafe the assert panics first", .{ m.expression, stop, m.line, m.condition, m.operator });
    }
}

/// unseen's message: the `@hasDecl` that is always false, and why.
fn writeUnseen(w: *Writer, u: Finding.Unseen) Writer.Error!void {
    if (u.hook) |done| return w.print("std.json never calls this `{s}`: it is not `pub`, so `{s}`, which std.json asks for it with, does not see it, and the value is {t} as if it had none, with nothing said", .{ u.name, u.by, done });
    if (u.through) |through| {
        try w.print("`{s}` makes `{s}` on line {d} always false: ", .{ u.call, through.check, through.line });
    } else {
        try w.print("`{s}` is always false: ", .{u.call});
    }
    try w.print("`{s}` on line {d} is not `pub`, and `{s}` sees only `pub` declarations, in its own file too, so what it guards never runs", .{ u.name, u.line, u.by });
}

/// skipped's message: the `errdefer` a skip runs, what it calls, and what
/// that does to a run where the test only skips.
fn writeSkipped(w: *Writer, s: Finding.Skipped) Writer.Error!void {
    if (s.unsaid) return w.print("this `return` leaves the test when `{s}`, before it has tested anything, and the test runner counts it passed, not skipped: nothing a run prints says the test did not run", .{s.call});
    try w.print("`return error.SkipZigTest` runs the `errdefer` on line {d}, which calls `{s}`: a skip is an error return, ", .{ s.line, s.call });
    try w.writeAll(if (s.fails)
        "and the test runner fails a run that logs an error, so a test that only skips fails it"
    else
        "so a test that only skips prints what was meant for a failure, and `zig build test` shows it with a `failed command:` line on a run that passes");
}

fn writeFreed(w: *Writer, f: Finding.Freed) Writer.Error!void {
    if (f.arena.len != 0) return w.print("`{s}` frees what the loop on line {d} still walks: `{s}` is memory of `{s}`, so every turn after this one reads freed memory", .{ f.release, f.line, f.returned, f.arena });
    try w.print("returns `{s}`", .{f.returned});
    if (f.through.len != 0) try w.print(" as `{s}`", .{f.through});
    if (f.borrowed.len != 0) {
        try w.print(", whose strings can point into `{s}`, which `defer {s}` above frees before the caller reads them", .{ f.borrowed, f.release });
    } else if (f.owner.len != 0) {
        try w.print(", which {s}, and `defer {s}` above frees it before the caller gets it", .{ f.owner, f.release });
    } else {
        try w.print(", which `defer {s}` above frees before the caller gets it", .{f.release});
    }
}

/// orphan's message: what is made, where, and what fails after it.
fn writeOrphan(w: *Writer, o: Finding.Orphan) Writer.Error!void {
    try w.print("what {s} makes here {s}, so if {s} fails after it, nothing releases it", .{
        o.made, if (o.initializer) "is in an initializer and has no name yet" else "has no name", o.fails,
    });
}

/// cancel's message: the error dropped, what it is returned as, or the
/// value returned in its place.
fn writeCancel(w: *Writer, c: Finding.Cancel) Writer.Error!void {
    if (c.answer.len > 0 and !c.wait) return w.print("whatever {s} returns comes back as `{s}`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once", .{
        c.callee, c.answer,
    });
    if (c.answer.len > 0) return w.print("whatever {s} returns comes back as `{s}`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it", .{
        c.callee, c.answer,
    });
    if (c.mapped.len == 0) return w.print("`{s}` drops what {s} returns, error.Canceled included, which is delivered once", .{
        c.handler, c.callee,
    });
    try w.print("whatever {s} returns comes back as {s}, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on", .{
        c.callee, c.mapped,
    });
}

/// grow's message: what can move what, and what still points at it.
fn writeGrow(w: *Writer, g: Finding.Grow) Writer.Error!void {
    if (g.grower.len > 0) return w.print("'{s}' returns a slice of {s} and its doc says it stays valid, but `{s}` in '{s}' can move them, and what it returned then points at freed memory", .{
        g.pointer, g.moved, g.call, g.grower,
    });
    try w.print("`{s}` ", .{g.call});
    if (g.function.len > 0) {
        try w.print("leads to `{s}` in '{s}', which ", .{ g.through, g.function });
    } else if (g.through.len > 0) try w.print("calls `{s}`, which ", .{g.through});
    if (g.handed.len > 0) try w.print("is handed `{s}` and ", .{g.handed});
    if (g.rebased) {
        try w.print("can move the bytes in {s} and read others into their place, and ", .{g.moved});
    } else try w.print("can move {s}, and ", .{g.moved});
    if (g.early) |early| return writeEarly(w, early);
    if (g.rebased) return w.print("'{s}', taken before it, still points there where it is used after", .{g.pointer});
    if (g.pointer.len == 0) return w.writeAll("the `for` around it walks on through the old memory on its next turn");
    try w.print("'{s}', taken before it, still points at the old memory where it is used after", .{g.pointer});
}

/// What the part of the statement worked out before the call is left with.
fn writeEarly(w: *Writer, early: Finding.Grow.Early) Writer.Error!void {
    try w.print("`{s}`, ", .{early.text});
    try switch (early.role) {
        .argument => w.print("an argument before it, is read first: `{s}` is handed the old memory", .{early.called}),
        .receiver => w.print("which `{s}` is called on, is worked out first: it changes the old memory", .{early.called}),
        .target => w.writeAll("which the value is stored to, is worked out first: it is stored in the old memory"),
        .value => w.writeAll("a value before it here, is read first: it still points at the old memory"),
    };
}

/// twice's message: which deferred call runs as well, and when.
fn writeTwice(w: *Writer, t: Finding.Twice) Writer.Error!void {
    try w.print("`{s}` here, and the ", .{t.call});
    if (t.fails.len == 0) {
        try w.writeAll("defer above it does the same again when its block ends");
    } else {
        try w.print("errdefer above it does the same again if {s}", .{t.fails});
    }
}

/// opath's message: what the directory is used for, by which call, and
/// what Linux answers.
fn writeOpath(w: *Writer, o: Finding.Opath) Writer.Error!void {
    try w.print("`{s}` is opened without `.iterate = true`, which on Linux is an O_PATH descriptor, and ", .{o.dir});
    const does = switch (o.use) {
        .listed => "lists it",
        .synced => "syncs it",
        .permissions => "sets its permissions",
        .owner => "sets its owner",
    };
    if (o.helper.len > 0) {
        try w.print("'{s}', which `{s}` below hands it to, {s} (`{s}`)", .{ o.helper, o.handed, does, o.call });
    } else {
        try w.print("`{s}` below {s}", .{ o.call, does });
    }
    try w.writeAll(": that is EBADF there, a panic in Debug and error.Unexpected otherwise, while macOS, which has no O_PATH, passes");
}

/// counter's message: the value at which the test still holds and the
/// step overflows.
fn writeCounter(w: *Writer, c: Finding.Counter) Writer.Error!void {
    try w.print("`{s}` is a {s}, ", .{ c.counter, c.type });
    if (c.typed_by) |call| try w.print("the type it takes from `{s}` with none written, ", .{call});
    try w.print("and `{s}` can be more than {d}: ", .{ c.len, c.max });
    try w.print("`{s}` still holds at {d}, so `{s}` overflows", .{ c.check, c.max, c.step });
}

/// nameless's message: what names the value, and what a value with no name
/// does there.
fn writeNameless(w: *Writer, n: Finding.Nameless) Writer.Error!void {
    if (n.placeholder) {
        try w.print("`{{t}}` prints `{s}` with `@tagName`, and `{s}` is an enum left open with `_`: ", .{ n.value, n.type });
    } else try w.print("`@tagName({s})` on `{s}`, an enum left open with `_`: ", .{ n.value, n.type });
    try w.writeAll("a value it has no name for, which the `_` is there to hold, panics with `invalid enum value` in Debug and ReleaseSafe, and is undefined behavior in ReleaseFast");
}

/// hollow's message: the store, the unwrap, and which payloads keep their
/// optional's null.
fn writeHollow(w: *Writer, h: Finding.Hollow) Writer.Error!void {
    const payload = h.payload orelse {
        try w.print("`{s}` is given `undefined`, then unwrapped by `{s}`: ", .{ h.place, h.unwrap });
        try w.writeAll("that leaves undefined whether the optional is null, whatever its payload: Debug's 0xaa fill reads as null in an optional with a flag of its own (`?u32`) and as set in one without, and a release build may drop the store and read what the bytes held before");
        return;
    };
    try w.print("`{s}` is given `@as({s}, undefined)`, then unwrapped by `{s}`: ", .{ h.place, payload, h.unwrap });
    if (h.generic) {
        try w.print("when `{s}` is a pointer, a slice or an error set, its optional keeps its null in the payload's own bits", .{payload});
    } else try w.writeAll("an optional of a pointer, a slice or an error set keeps its null in the payload's own bits");
    try w.writeAll(", which this leaves undefined: Debug's 0xaa fill reads as set, and a release build may drop the store and read as null what the bytes held before");
}

/// narrow's message: where the sum overflows, when the constant shows it.
fn writeNarrow(w: *Writer, n: Finding.Narrow) Writer.Error!void {
    try w.print("`{s}` is computed in {s}, `{s}`'s type, ", .{ n.expression, n.type, n.operand });
    if (n.overflows_at) |at| try w.print("and overflows from `{s}` = {d}, ", .{ n.operand, at }) else try w.writeAll("and can overflow ");
    switch (n.into) {
        .index => try w.writeAll("before it is widened to the `usize` the index takes"),
        .parameter => |p| try w.print("before it is widened to the `{s}` that `{s}`'s `{s}` takes; the function takes `{s}` for a length or an offset in `{s}`", .{ p.type, p.function, p.name, n.operand, p.use }),
        .argument => |a| try w.print("before it is passed to `{s}`; the function takes `{s}` for a length or an offset in `{s}`", .{ a.callee, n.operand, a.use }),
        .place => |p| try w.print("before it is widened to the `{s}` `{s}` is declared with", .{ p.type, p.name }),
        .field => |f| try w.print("before it is widened to the `{s}` the field `{s}` is declared with", .{ f.type, f.name }),
        .named => |c| try w.print("before it is widened to the `{s}` the call to `{s}` names", .{ c.type, c.callee }),
    }
}

/// capped's message: a shift drops bits in every build mode, and a sum or
/// a product overflows.
fn writeCapped(w: *Writer, c: Finding.Capped.OnMin) Writer.Error!void {
    if (c.local) |local| {
        try w.print("`{s}` is computed in u{d}, the type `{s}` takes from `{s}` with none written, the narrowest that holds the {d} the call can return, and ", .{ c.expression, c.bits, local, c.call, c.largest });
    } else {
        try w.print("`{s}` is computed in u{d}, the narrowest type that holds the {d} `{s}` can return, and ", .{ c.expression, c.bits, c.largest, c.call });
    }
    if (c.shifted) {
        try w.print("drops the bits it shifts out when the call returns {d} or more", .{c.from});
        try writeLeast(w, c.least);
        try w.writeAll(", in every build mode");
    } else {
        try w.print("overflows when the call returns {d} or more", .{c.from});
        try writeLeast(w, c.least);
        try w.writeAll(": a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast");
    }
}

/// capped's message on `@max`, whose result is unsigned.
fn writeFloored(w: *Writer, f: Finding.Capped.OnMax) Writer.Error!void {
    if (f.local) |local| {
        try w.print("`{s}` is computed unsigned, the type `{s}` takes from `{s}` with none written, as the call never returns less than zero, ", .{ f.expression, local, f.call });
    } else {
        try w.print("`{s}` is computed unsigned, the type `{s}` has as it never returns less than zero, ", .{ f.expression, f.call });
    }
    try w.print("and overflows when the call returns less than {d}: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast", .{f.enough});
}

/// What a capped finding adds when an operand was taken at its least.
fn writeLeast(w: *Writer, least: ?Finding.Capped.OnMin.Least) Writer.Error!void {
    const l = least orelse return;
    try w.print(" (from less, where padding or the target makes `{s}` more than {d})", .{ l.operand, l.value });
}

fn writeFit(w: *Writer, f: Finding.Fit) Writer.Error!void {
    if (f.number) |number| {
        try w.print("`{s}` of {s} '{s}' can need {d} bytes", .{ f.placeholder, number, f.value, f.need });
    } else {
        try w.print("`{s}` of '{s}', whose type the caller picks, can need {d} bytes as an i128", .{ f.placeholder, f.value, f.need });
    }
    if (f.line != f.need) try w.print(", {d} with the rest of the format", .{f.line});
    try w.print(", but {s} holds {d}, and `catch unreachable` says {s} cannot fail", .{ f.buffer, f.capacity, f.callee });
}

/// How a run writes its reports: text, GitHub Actions workflow commands,
/// which annotate a pull request's diff, or one JSON array.
pub const Format = enum { text, github, json };

/// How many reports of each kind a run wrote, for `--summary`.
pub const Tally = struct {
    /// Each rule's findings, and the allow comments that suppress nothing.
    findings: std.EnumArray(Kind, usize) = .initFill(0),
    parse_errors: usize = 0,

    const Kind = std.meta.Tag(Finding.Detail);

    /// `no findings`, or `3 findings (escape 1, refill 2)`, in the order
    /// the rules are listed, then `allow`, then parse errors as `error`.
    pub fn format(t: Tally, w: *Writer) Writer.Error!void {
        var total = t.parse_errors;
        for (std.enums.values(Kind)) |kind| total += t.findings.get(kind);
        if (total == 0) return w.writeAll("no findings");
        try w.print("{d} finding{s} (", .{ total, if (total == 1) "" else "s" });
        var separator: []const u8 = "";
        for (std.enums.values(Kind)) |kind| {
            const n = t.findings.get(kind);
            if (n == 0) continue;
            try w.print("{s}{t} {d}", .{ separator, kind, n });
            separator = ", ";
        }
        if (t.parse_errors > 0) try w.print("{s}error {d}", .{ separator, t.parse_errors });
        try w.writeByte(')');
    }
};

/// Writes every report of a run in one format. Call `begin` before the
/// first and `end` after the last: JSON needs its brackets.
pub const Out = struct {
    w: *Writer,
    format: Format,
    /// A message, and the hint after it, rendered whole.
    message: Writer.Allocating,
    count: usize = 0,
    tally: Tally = .{},

    pub fn init(gpa: Allocator, w: *Writer, format: Format) Out {
        return .{ .w = w, .format = format, .message = .init(gpa) };
    }

    pub fn deinit(out: *Out) void {
        out.message.deinit();
    }

    pub fn begin(out: *Out) Writer.Error!void {
        if (out.format == .json) try out.w.writeByte('[');
    }

    pub fn end(out: *Out) Writer.Error!void {
        if (out.format == .json) try out.w.writeAll(if (out.count > 0) "\n]\n" else "]\n");
    }

    /// `loc` is where `finding.offset` is, from `location`.
    pub fn finding(out: *Out, path: []const u8, loc: Ast.Location, f: Finding) Writer.Error!void {
        out.tally.findings.getPtr(std.meta.activeTag(f.detail)).* += 1;
        out.message.clearRetainingCapacity();
        try appendMessage(&out.message, f);
        const end_of_message = out.message.written().len;
        try out.message.writer.writeAll(f.hint);
        onOneLine(&out.message, end_of_message);
        const text = out.message.written();
        try out.entry(path, loc.line + 1, loc.column + 1, @tagName(f.detail), text[0..end_of_message], text[end_of_message..]);
    }

    /// Every parse error of `tree`, each found from the one before.
    pub fn parseErrors(out: *Out, path: []const u8, tree: *const Ast) Writer.Error!void {
        var where: Locator = .{ .source = tree.source };
        for (tree.errors) |parse_error| try out.parseError(path, where.at(tree.tokenStart(parse_error.token)), tree.*, parse_error);
    }

    /// `loc` is where the error's token is.
    fn parseError(out: *Out, path: []const u8, loc: Ast.Location, tree: Ast, parse_error: Ast.Error) Writer.Error!void {
        out.tally.parse_errors += 1;
        out.message.clearRetainingCapacity();
        try tree.renderError(parse_error, &out.message.writer);
        try out.entry(path, loc.line + 1, loc.column + tree.errorOffset(parse_error) + 1, "error", out.message.written(), null);
    }

    /// One report; `line` and `column` from 1.
    fn entry(out: *Out, path: []const u8, line: usize, column: usize, kind: []const u8, message: []const u8, hint: ?[]const u8) Writer.Error!void {
        defer out.count += 1;
        const w = out.w;
        switch (out.format) {
            .text => {
                try w.print("{s}:{d}:{d}: {s}: {s}\n", .{ path, line, column, kind, message });
                if (hint) |h| try w.print("    hint: {s}\n", .{h});
            },
            .github => {
                try w.writeAll("::error file=");
                try writeGithub(w, path, .path);
                try w.print(",line={d},col={d},title=zigvet {s}::", .{ line, column, kind });
                try writeGithub(w, message, .message);
                if (hint) |h| {
                    try w.writeAll(". hint: ");
                    try writeGithub(w, h, .message);
                }
                try w.writeByte('\n');
            },
            .json => {
                try w.writeAll(if (out.count == 0) "\n" else ",\n");
                try std.json.Stringify.value(.{
                    .path = path,
                    .line = line,
                    .column = column,
                    .rule = kind,
                    .message = message,
                    .hint = hint,
                }, .{}, w);
            },
        }
    }
};

/// GitHub's escaping for a workflow command: `%`, CR and LF anywhere, and
/// `:` and `,` in a property, where they would end it. A path is written
/// with `/`, as GitHub names files.
fn writeGithub(w: *Writer, text: []const u8, part: enum { path, message }) Writer.Error!void {
    for (text) |c| switch (c) {
        '%' => try w.writeAll("%25"),
        '\r' => try w.writeAll("%0D"),
        '\n' => try w.writeAll("%0A"),
        ':' => try w.writeAll(if (part == .path) "%3A" else ":"),
        ',' => try w.writeAll(if (part == .path) "%2C" else ","),
        '\\' => try w.writeByte(if (part == .path) '/' else '\\'),
        else => try w.writeByte(c),
    };
}

/// `loc` is where the error's token is.
pub fn writeParseError(w: *Writer, path: []const u8, loc: Ast.Location, tree: Ast, parse_error: Ast.Error) Writer.Error!void {
    const column = loc.column + tree.errorOffset(parse_error);
    try w.print("{s}:{d}:{d}: error: ", .{ path, loc.line + 1, column + 1 });
    try tree.renderError(parse_error, w);
    try w.writeByte('\n');
}

/// The reports for `source` in `format`, as one run of one file writes them.
fn expectFormat(format: Format, path: []const u8, source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: Out = .init(gpa, &buffer.writer, format);
    defer out.deinit();
    try out.begin();
    try out.parseErrors(path, &tree);
    if (tree.errors.len == 0) {
        const amp = std.mem.findScalar(u8, source, '&').?;
        try out.finding(path, location(source, amp), .{
            .offset = amp,
            .hint = "make it 100% `comptime`",
            .detail = .{ .escape = .{ .what = "anonymous array", .function = "f", .sink = .@"return" } },
        });
        try out.finding(path, location(source, 0), .{ .offset = 0, .hint = "write it, then", .detail = .{ .allow = .no_rule } });
    }
    try out.end();
    try std.testing.expectEqualStrings(expected, buffer.written());
}

test "Out: text, a line for the report and one for its hint" {
    try expectFormat(.text, "src/a.zig", "fn f() []const u8 {\n    return &.{g()};\n}\n",
        \\src/a.zig:2:12: escape: anonymous array made here leaves f through return
        \\    hint: make it 100% `comptime`
        \\src/a.zig:1:1: allow: names no rule, so it suppresses nothing
        \\    hint: write it, then
        \\
    );
    try expectFormat(.text, "src/bad.zig", "fn f( {}\n",
        \\src/bad.zig:1:7: error: expected type expression, found '{'
        \\
    );
}

test "Out: github workflow commands, escaped" {
    try expectFormat(.github, "src\\a,b:c.zig", "fn f() []const u8 {\n    return &.{g()};\n}\n",
        \\::error file=src/a%2Cb%3Ac.zig,line=2,col=12,title=zigvet escape::anonymous array made here leaves f through return. hint: make it 100%25 `comptime`
        \\::error file=src/a%2Cb%3Ac.zig,line=1,col=1,title=zigvet allow::names no rule, so it suppresses nothing. hint: write it, then
        \\
    );
    try expectFormat(.github, "src/bad.zig", "fn f( {}\n",
        \\::error file=src/bad.zig,line=1,col=7,title=zigvet error::expected type expression, found '{'
        \\
    );
}

test "Out: one JSON array, an object per report" {
    try expectFormat(.json, "src/a.zig", "fn f() []const u8 {\n    return &.{g()};\n}\n",
        \\[
        \\{"path":"src/a.zig","line":2,"column":12,"rule":"escape","message":"anonymous array made here leaves f through return","hint":"make it 100% `comptime`"},
        \\{"path":"src/a.zig","line":1,"column":1,"rule":"allow","message":"names no rule, so it suppresses nothing","hint":"write it, then"}
        \\]
        \\
    );
    try expectFormat(.json, "src/bad.zig", "fn f( {}\n",
        \\[
        \\{"path":"src/bad.zig","line":1,"column":7,"rule":"error","message":"expected type expression, found '{'","hint":null}
        \\]
        \\
    );
    var buffer: Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    var out: Out = .init(std.testing.allocator, &buffer.writer, .json);
    defer out.deinit();
    try out.begin();
    try out.end();
    try std.testing.expectEqualStrings("[]\n", buffer.written());
}

test "Out: code over several lines, on one in the message and in the hint (#507)" {
    const code = "@min(\n    a,\n    200,\n)";
    const finding: Finding = .{
        .offset = 0,
        .hint = "write `@as(u16, " ++ code ++ ")`",
        .detail = .{ .capped = .{ .min = .{ .expression = code ++ " *\n    4", .call = code, .operand = "a", .bits = 8, .largest = 200, .from = 64, .shifted = false } } },
    };
    const message = "`@min(a, 200) * 4` is computed in u8, the narrowest type that holds the 200 `@min(a, 200)` can return, and overflows when the call returns 64 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast";
    const hint = "write `@as(u16, @min(a, 200))`";
    for ([_]Format{ .text, .github, .json }, [_][]const u8{
        "a.zig:1:1: capped: " ++ message ++ "\n    hint: " ++ hint ++ "\n",
        "::error file=a.zig,line=1,col=1,title=zigvet capped::" ++ message ++ ". hint: " ++ hint ++ "\n",
        "[\n{\"path\":\"a.zig\",\"line\":1,\"column\":1,\"rule\":\"capped\",\"message\":\"" ++ message ++ "\",\"hint\":\"" ++ hint ++ "\"}\n]\n",
    }) |format, expected| {
        var buffer: Writer.Allocating = .init(std.testing.allocator);
        defer buffer.deinit();
        var out: Out = .init(std.testing.allocator, &buffer.writer, format);
        defer out.deinit();
        try out.begin();
        try out.finding("a.zig", location("x", 0), finding);
        try out.end();
        try std.testing.expectEqualStrings(expected, buffer.written());
    }
}

test "location: counted as Ast.tokenLocation counts" {
    const source = "fn f() []const u8 {\n\treturn &.{g()};\n}\n";
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        try std.testing.expectEqual(tree.tokenLocation(0, token), location(source, tree.tokenStart(token)));
    }
}

test "Locator: a place counted on from the last is where it is counted from the top" {
    const source = "fn f() []const u8 {\n\treturn &.{g()};\n}\n\n\nconst a = 1;\r\nconst b = 2;";
    const fromTheTop = struct {
        fn at(text: []const u8, offset: usize) Ast.Location {
            const line_start = if (std.mem.findScalarLast(u8, text[0..offset], '\n')) |i| i + 1 else 0;
            return .{
                .line = std.mem.count(u8, text[0..line_start], "\n"),
                .column = offset - line_start,
                .line_start = line_start,
                .line_end = std.mem.findScalarPos(u8, text, offset, '\n') orelse text.len,
            };
        }
    }.at;
    // Every place in turn, then by strides that skip lines, then back.
    for ([_]usize{ 1, 3, 17, 40 }) |stride| {
        var where: Locator = .{ .source = source };
        var offset: usize = 0;
        while (offset <= source.len) : (offset += stride) {
            try std.testing.expectEqual(fromTheTop(source, offset), where.at(offset));
            try std.testing.expectEqual(fromTheTop(source, offset), where.at(offset));
        }
        offset = source.len;
        while (offset >= stride) : (offset -= stride) try std.testing.expectEqual(fromTheTop(source, offset), where.at(offset));
    }
    var empty: Locator = .{ .source = "" };
    try std.testing.expectEqual(fromTheTop("", 0), empty.at(0));
}

test "Tally: nothing, one, and several kinds in the rules' order" {
    var t: Tally = .{};
    try std.testing.expectFmt("no findings", "{f}", .{t});
    t.findings.set(.refill, 1);
    try std.testing.expectFmt("1 finding (refill 1)", "{f}", .{t});
    t.findings.set(.escape, 2);
    t.findings.set(.allow, 1);
    t.parse_errors = 1;
    try std.testing.expectFmt("5 findings (escape 2, refill 1, allow 1, error 1)", "{f}", .{t});
}

test "Sink.text: out param reads as two words" {
    try std.testing.expectEqualStrings("out param", Sink.out_param.text());
    try std.testing.expectEqualStrings("return", Sink.@"return".text());
}

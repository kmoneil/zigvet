// A callee that takes what it is passed whatever happens: it keeps it
// before anything in it can fail, or frees it in a `defer` guarded by a
// flag it sets once it has kept it (#308). Its failure leaves the caller
// nothing to release, and the hint's errdefer would free it twice.
const std = @import("std");

const Request = struct {
    url: []u8 = &.{},
    name: []u8 = &.{},

    fn deinit(r: Request, gpa: std.mem.Allocator) void {
        gpa.free(r.url);
        gpa.free(r.name);
    }
};

const Img = struct {
    gpa: std.mem.Allocator,
    current: Request = .{},
    url: []u8 = &.{},
    waiting: std.ArrayList(u32) = .empty,

    /// Takes `req`: it is kept before anything can fail.
    fn setCurrent(img: *Img, req: Request) !void {
        img.current.deinit(img.gpa);
        img.current = req;
        try img.waiting.append(img.gpa, 1);
    }

    /// Takes `req.url`, the field the caller's allocation is in.
    fn setUrl(img: *Img, req: Request) !void {
        img.gpa.free(img.url);
        img.url = req.url;
        try img.waiting.append(img.gpa, 2);
    }

    fn show(img: *Img, url: []const u8) !void {
        try img.setCurrent(.{ .url = try img.gpa.dupe(u8, url) });
        try img.setUrl(.{ .url = try img.gpa.dupe(u8, url) });
    }

    // Reported: kept only after something that can fail, a field the
    // allocation is not in, and a place in a local.
    fn late(img: *Img, req: Request) !void {
        try img.waiting.append(img.gpa, 3);
        img.current = req;
    }
    fn other(img: *Img, req: Request) !void {
        img.url = req.name;
        try img.waiting.append(img.gpa, 4);
    }
    // And kept in a local, which the call leaves behind.
    fn local(img: *Img, req: Request) !void {
        var held: Img = .{ .gpa = img.gpa };
        held.current = req;
        try img.waiting.append(img.gpa, 5);
    }
    fn showLate(img: *Img, url: []const u8) !void {
        try img.late(.{ .url = try img.gpa.dupe(u8, url) });
        try img.other(.{ .url = try img.gpa.dupe(u8, url) });
        try img.local(.{ .url = try img.gpa.dupe(u8, url) });
    }
};

const Nav = struct {
    gpa: std.mem.Allocator,
    pending: ?[]u8 = null,
    seen: std.ArrayList(u8) = .empty,

    /// Takes `url`, even when it fails.
    fn navigate(nav: *Nav, url: []u8) !void {
        var kept = false;
        defer if (!kept) nav.gpa.free(url);
        try nav.seen.append(nav.gpa, 'n');
        if (nav.pending) |old| nav.gpa.free(old);
        nav.pending = url;
        kept = true;
    }

    fn reload(nav: *Nav, url: []const u8) !void {
        try nav.navigate(try nav.gpa.dupe(u8, url));
    }

    // Reported: the guarded defer frees something else.
    fn visit(nav: *Nav, url: []u8) !void {
        var seen = false;
        defer if (!seen) nav.seen.clearRetainingCapacity();
        try nav.seen.append(nav.gpa, 'v');
        nav.pending = url;
        seen = true;
    }

    fn revisit(nav: *Nav, url: []const u8) !void {
        try nav.visit(try nav.gpa.dupe(u8, url));
    }
};

comptime {
    _ = &Img.show;
    _ = &Img.showLate;
    _ = &Nav.reload;
    _ = &Nav.revisit;
}

// error
//
// :59:32: error: what img.gpa.dupe makes here is in an initializer and has no name yet, so if img.late fails after it, nothing releases it
// :60:33: error: what img.gpa.dupe makes here is in an initializer and has no name yet, so if img.other fails after it, nothing releases it
// :61:33: error: what img.gpa.dupe makes here is in an initializer and has no name yet, so if img.local fails after it, nothing releases it
// :94:23: error: what nav.gpa.dupe makes here has no name, so if nav.visit fails after it, nothing releases it

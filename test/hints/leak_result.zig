const std = @import("std");

const Stmt = opaque {};
extern fn sqlite3_prepare(sql: [*:0]const u8, stmt: *?*Stmt) c_int;
extern fn sqlite3_step(stmt: *Stmt) c_int;
extern fn sqlite3_finalize(stmt: *Stmt) c_int;

fn prepare(sql: [*:0]const u8) !*Stmt {
    var stmt: ?*Stmt = null;
    if (sqlite3_prepare(sql, &stmt) != 0) return error.Sql;
    return stmt orelse error.Sql;
}

fn step(stmt: *Stmt) !void {
    if (sqlite3_step(stmt) != 0) return error.Sql;
}

fn exec(sql: [*:0]const u8) !void {
    const stmt = try prepare(sql);
    try step(stmt);
    _ = sqlite3_finalize(stmt);
}

// hint
//
// -    const stmt = try prepare(sql);
// +    const stmt = try prepare(sql);
// +    defer _ = sqlite3_finalize(stmt);
//
// -    _ = sqlite3_finalize(stmt);

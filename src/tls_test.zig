//! TLS over Zig's own client (vendor/pg/src/std_tls.zig). The live tests
//! run when `PG_TLS_URL` names a Postgres that takes TLS, with
//! `sslmode=require` or `verify-full`, and are skipped, saying so,
//! otherwise; `PG_TLS_UNTRUSTED_URL`, when set, is one whose certificate
//! must be refused:
//!
//!   PG_TLS_URL='postgres://u:p@localhost:5432/db?sslmode=require' zig build test

const std = @import("std");
const testing = std.testing;
const pg = @import("pg");

fn open(url: []const u8) !*pg.Pool {
    return pg.Pool.initUri(testing.io, testing.allocator, try std.Uri.parse(url), .{ .size = 2, .timeout = 10_000 });
}

test "sslrootcert names the roots verify-full trusts" {
    // The roots are read before connecting, so no server is needed.
    try testing.expectError(
        error.SSLVerifyPaths,
        open("postgres://u@127.0.0.1:1/db?sslmode=verify-full&sslrootcert=/nonexistent/ca.pem"),
    );
}

test "a TLS connection reads and writes, a large result included" {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const url = env.get("PG_TLS_URL") orelse {
        std.debug.print("TLS tests skipped: set PG_TLS_URL to a Postgres that takes TLS\n", .{});
        return error.SkipZigTest;
    };
    const pool = try open(url);
    defer pool.deinit();

    {
        var row = (try pool.row("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()", .{})).?;
        defer row.deinit() catch {};
        try testing.expect(try row.get(bool, 0));
    }
    // Many TLS records each way: a 300 kB value out and back.
    const big = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(big);
    @memset(big, 'z');
    {
        var row = (try pool.row("SELECT length($1::text), $1::text", .{big})).?;
        defer row.deinit() catch {};
        try testing.expectEqual(@as(i32, 300_000), try row.get(i32, 0));
        try testing.expectEqualStrings(big, try row.get([]const u8, 1));
    }
    // The pool's connections, used in turn.
    for (0..20) |i| {
        var row = (try pool.row("SELECT $1::int", .{@as(i32, @intCast(i))})).?;
        defer row.deinit() catch {};
        try testing.expectEqual(@as(i32, @intCast(i)), try row.get(i32, 0));
    }
}

test "a certificate that does not verify is refused" {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const url = env.get("PG_TLS_UNTRUSTED_URL") orelse return error.SkipZigTest;
    // One connection, not a pool: a pool logs the failure as an error,
    // which fails the test.
    const result = pg.Conn.openAndAuthUri(testing.io, testing.allocator, try std.Uri.parse(url));
    if (result) |conn| {
        var c = conn;
        c.deinit();
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.TlsCertificateNotVerified, error.CertificateHostMismatch => {},
        else => return err,
    }
}

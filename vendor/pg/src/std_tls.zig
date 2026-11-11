// TLS over Zig's own client (std.crypto.tls), for builds without OpenSSL.
// The binary stays free of C libraries, so it still links statically and
// cross-compiles.
//
// The modes are libpq's:
//   require      encrypt; trust any certificate
//   verify_full  encrypt; the certificate must chain to a trusted root
//                (the system's, or the file given) and name the host
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const TlsClient = std.crypto.tls.Client;
const Certificate = std.crypto.Certificate;

const lib = @import("lib.zig");
const Conn = lib.Conn;

/// What every connection of a pool or conn shares: the mode, and for
/// verify_full the roots it trusts.
pub const Context = struct {
    allocator: Allocator,
    io: Io,
    verify: bool,
    bundle: Certificate.Bundle = .empty,
    lock: Io.RwLock = .init,

    pub fn create(io: Io, allocator: Allocator, config: Conn.Opts.TLS) !*Context {
        const ctx = try allocator.create(Context);
        errdefer allocator.destroy(ctx);
        ctx.* = .{ .allocator = allocator, .io = io, .verify = config == .verify_full };
        errdefer ctx.bundle.deinit(allocator);
        switch (config) {
            .off, .require => {},
            .verify_full => |path| {
                const now = Io.Clock.real.now(io);
                if (path) |p| {
                    ctx.bundle.addCertsFromFilePath(allocator, io, now, Io.Dir.cwd(), p) catch |err| {
                        if (comptime lib._stderr_tls) std.debug.print("pg: could not read the root certificates in {s}: {any}\n", .{ p, err });
                        return error.SSLVerifyPaths;
                    };
                } else {
                    ctx.bundle.rescan(allocator, io, now) catch |err| {
                        if (comptime lib._stderr_tls) std.debug.print("pg: could not read the system's root certificates: {any}\n", .{err});
                        return error.SSLDefaultVerifyPaths;
                    };
                }
            },
        }
        return ctx;
    }

    pub fn destroy(ctx: *Context) void {
        ctx.bundle.deinit(ctx.allocator);
        ctx.allocator.destroy(ctx);
    }
};

/// One connection's TLS session over its socket. Heap-allocated, as the
/// client points into its own readers and writers, and a `Stream` is
/// copied by value.
pub const Session = struct {
    allocator: Allocator,
    buffers: []u8,
    socket_reader: Io.net.Stream.Reader,
    socket_writer: Io.net.Stream.Writer,
    client: TlsClient,

    const buffer_len = TlsClient.min_buffer_len;

    /// The handshake, on a socket Postgres has agreed to switch to TLS.
    /// `host` is sent as the server name, and verified, when set.
    pub fn start(io: Io, allocator: Allocator, stream: Io.net.Stream, ctx: *Context, host: ?[]const u8) !*Session {
        const session = try allocator.create(Session);
        errdefer allocator.destroy(session);
        const buffers = try allocator.alloc(u8, 4 * buffer_len);
        errdefer allocator.free(buffers);

        session.allocator = allocator;
        session.buffers = buffers;
        session.socket_reader = stream.reader(io, buffers[0..buffer_len]);
        session.socket_writer = stream.writer(io, buffers[buffer_len .. 2 * buffer_len]);

        var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        session.client = TlsClient.init(&session.socket_reader.interface, &session.socket_writer.interface, .{
            .host = if (host) |h| .{ .explicit = h } else .no_verification,
            .ca = if (ctx.verify) .{ .bundle = .{
                .gpa = ctx.allocator,
                .io = ctx.io,
                .lock = &ctx.lock,
                .bundle = &ctx.bundle,
            } } else .no_verification,
            .read_buffer = buffers[2 * buffer_len .. 3 * buffer_len],
            .write_buffer = buffers[3 * buffer_len ..],
            .entropy = &entropy,
            .realtime_now = Io.Clock.real.now(io),
        }) catch |err| switch (err) {
            error.ReadFailed => return session.socket_reader.err orelse err,
            error.WriteFailed => return session.socket_writer.err orelse err,
            else => return err,
        };
        return session;
    }

    /// Sends close_notify, as far as the socket still takes it, and frees
    /// the session. The socket is the caller's.
    pub fn end(session: *Session) void {
        session.client.end() catch {};
        session.socket_writer.interface.flush() catch {};
        const allocator = session.allocator;
        allocator.free(session.buffers);
        allocator.destroy(session);
    }

    pub fn writeAll(session: *Session, data: []const u8) !void {
        const w = &session.client.writer;
        w.writeAll(data) catch return session.socket_writer.err orelse error.WriteFailed;
        w.flush() catch return session.socket_writer.err orelse error.WriteFailed;
        session.socket_writer.interface.flush() catch return session.socket_writer.err orelse error.WriteFailed;
    }

    /// What is decrypted, up to `buf.len`; at least one byte, or 0 at the
    /// end of the stream. It reads a record only when nothing is left:
    /// `Reader.readVec` reads on after copying what it has, which waits on
    /// the socket for data the server may never send.
    pub fn read(session: *Session, buf: []u8) !usize {
        const r = &session.client.reader;
        // A record can carry no data (a session ticket, say).
        while (r.bufferedLen() == 0) {
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => return 0,
                error.ReadFailed => {
                    if (session.client.read_err) |e| return e;
                    return session.socket_reader.err orelse err;
                },
            };
        }
        const n = @min(buf.len, r.bufferedLen());
        @memcpy(buf[0..n], r.buffered()[0..n]);
        r.toss(n);
        return n;
    }
};

# pg.zig, as carried by pg-orm

This is [karlseguin/pg.zig](https://github.com/karlseguin/pg.zig) at
`2e08f9817aacff1ad93531ec182ee9cc69f5bda5`, under its MIT license
(`LICENSE`). pg-orm carries it to add the changes below; each is meant to go
upstream.

## Zig 0.17

Upstream's own `1ca2d58` ("zig 0.17"), the commit after that one, with
translate-c pinned as upstream does since `d7832be`.

## TLS without OpenSSL

Built without OpenSSL (the default), pg.zig refused TLS with
`error.OpenSSLNotConfigured`. It now uses Zig's own TLS client
(`std.crypto.tls`), so a binary keeps linking no C library, and
cross-compiles, and can still reach a Postgres that requires TLS (most
hosted ones). With `-Dopenssl`, nothing changes.

- `src/std_tls.zig` (new): the context a pool or conn shares (the mode, and
  for `verify-full` the trusted roots: the system's, or `sslrootcert`), and
  one connection's TLS session over its socket.
- `src/stream.zig`: `Stream` is `StdTLSStream` without OpenSSL. It sends
  `SSLRequest`, reads exactly one byte (`S`), and hands the socket to the
  session.
  - Under `require`, Zig's client sends the server name only to verify it,
    and hosted Postgres can route on it, so it is tried with the name
    first and again without it when the certificate is for another name.
  - The session hands over what it has decrypted before reading another
    record. `Io.Reader.readVec` reads on after copying what it has, which
    waits on the socket for data the server will not send until it is
    answered.
- `src/lib.zig`: `SSLCtx` is `std_tls.Context` without OpenSSL;
  `initializeSSLContext` takes an `Io` and an allocator, for the roots;
  URIs take libpq's `sslrootcert`.
- `src/conn.zig`, `src/pool.zig`: TLS no longer requires OpenSSL.

Not yet: `verify-full` to an IP address (Zig's client matches names, not
IP addresses, in certificates), and libpq's `verify-ca`, `prefer` and
`allow`.

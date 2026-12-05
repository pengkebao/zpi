# SSE spike — `std.http.Server` chunked flush behaviour

**Date:** 2026-12-04 · **Zig:** 0.17.0 · **Question:** does `BodyWriter.flush()`
put an in-progress chunk on the wire immediately? (SPEC §11.2 risk #1)

## Setup

Minimal server: `stream.reader/writer` → `std.http.Server.init` →
`receiveHead` → `respondStreaming` (chunked, `text/event-stream`) → three
`data:` events 700 ms apart, `flush()` after each. Client is a raw Python
socket that timestamps every `recv`.

## Result 1 — `respondStreaming` + `BodyWriter.flush()`: ❌ batched

```
[    0.2 ms] recv 105B  HTTP/1.1 200 OK … transfer-encoding: chunked
[ 2114.5 ms] recv 116B  00000063\r\ndata: {"i":0,…}\n\ndata: {"i":1,…
```

All three events arrive together at `end()`, 2.1 s after the headers.

**Why** (`std/http.zig` `chunkedDrain`, ~L997): the chunked state machine
writes **one chunk header for the whole body** (`chunk_len = data_len + 2`
on the first drain, later drains continue that same chunk, the trailing
`\r\n` is only written at `end()`). `flush()` in state `.chunk_len` just
flushes the underlying `Writer`, and since the stream is buffered the
partial chunk stays in the buffer — nothing is sent until the chunk is
terminated. This is std's design (one body = one chunk), not a bug.

## Result 2 — manual chunk framing on the raw `Writer`: ✅ immediate

Write the response head by hand, then for every event
`<hex len>\r\n<data>\r\n` followed by `flush()`:

```
[    0.2 ms] recv 163B  HTTP/1.1 200 OK … transfer-encoding: chunked
[  706.0 ms] recv  39B  21\r\ndata: {"i":1,…}\n\n\r\n
[ 1410.7 ms] recv  39B  21\r\ndata: {"i":2,…}\n\n\r\n
```

Arrival gaps 0.71 s / 0.70 s — each event lands the instant it is flushed.

## Decision

`GuiServer` serves `/api/events` with **manual HTTP/1.1 chunked framing**
on `stream.writer(io).interface`:

- head: `200`, `content-type: text/event-stream`, `cache-control: no-cache`,
  `connection: close`, `transfer-encoding: chunked`
- per event: `writeAll("{x}\r\n")`, `writeAll(frame)`, `writeAll("\r\n")`, `flush()`
- terminate: `0\r\n\r\n` + flush, then close the stream.

`connection: close` is correct for SSE (one long-lived response per
connection, no keep-alive reuse afterwards). Other endpoints keep using
`req.respond` / `respondStreaming` normally.

## Second finding — port 0 is unusable

`std.Io.net` in 0.17 has no `getsockname` / `localAddress` abstraction
(`netListenIp` returns a `Socket`; `Server` has `socket` + `options` only),
so after listening on port 0 there is **no way to learn the assigned port**
through std. Options:

1. Pick a random port in a high range and `listen` with `reuse_address`,
   retry on `AddressInUse` (≤ 16 tries). Chosen for #7.
2. Call `std.posix.getsockname` / Winsock `getsockname` directly — a
   platform split for one value; not worth it yet.

`--port <n>` stays exact; only the default (0 → "any") uses the retry loop.

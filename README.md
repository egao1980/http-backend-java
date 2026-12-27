# http-backend-java

ABCL backends for [`http-protocol`](https://github.com/egao1980/http-protocol) and [`ws-protocol`](https://github.com/egao1980/ws-protocol) over **`java.net.http`** (`HttpClient` + `WebSocket`).

## Why

Java’s HttpClient is full-featured (HTTP/1.1 + HTTP/2, redirects, async `CompletableFuture`, RFC 6455 WebSocket). On ABCL this beats reimplementing HTTP over libuv FDs.

Pair with [`event-backend-nio`](https://github.com/egao1980/event-backend-nio) for the JVM event loop.

## Usage

```lisp
(asdf:load-system "http-backend-java")
(let* ((b (http-backend-java:make-java-backend))
       (c (http-protocol:make-http-client b))
       (r (http-protocol:send b c
            (http-protocol:make-http-request :url "https://example.com/"))))
  (http-protocol:response-status r))
```

WebSocket: same `java-backend` is a `ws-backend` — `ws-protocol:connect` / `send-text` / `on-event`.

- `send-text`, `send-binary` and `ping` wait until the frame is written. On a closed connection, or when the write fails, they signal `ws-protocol:ws-connection-closed` (0.1.4; `ws-error-cause` has the Java exception of a failed write). `continue` drops the message.
- A message that java.net.http refuses, such as a ping over 125 octets, is a `ws-connection-error`; the connection stays open.
- Messages arrive as the peer sends them. One that comes before the `:message` handler is registered waits for it, until the first send.
- A text message arrives as one string, a binary one as octets, however the peer or java.net.http split it (before 0.1.4 each part was an event, and text came as the printed form of a Java buffer).
- `:max-message-octets` of `make-ws-client` (default 16 MiB): a longer message closes the connection with 1008, since java.net.http lets no client send 1009, and `:error` gets a `ws-protocol-error`. `:close-timeout` has no effect: java.net.http has no such setting.

## Requirements

- ABCL + JDK 11+ (21+ recommended)
- Optional: `--add-opens=java.base/java.util=ALL-UNNAMED` if header reflection complains

## Request options

- Headers: a request header replaces the client header of the same name, NIL removes it (`http-protocol:merge-headers`). `HttpClient` cannot leave out `User-Agent`, so a removed one is sent empty.
- `:timeout`: the total seconds, per attempt (default 30), until the response arrives (`HttpRequest.Builder.timeout`). Too late: `http-timeout-error`. Older JDKs stop counting at the response headers. `:connect` and `:read` alone have no effect.
- `:retry`: `http-protocol:call-with-retry` around `send`. `send-async` makes one attempt.
- `:accept-encoding`: as `http-protocol:accept-encoding-header-value` renders it.

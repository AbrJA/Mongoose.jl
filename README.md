<p align="center">
    <img width="220px" src="logo.png"/>
</p>

<h1 align="center">Mongoose.jl</h1>

<p align="center">
    <strong>Production-ready HTTP & WebSocket framework for Julia</strong><br>
    Powered by the battle-tested <a href="https://github.com/cesanta/mongoose">Mongoose C library</a>
</p>

<p align="center">
    <a href="https://AbrJA.github.io/Mongoose.jl/dev"><img src="https://img.shields.io/badge/docs-dev-blue.svg" alt="Documentation"/></a>
    <a href="https://github.com/AbrJA/Mongoose.jl/actions/workflows/CI.yml?query=branch%3Amain"><img src="https://github.com/AbrJA/Mongoose.jl/actions/workflows/CI.yml/badge.svg?branch=main" alt="Build Status"/></a>
    <img src="https://img.shields.io/badge/Julia-1.10+-purple.svg" alt="Julia 1.10+"/>
    <img src="https://img.shields.io/badge/license-GPL--2-green.svg" alt="License"/>
</p>

---

## ✨ Why Mongoose.jl?

- ⚡ **Fast** — precompiled cold start; `freeze!` compiles the route table so
  warm dispatch stays at ~180 ns (fixed routes) / ~500 ns (typed params) with
  minimal allocation.
- 🧪 **Testable without FFI** — `FakeTransport` drives the full pipeline in pure
  Julia: no ports, no C library, deterministic tests.
- 🧩 **Batteries included** — CORS, rate limiting, bearer/API-key/basic auth,
  gzip, ETag, security headers, structured logs, Prometheus metrics, health
  checks, static files.
- 📡 **Real-time built in** — WebSocket (including server-initiated push) and
  Server-Sent Events on the same port, with backpressure and graceful drain.
- 🔌 **Replaceable parts** — router, executor, and transport sit behind small
  protocols; the core has no FFI dependency and can be swapped or embedded.
- 🛡️ **Production defaults** — graceful shutdown on SIGINT **and SIGTERM**,
  request timeouts, header timeouts, connection caps, 503 backpressure, typed
  error handlers, dependency injection.

---

## 🚀 Quick Start

```julia
using Pkg; Pkg.add("Mongoose")
```

```julia
using Mongoose

app = App(4)

route!(app, :get, "/") do req
    text("Hello from Mongoose.jl!")
end

route!(app, :get, "/users/:id::Int") do req, id
    json(Dict("id" => id, "name" => "User $id"))
end

route!(app, :post, "/echo") do req
    json(parsejson(req); status=201)
end

start!(app; port=8080)
```

---

## 🧭 Routing

```julia
route!(app, :get, "/items",        req -> ...)
route!(app, :post, "/items",       req -> ...)
route!(app, :put, "/items/:id",    (req, id) -> ...)
route!(app, :patch, "/items/:id",  (req, id) -> ...)
route!(app, :delete, "/items/:id", (req, id) -> ...)
route!(app, :get, "/search", req -> ...)
```

Typed path parameters use `:name::Type` and arrive as a typed tuple (invalid
values are 400s, unless a later route serves the path). Wildcards capture the
rest of the path:

```julia
route!(app, :get, "/users/:id::Int",       (req, id)   -> ...)   # id::Int
route!(app, :get, "/price/:val::Float64",  (req, val)  -> ...)   # val::Float64
route!(app, :get, "/posts/:slug",          (req, slug) -> ...)   # slug::String
route!(app, :get, "/files/*path",          (req, path) -> ...)   # wildcard
```

**Groups** share a prefix and scoped middleware (composed as
`global → group → route` at dispatch time):

```julia
api = group("/api/v1", middleware=[
    ratelimit(max_requests=100, window_seconds=60),
    apikey("key-abc"; header_name="x-api-key"),
])

route!(api, :get, "/users", list_users)
route!(api, :post, "/users", create_user)

group!(api, "/admin", middleware=[bearer("admin-token")]) do admin
    route!(admin, :delete, "/users/:id::Int", delete_user)
end

mount!(app, api)
```

**Static routing (AOT/trim-safe)** — declare the whole table with `@routes` to
build a `StaticRouter`. Every path segment, capture type, method, and handler is
a type parameter, so dispatch is fully static and `juliac --trim=safe` builds a
working executable:

```julia
router = @routes begin
    get("/users", list_users)
    get("/users/:id::Int", get_user)
    get("/files/*path", serve_file)

    ws("/chat", (msg, client) -> Message("Echo: " * String(msg.data)))

    group("/api"; middleware=(bearer(token),)) do api
        get("/items", list_items)          # GET /api/items
    end
end
app = App(router = router)
```

**Compiled dispatch** — with the dynamic `Router`, register everything then
`freeze!` to close and compile the route table (later registration throws).
`start!` freezes automatically after bind, so an explicit `freeze!` is only
needed to close/compile before starting (fail-fast builds, tests):

```julia
freeze!(app)     # or freeze!(router) before App(router=router)
```

---

## 🧩 Middleware

Any callable `(req, next) → Response` is middleware — no subtyping needed.
Built-ins cover the common production stack:

```julia
app = use(app, security())                        # OWASP headers
app = use(app, health())                          # /healthz /readyz /livez (paths configurable)
app = use(app, metrics())                         # Prometheus /metrics
app = use(app, cors(origins="https://myapp.com")) # CORS + preflight
app = use(app, compress(min_size_bytes=1024))     # gzip
app = use(app, etag())                            # ETag + 304/412
app = use(app, logger())                          # access logs
app = use(app, ratelimit(max_requests=100, window_seconds=60))
app = use(app, bearer("secret"); paths=["/api"]) # path-scoped auth
app = use(app, apikey(["key-abc", "key-xyz"]))
app = use(app, basicauth("admin", ENV["ADMIN_PASSWORD"]))
serve!(app, "public"; uri_prefix="/static")             # C-level static files
```

**Registration rule** — functions that change the app's typed configuration
return a rebuilt `App`: `use`, `provide`, `trap`, `onstart`, `onstop`,
`background`. Functions that mutate shared build-phase state keep the bang:
`route!`, `ws!`, `serve!`.

Custom middleware — a closure or a small type:

```julia
app = use(app) do req, next
    t = time()
    res = next()
    @info "$(req.method) $(req.uri)" status=res.status ms=round((time()-t)*1000; digits=1)
    res
end
```

---

## 📨 Request & Response

```julia
body(req)                  # raw body
parsejson(req)             # JSON → Dict/Array/...
parseform(req)             # urlencoded body → Dict
parsemultipart(req)        # multipart body → Dict/MultipartFile
parsemultipart_parts(req)  # ordered parts Vector{Pair}, duplicates preserved
parsecookies(req)          # Cookie header → Dict
parsequery(req)            # whole query Dict (query(req, k) for typed lookups)
validate(req, CreateUser)  # parse + coerce + validate into a struct
query(req, "page", 1)      # typed query param with default
header(req, "authorization")
context(req)               # per-request Dict{Symbol,Any}
```

```julia
json(Dict("ok" => true))                  # 200, application/json
json(data; status=201, headers=["X-H" => "v"])
text("Hello!")                            # text/plain
html("<h1>Hi</h1>")
redirect("/new"; status=301)
Response(Json, """{"raw":true}""")        # pre-serialized body
```

Errors can be thrown or handled by status/type:

```julia
throw(NotFoundError("user 7"))            # → 404 automatically

app = trap(app, 404) do req
    json(Dict("error" => "not found"); status=404)
end

app = trap(app, AccountGone) do req, e      # typed exception handler
    json(Dict("error" => "gone"); status=410)
end
```

---

## 📡 WebSocket & SSE

```julia
ws!(app, "/chat";
    allowed_origins = ["https://myapp.com"],   # optional
    on_open = (req, client) -> begin           # false → 403
        client.state[:joined] = time()
        true
    end,
    on_message = (msg, client) -> begin
        db = service(client.request, Val(:db))  # DI, headers, remote_addr
        Message("Echo: " * String(msg.data))
    end,
    on_close = client -> @info "disconnected" id=client.id,
)

# Server-initiated push: every client of a path, or one specific client.
broadcastws(app, "/chat", "Server announcement")   # thread-safe, any task
sendws(app, client, "just for you")                # from a handler/task
```

Every callback receives a `WSClient` — `id`, `uri`, `request` (the handshake
request: DI services, headers, `remote_addr`), and per-connection `state`
created in `on_open` and released with the connection. Messages from one
connection may run concurrently on the worker pool; lock `state` mutations
when that matters.

WebSocket paths support the same typed captures as HTTP routes:

```julia
ws!(app, "/rooms/:id::Int") do msg, client
    Message("room $(client.params.id): $(msg.data)")   # params::NamedTuple
end
ws!(app, "/files/*rest") do msg, client
    Message("file $(client.params.rest)")
end
```

A capture that fails to parse is "no WS match" — the request falls through to
the HTTP pipeline (404). `@routes` blocks accept parametric `ws(...)` paths
too, with the same typed params and full AOT/trim support.

> WebSocket **handshakes run through the middleware pipeline**, so
> `use(app, bearer(...))`, `apikey`, `ratelimit`, `logger`, and path-scoped
> `use(app, mw; paths=["/ws"])` protect WS endpoints exactly like HTTP. A
> middleware that short-circuits (401/403/429) aborts the upgrade; `on_open`
> receives the same request (with DI services). Keep handshake middleware
> fast — it runs on the event-loop thread.
>
> Slow WS readers are protected too: pushes beyond `send_buffer_bytes`
> (default 1 MiB) unsent are dropped (not buffered), and
> `mongoose_ws_frames_dropped` counts them — clients resync on reconnect.
>
> Note: unmasked client frames are tolerated (Mongoose's parser does not
> enforce RFC 6455 §5.1 masking). Browsers always mask and there is no
> server-side security impact.

```julia
route!(app, :get, "/events") do req
    sse(req) do writer
        for i in 1:10
            emit(writer; data="Tick $i", event="update", id=string(i))
            sleep(1)
        end
    end
end
```

---

## ⚙️ Configuration

```julia
app = App(4;                         # N = worker pool; App() = sync inline
    queue_size         = 1024,       # pending requests before 503
    request_timeout_ms = 5_000,      # 0 = disabled (async mode)
    drain_timeout_ms   = 5_000,      # graceful shutdown budget
    max_body_bytes     = 1_048_576,
    header_timeout_ms  = 0,          # close conns that stall before headers
    body_timeout_ms    = 0,          # max time to receive a request body
    max_header_bytes   = 64 * 1024,  # request-header cap
    send_buffer_bytes  = 1_048_576,  # unsent bytes/conn (streams + WS)
    max_bg_tasks       = 0,          # 0 = auto (4×workers); runaway cap
    max_connections    = 0,          # 0 = unlimited
    ws_max_frame_bytes = 1_048_576,
    ws_idle_timeout_ms = 0,          # 0 = disabled
    ws_ordered         = true,       # ordered WS dispatch per connection
    tls                = nothing,    # TLSConfig(cert=…, key=…)
)
```

Units are explicit in every name: `_ms` for timeouts, `_seconds` for protocol
durations, `_bytes` for sizes. Optional values are disabled with `nothing`.

HTTPS is native:

```julia
app = App(; tls = TLSConfig(cert="path/to/cert.pem", key="path/to/key.pem"))
start!(app; port=8443)
```

---

## 🛡️ Production

- **Graceful shutdown** — SIGINT and SIGTERM drain in-flight requests and SSE
  streams, run `onstop` hooks, and stop workers (SIGTERM and normal exits go
  through Julia's `atexit` path; SIGINT is caught while `start!` blocks).
- **Backpressure** — the async executor bounds its queue and answers `503` when
  full; `max_connections`, `header_timeout_ms`, `body_timeout_ms`, and
  `max_header_bytes` protect against slow clients and oversized requests.
- **Observability** — `logger()` access logs, `metrics()` (request counters,
  latency histogram, and live gauges: connections, WS clients, streams,
  executor depth), and `health()` probes for Kubernetes.
- **Errors** — `trap` per status or per exception type; typed
  `HTTPError{status}` aliases map to responses automatically.
- **Introspection** — `isrunning(app)`, `url(app)`, `length(app)`,
  `matchroute(app, …)`, `hasroute(app, path)`.

```julia
app = onstart(app) do; @info "starting"; connect_database!() end
app = onstop(app)  do; @info "stopping"; close_database!() end

app = background(app) do
    while true
        cleanup_expired_sessions!()
        sleep(60)
    end
end
```

Dependency injection is a typed NamedTuple; `withservices` gives type-stable
access inside the closure:

```julia
app = App(; services=(db=connect_to_database(), cache=RedisPool()))

route!(app, :get, "/users") do req
    users = withservices(req) do svcs
        fetch_users(svcs.db)
    end
    json(users)
end
```

---

## 🧪 Testing Without a Server

`FakeTransport` runs the full pipeline — middleware, routing, serialization —
with no network and no FFI:

```julia
using Test, Mongoose

app = App()
route!(app, :get, "/hello", req -> json(Dict("msg" => "hi")))
app = use(app, cors())

client = FakeTransport(app)
resp = client(:get, "/hello")
@test resp.status == 200
@test contains(resp.body, "\"msg\"")
```

For deterministic async tests, `FakeExecutor` queues jobs on `submit!` and
runs them only when you call `run!`, in submission order:

```julia
fe = FakeExecutor()
submit!(fe, () -> "work")   # enqueued, not run
@test run!(fe) == ["work"]  # FIFO, inline, no threads
```

---

## 🔌 Pluggable Components

Each boundary is a replacement point: `App(router=my_router)`,
`App(n)` chooses the executor (or inject it explicitly and type-stably
with `App(executor=AsyncExecutor(n))`), and `AbstractTransport` declares its
capabilities (`supportsws`, `supportstls`, `supportsstream`).

Exports are the consumer surface; to *extend* the framework, import exactly
what you extend (required to add methods anyway):

```julia
import Mongoose: AbstractRouter, route!, matchroute, hasroute,
    Matched, NoMatch, MethodMismatch, Endpoint, SingleEndpoint

struct MyRouter <: AbstractRouter end
Mongoose.length(::MyRouter) = 0
# implement the protocol; see test/routing/query.jl for a full example
```

---

## 📚 Documentation & Examples

- **API reference**: [AbrJA.github.io/Mongoose.jl](https://AbrJA.github.io/Mongoose.jl/dev)
- **Examples**: [docs/src/examples.md](docs/src/examples.md) — REST, auth,
  streaming, WebSocket, middleware stacks, deployment patterns.
- **Changelog**: [CHANGELOG.md](CHANGELOG.md)

## RFC conformance & known limitations

Wire-level RFC checks live in `test/http/rfc.jl` and the suite: HTTP/1.1
requires exactly one valid `Host` (`400`) with strict authority syntax,
absolute-form targets validate their authority and use it as `Host`
(`400` on malformed), `OPTIONS *` answers `200` + `Allow`, `405` carries
`Allow` (HEAD included whenever GET exists), unrecognized methods answer
`501`, unsupported HTTP versions answer `505`, every response carries `Date`,
every `401` carries `WWW-Authenticate`, `Connection: close` is echoed,
CL+TE smuggling is dropped, HEAD/204/304 responses carry no body (204/304
bodies are stripped in Julia), repeated request field lines combine per RFC
9110 §5.3 (`Cookie` with `; `, `Set-Cookie` separate), `compress()` honors
`Accept-Encoding` qvalues/wildcards and merges `Vary`, ETag `304`s keep the
required caching headers, `Response` status codes must be 100–599, strict
IPv6/IPvFuture/zone authority validation runs for `Host` and absolute-form
targets, HTTP/1.0 streaming responses are close-delimited without
`Transfer-Encoding` (HTTP/1.1 stays chunked), and `Expect: 100-continue` is
answered with `100 Continue` (RFC 9110 §10.1.1).
Unsafe response header names/values or transport-framed headers
(`Content-Length`/`Transfer-Encoding`) are rejected at `Response`
construction and dropped at serialization as defense in depth.

- **HEAD**: GET routes answer HEAD automatically (body suppressed; an explicit
  `head!` route wins), and `Allow` lists HEAD whenever GET exists. Streaming
  GET handlers map to an empty buffered response on HEAD.
- **WebSocket**: messages from one connection are dispatched in arrival order
  by default (`ws_ordered=true`; one handler in flight per connection, waiting
  frames bounded by `queue_size`). `App(N; ws_ordered=false)` opts into
  concurrent handler execution for throughput (per-connection ordering is then
  not guaranteed). Handshakes require `Sec-WebSocket-Version: 13` (other
  versions get `426` + `Sec-WebSocket-Version: 13`, missing version `400`) and
  a valid 16-byte base64 `Sec-WebSocket-Key` (`400`). Frame-level checks (RSV,
  control frames, size, UTF-8) run in Julia; masking/fragmentation/close
  reassembly are delegated to the Mongoose C parser. Subprotocol selection is
  not implemented (the server omits `Sec-WebSocket-Protocol`).

Carried by the Mongoose C library or by design (backlog for a Mongoose_jll
helper update):

- `Content-Length` is emitted on `204`/`304`/HEAD responses — the C
  `mg_http_reply` path always writes it (RFC 9110 §8.6 forbids it for `204`
  and requires the `200` length for `304`/`HEAD`).
- Malformed framing (duplicate/invalid `Content-Length`, unknown
  `Transfer-Encoding`) is closed by the C parser without a `400`/`501`
  (fail-closed; request smuggling is prevented). The C parser also closes
  connections carrying duplicate `Connection` header lines without a response
  (Julia-side repeated-header combining applies to requests that reach it).
- HTTP/1.1 only (no HTTP/2); TLS 1.3 only.

## License

Distributed under the GPL-2 License. See [`LICENSE`](LICENSE) for details.

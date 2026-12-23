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
  warm dispatch stays at ~250 ns (fixed routes) / ~490 ns (typed params) with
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
- 🛡️ **Production features** — graceful shutdown on SIGINT **and SIGTERM**,
  optional request/header/body timeouts, connection caps, 503 backpressure,
  typed error handlers, dependency injection.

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
`route!`, `ws!`, `serve!`, `mount!`.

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

struct AccountGone <: Exception end       # your exception type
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
        # service(client.request, Val(:db)) for DI; client.request also has
        # headers and remote_addr.
        Message("Echo: " * String(msg.data))
    end,
    on_close = client -> begin
        @info "disconnected" id=client.id
    end,
)

# Server-initiated push: all clients of a path, or one specific client.
broadcastws(app, "/chat", "Server announcement")   # async executor; any task
sendws(app, client, "just for you")                # handler (sync) / any task (async)
```

Every callback receives a `WSClient` — `id`, `uri`, `request` (the handshake
request: DI services, headers, `remote_addr`), and per-connection `state`
created in `on_open` and released with the connection. Messages from one
connection are dispatched in arrival order by default (`ws_ordered=true`);
`App(N; ws_ordered=false)` opts into concurrent dispatch.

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

**WebSocket handshakes run through the middleware pipeline**, so
`use(app, bearer(...))`, `apikey`, `ratelimit`, `logger`, and path-scoped
`use(app, mw; paths=["/ws"])` protect WS endpoints exactly like HTTP. A
short-circuiting response (401/403/429) aborts the upgrade; `on_open`
receives the same request (with DI services). Keep handshake middleware fast
— it runs on the event-loop thread.

In async mode, slow WS readers are protected: unsent pushes beyond
`send_buffer_bytes` (default 1 MiB) are dropped (counted by
`mongoose_ws_frames_dropped`), not buffered. Unmasked client frames are
tolerated (Mongoose's parser does not enforce RFC 6455 §5.1 masking; browsers
always mask).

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
durations, `_bytes` for sizes. Optional headers/features are disabled with
`nothing` (e.g. `security(csp=nothing)`, `health(ready_path=nothing)`);
timeouts/size limits use `0` where noted.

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

**Lifecycle hooks and background work** — `onstart`/`onstop` run around
`start!`/`shutdown!` (open/close a pool before serving and during shutdown);
`background` registers a tracked task started with the server:

```julia
app = onstart(app) do
    @info "starting"
    connect_database!()
end

app = onstop(app) do
    @info "stopping"
    close_database!()
end

app = background(app) do
    while isrunning(app)
        cleanup_expired_sessions!()
        sleep(60)
    end
end
```

Hook errors are logged (startup continues, shutdown proceeds).
`shutdown!` waits up to `drain_timeout_ms` for background tasks to finish;
Julia tasks cannot be killed, so tasks still sleeping after the grace period
are left running.

**Dependency injection** — services are a typed `NamedTuple`; `withservices`
gives type-stable access inside the closure:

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

Each boundary is a replacement point: `App(router=my_router)` swaps the
router, `App()` runs inline (`SyncExecutor`), `App(n)` uses an `n`-worker
`AsyncExecutor` (or inject explicitly with `App(executor=…)`), and
`AbstractTransport` declares its capabilities (`supportsws`, `supportstls`,
`supportsstream`).

The facade exports the consumer surface; to *extend* the framework, import
the extension types and functions you extend:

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

Wire-level checks live in `test/http/rfc.jl`. Enforced in Julia:

- **HTTP**: strict `Host`/authority validation (incl. IPv6/IPvFuture) and
  `400`/close on malformed `Host` or unsupported HTTP versions (`505`);
  absolute-form targets use their authority; `OPTIONS *`, `405 Allow`
  (HEAD-aware), `501` unknown methods, `Date` on every response, `401`
  `WWW-Authenticate`, `Connection: close` echo, and CL+TE smuggling drop.
- **Response/request semantics**: `Response` status `100..599`; response
  headers reject/drop CR/LF/CTLs and `Content-Length`/`Transfer-Encoding`;
  repeated request headers combine (`Cookie` with `; `, `Set-Cookie`
  separate); ETag `304` keeps caching headers; `Accept-Encoding`
  qvalues/wildcards merge `Vary`; `HEAD`/`204`/`304` bodies are suppressed;
  HTTP/1.0 streams are close-delimited (HTTP/1.1 chunked);
  `Expect: 100-continue` gets `100 Continue`.
- **Routing/WS**: `GET` routes answer `HEAD` (explicit `head!` wins);
  WS handshakes run through middleware (`use(app, bearer(...))`, `apikey`,
  …), ordered per connection by default (`ws_ordered=true`), require
  version 13/key (400/426), and validate RSV/control/size/UTF-8 frames.

Known limitations (C library / JLL backlog):

- `Content-Length` is emitted on `204`/`304`/HEAD responses (RFC 9110 §8.6).
- Malformed framing (duplicate/invalid CL, unknown TE) and duplicate
  `Connection` lines are closed silently by C instead of `400`/`501`.
- HTTP/1.1 only, TLS 1.3 only; WS masking/fragmentation/close reassembly is
  delegated to C, and subprotocols are not implemented.

## License

Distributed under the GPL-2 License. See [`LICENSE`](LICENSE) for details.

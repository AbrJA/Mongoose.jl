# Examples

## Hello World

```julia
using Mongoose

router = Router()
route!(router, :get, "/", req -> text("Hello, World!"))

app = App(; router=router)
start!(app; port=8080)
```

## HTTPS Server (TLS)

```julia
using Mongoose

router = Router()
route!(router, :get, "/secure", req -> text("secure ok"))

app = App(; router=router, tls=TLSConfig(cert="path/to/cert.pem", key="path/to/key.pem"))
start!(app; port=8443)
```

## REST API with Typed Parameters

```julia
using Mongoose

router = Router()

# String parameter (default)
route!(router, :get, "/greet/:name", (req, name) -> text("Hello, $name!"))

# Typed integer — /users/abc returns 400 automatically
route!(router, :get, "/users/:id::Int", (req, id) ->
    json(Dict("id" => id, "type" => string(typeof(id))))
)

# Float parameter
route!(router, :get, "/price/:amount::Float64", (req, amount) -> begin
    tax = amount * 0.16
    json(Dict("amount" => amount, "tax" => tax))
end)

# Wildcard catch-all
route!(router, :get, "/files/*path", (req, path) ->
    text("Requested: $path")
)

app = App(4; router=router)
start!(app; port=8080)
```

## Frozen Router (Compiled Dispatch)

Once all routes are registered, `freeze!(router)` closes the table and
compiles it: each route's terminal (handler + scoped middleware) is pre-baked
with the handler's concrete type captured, and parametric matching walks the
raw path with byte indices — no per-request path split, no closure/concat
allocation. Dispatch semantics stay identical; only registration is locked.

```julia
using Mongoose

router = Router()

route!(router, :get, "/users/:id::Int", (req, id) -> json(Dict("id" => id)))
route!(router, :post, "/users", req -> json(Dict("created" => true); status=201))
route!(router, :get, "/files/*path", (req, path) -> text("Requested: $path"))

freeze!(router)   # route!/ws! throw RouteError from here on

app = App(4; router=router)
start!(app; port=8080)
```

Freezing also provides the closed-table guarantee AOT builds need: with no
runtime registration, the route table can be compiled once and pruned. For
`juliac --trim=safe` builds use `@routes`/`StaticRouter`, which declares the
table at compile time (0 trim-verifier errors — see the AOT section in
[Performance & Deployment](@ref)); the dynamic `Router` is the JIT profile.

## Static Routes (`@routes`)

Declare the whole table up front when you want fully static dispatch or an AOT
build:

```julia
router = @routes begin
    get("/hello", req -> text("hello"))
    get("/users/:id::Int", (req, id) -> json((id = id,)))
    get("/files/*path", (req, path) -> text("Requested: $path"))
    post("/echo", req -> text(body(req)); middleware = (cors(),))
    ws("/chat", (msg, client) -> WSMessage("Echo: " * String(msg.data)); on_open = (req, client) -> true)

    group("/api"; middleware = (bearer(token),)) do api
        get("/items", list_items)                    # GET /api/items
        group("/admin"; middleware = (require_admin,)) do admin
            delete("/items/:id::Int", delete_item)   # DELETE /api/admin/items/:id
        end
    end
end

app = App(; router = router)
start!(app; port = 8080)
```

`group(...) do … end` is expanded at compile time: paths are prefixed and
middleware tuples concatenated (outer group → inner group → route), so groups
add no runtime structure and stay trim-safe. `ws(...)` declares typed WebSocket
endpoints (exact paths, `on_open`/`on_close`/`allowed_origins`); upgrade and
message dispatch resolve the concrete handlers.

Semantics match the dynamic `Router`: literal routes win over patterns,
patterns resolve in declaration order, a bare `"*"` is the final fallback, a
path match with the wrong method answers `405` with the `Allow` set, and an
unrecognized method token answers `501` (RFC 9110 §15.6.2). The table is
closed by construction — `route!`/`ws!` on a `StaticRouter` throw.

## Query Parameters

Use the `query()` helper for type-safe access with automatic parsing:

```julia
using Mongoose

router = Router()

route!(router, :get, "/search", req -> begin
    q     = query(req, "q", "")       # String default
    page  = query(req, "page", 1)     # Auto-parsed to Int
    limit = query(req, "limit", 10)   # Auto-parsed to Int
    active = query(req, "active", true)  # Auto-parsed to Bool

    json(Dict("query" => q, "page" => page, "limit" => limit, "active" => active))
end)

app = App(4; router=router)
start!(app; port=8080)
```

## JSON Request and Response

JSON is built-in via JSON — no setup required:

```julia
using Mongoose

router = Router()

# Return JSON responses using json() helper
route!(router, :get, "/users/:id::Int", (req, id) ->
    json(Dict("id" => id, "name" => "User $id", "active" => true))
)

# Parse JSON request body with parsejson()
route!(router, :post, "/users", req -> begin
    data = parsejson(req)  # JSON object (AbstractDict) / array
    json(Dict("created" => data["name"]); status=201)
end)

# Typed request validation into a struct
struct CreateUser
    name::String
    email::String
    age::Int
end

# Typed JSON decode; malformed/mismatched bodies throw BadRequestError (400)
route!(router, :post, "/users/parsed", req -> begin
    user = parsejson(req, CreateUser)
    json(Dict("name" => user.name); status=201)
end)

route!(router, :post, "/users/typed", req -> begin
    user = validate(req, CreateUser)  # typed decode; throws ValidationError (422)
    json(Dict("name" => user.name, "email" => user.email))
end)

app = App(4; router=router)
start!(app; port=8080)
```

## Multipart File Upload

```julia
using Mongoose

router = Router()

route!(router, :post, "/upload", req -> begin
    parts = parsemultipart(req)  # Dict{String, Union{String, MultipartFile}}
    isempty(parts) && return json(Dict("error" => "No files"); status=400)

    for (name, value) in parts
        # value is a String (form field) or MultipartFile (uploaded file)
    end

    file = parts["avatar"]::MultipartFile
    json(Dict("files" => [file.filename], "size" => length(file.data)); status=201)
end)
```

Use `multipartparts(req)` (ordered `Vector{Pair{String,Union{String,MultipartFile}}}`)
when you need duplicate field names or validation of multiple file parts:

```julia
route!(router, :post, "/upload-one", req -> begin
    files = [v for (k, v) in multipartparts(req)
             if k == "file" && v isa MultipartFile]
    length(files) == 1 || throw(BadRequestError("exactly one file required"))
    json((size = length(files[1].data),))
end)

app = App(4; router=router, max_body_bytes=10_000_000)  # 10MB limit
start!(app; port=8080)
```

For the common single-file field, `multipartfile(req, field)` returns the
first matching `MultipartFile` (with a zero-copy `data` view) or `nothing`.
`eachmultipart(req)` returns an iterator over `(name, value)` pairs without
building a `Vector{Pair}`; both validate the complete body before returning
or iterating:

```julia
route!(router, :post, "/avatar", req -> begin
    file = multipartfile(req, "avatar")
    file === nothing && throw(BadRequestError("avatar required"))
    json((name = file.filename, size = length(file.data)))
end)
```

## Middleware Stack

```julia
using Mongoose

router = Router()
route!(router, :get, "/", req -> json(Dict("status" => "ok")))
route!(router, :get, "/api/data", req -> json(Dict("data" => [1,2,3])))

app = App(4; router=router)

# Middleware runs in registration order
app = use(app, securityheaders())                                     # Security headers
app = use(app, health())                                       # /healthz, /readyz, /livez
app = use(app, metrics())                                      # GET /metrics
app = use(app, cors(origins="*"))                              # CORS headers
app = use(app, compress(min_size_bytes=1024))                  # GZip compression
app = use(app, logger())                                       # Access logs
app = use(app, ratelimit(max_requests=100, window_seconds=60)) # Rate limiting
app = use(app, bearer(t -> t == "secret"); paths=["/api"])     # Auth on /api only

start!(app; port=8080)
```

## Custom Middleware

```julia
using Mongoose

struct RequestTimer <: Mongoose.AbstractMiddleware end

function (::RequestTimer)(req::Request, next::Function)
    t = time()
    res = next()
    elapsed = round((time() - t) * 1000, digits=1)
    @info "$(req.method) $(req.uri)" status=res.status ms=elapsed
    return res
end

router = Router()
route!(router, :get, "/", req -> text("hello"))

app = App(4; router=router)
app = use(app, RequestTimer())
start!(app; port=8080)
```

## Route Groups

```julia
using Mongoose

router = Router()

# Public routes
route!(router, :get, "/", req -> json(Dict("msg" => "welcome")))

# API group with scoped middleware
api = group("/api/v1", middleware=[
    ratelimit(max_requests=100, window_seconds=60),
    apikey(header_name="x-api-key", keys=Set(["my-key"])),
])

route!(api, :get, "/users", req -> json(Dict("users" => [])))
route!(api, :post, "/users", req -> begin
    data = parsejson(req)
    json(Dict("created" => data["name"]); status=201)
end)
route!(api, :get, "/users/:id::Int", (req, id) -> json(Dict("id" => id)))

# Nested admin group
group!(api, "/admin", middleware=[bearer(t -> t == "admin-secret")]) do admin
    route!(admin, :delete, "/users/:id::Int", (req, id) ->
        json(Dict("deleted" => id))
    )
end

mount!(router, api)

app = App(4; router=router)
start!(app; port=8080)
```

## WebSocket

```julia
using Mongoose

router = Router()

route!(router, :get, "/", req -> html("""
    <script>
    const ws = new WebSocket("ws://localhost:8080/ws");
    ws.onmessage = e => console.log(e.data);
    ws.on_open = () => ws.send("hello");
    </script>
    <p>Check console</p>
"""))

ws!(router, "/ws";
    on_open = (req, client) -> begin
        auth = get(req.headers, "authorization", nothing)
        # Return false to reject with 403
        @info "WS connected" uri=req.uri
        true
    end,
    on_message = (msg, client) -> WSMessage("Echo: " * String(msg.data)),
    on_close = client -> @info "WS disconnected"
)

app = App(4; router=router, ws_idle_timeout_ms=60_000)
start!(app; port=8080)
```

The handshake is a normal request through the middleware pipeline, so global
and path-scoped middleware protect WS endpoints too:

```julia
app = use(app, bearer(validate_token))                 # every route, WS included
app = use(app, ratelimit(max_requests=10); paths=["/ws"])
```

A middleware that short-circuits (401/403/429) aborts the upgrade; otherwise
`on_open` receives the same `Request` the middleware saw (DI services
attached). Handshake middleware runs on the event-loop thread, so keep it
fast.

Every callback receives a [`WSClient`](@ref): `id`, `uri`, the handshake
`request` (DI services, headers, `remote_addr`), and a per-connection `state`
dict created in `on_open` and released in `on_close`. Messages from one
connection may run concurrently on the worker pool; lock `state` mutations
when that matters.

WS paths take the same typed captures as HTTP routes (`:id::Int`, `:slug`,
`*rest`), delivered as `client.params`:

```julia
ws!(router, "/rooms/:id::Int";
    on_open = (req, client) -> subscribe_room(client.params.id),
    on_message = (msg, client) -> WSMessage("room $(client.params.id): $(msg.data)"),
    on_close = client -> unsubscribe_room(client.params.id),
)
```

A capture that fails to parse means "no WS match": the request falls through
to the HTTP pipeline (404). `@routes` blocks accept parametric `ws(...)`
paths with the same typed params and stay fully static (AOT/trim-safe).

## WebSocket Server Push (`broadcastws`)

WebSockets can also be *pushed* to: send a frame to every open client of a
path from any task (background housekeeping, event relays, request handlers).
Frames route through the same thread-safe reply queue the worker pool uses
and are actually sent on the poll thread, so no C connection is ever touched
from another thread.

```julia
using Mongoose
import JSON

router = Router()

# Clients subscribe to stock updates
ws!(router, "/stock";
    on_message = (msg, client) -> WSMessage("pong: " * String(msg.data)),
)

app = App(4; router=router)

# Broadcast a stock event to everyone currently connected to /stock
broadcastws(app, "/stock", JSON.json(Dict("event" => "low", "sku" => "SHOP-MUG-6")))

start!(app; port=8080)
```

Requires an async executor (`workers > 0`); stale/closed connections are
dropped silently.

`sendws(app, client, data)` pushes to **one** client (a `WSClient` captured
from `on_open`/`on_message`), through the same reply queue:

```julia
ws!(app, "/alerts";
    on_open = (req, client) -> (register_session(client); true),
    on_message = (msg, client) -> (sendws(app, client, "ack"); nothing),
)
```

## Server-Sent Events (SSE)

```julia
using Mongoose

router = Router()

route!(router, :get, "/events", req ->
    sse(req) do writer
        for i in 1:10
            emit(writer; data="Tick $i", event="heartbeat", id=string(i))
            sleep(1)
        end
        emit(writer; data="done", event="close")
    end
)

route!(router, :get, "/", req -> html("""
    <script>
    const es = new EventSource("/events");
    es.addEventListener("heartbeat", e => console.log(e.data));
    es.addEventListener("close", e => { console.log("done"); es.close(); });
    </script>
    <p>Check console for SSE events</p>
"""))

app = App(4; router=router)
start!(app; port=8080)
```

## Static File Serving

```julia
using Mongoose

router = Router()
route!(router, :get, "/", req -> redirect("/static/index.html"))

app = App(4; router=router)

# Serve files from "public/" directory at /static/* prefix
# Supports Range requests, ETag, and gzip (handled at C level)
assets!(app, "public"; prefix="/static")

start!(app; port=8080)
```

## Cookies

```julia
using Mongoose

router = Router()

route!(router, :post, "/login", req -> begin
    c = Cookie("session", "abc123";
        httponly = true,
        secure   = true,
        max_age  = 3600,
        samesite = :strict,
    )
    setcookie(c)  # serialize to a Set-Cookie header value; add it as a response header:
    json(Dict("logged_in" => true); headers=["Set-Cookie" => setcookie(c)])
end)

route!(router, :get, "/profile", req -> begin
    jar = parsecookies(req)
    session = get(jar, "session", nothing)
    session === nothing && return json(Dict("error" => "unauthorized"); status=401)
    json(Dict("session" => session))
end)

app = App(4; router=router)
start!(app; port=8080)
```

## Custom Error Responses

```julia
using Mongoose

router = Router()
route!(router, :get, "/", req -> json(Dict("ok" => true)))

app = App(4; router=router)

# Static error responses
app = trap(app, 500, json(Dict("error" => "Internal Server Error"); status=500))
app = trap(app, 413, json(Dict("error" => "Payload too large"); status=413))

# Dynamic error handler (handler receives the request)
app = trap(app, 404) do req
    json(Dict("error" => "Not found", "path" => req.uri); status=404)
end

start!(app; port=8080)
```

## Dependency Injection

```julia
using Mongoose

# Example: share a database connection
struct FakeDB
    users::Dict{Int,String}
end

router = Router()

route!(router, :get, "/users/:id::Int", (req, id) -> begin
    db = withservices(req) do svcs
        svcs.db                       # concrete type → type-stable
    end
    name = get(db.users, id, nothing)
    name === nothing && return json(Dict("error" => "not found"); status=404)
    json(Dict("id" => id, "name" => name))
end)

app = App(4; router=router)
app = provide(app, (db = FakeDB(Dict(1 => "Alice", 2 => "Bob")),))

start!(app; port=8080)
```

## Background Tasks & Lifecycle Hooks

```julia
using Mongoose

router = Router()
route!(router, :get, "/", req -> text("running"))

app = App(4; router=router)

app = onstart(app) do
    @info "Server started, seeding data..."
end

app = onstop(app) do
    @info "Graceful shutdown complete"
end

app = background(app) do
    while true
        @info "Background tick" time=time()
        sleep(30)
    end
end

start!(app; port=8080)
```

## GZip Compression

```julia
using Mongoose

router = Router()

# Large response that benefits from compression
route!(router, :get, "/data", req -> begin
    large_data = Dict("items" => [Dict("id" => i, "value" => "x"^100) for i in 1:100])
    json(large_data)
end)

app = App(4; router=router)

# Compress responses larger than 1KB when client accepts gzip
app = use(app, compress(min_size_bytes=1024))

start!(app; port=8080)
```

## Testing with FakeTransport

`FakeTransport` is the FFI-free reference transport:
it dispatches requests through the full pipeline with **no server and no
`Mongoose_jll`**, so tests never bind a port.

```julia
using Test, Mongoose

# Setup
router = Router()
route!(router, :get, "/hello", req -> json(Dict("msg" => "hi")))
route!(router, :post, "/echo", req -> begin
    data = parsejson(req)
    json(data; status=201)
end)

app = App(; router=router)
app = use(app, cors())

client = FakeTransport(app)   # or: FakeTransport(app)

# Test GET
resp = client(:get, "/hello")
@test resp.status == 200
@test contains(resp.body, "\"msg\"")

# Test POST with JSON body
resp = client(:post, "/echo";
    body = """{"name": "Alice"}""",
    headers = ["Content-Type" => "application/json"],
)
@test resp.status == 201
@test contains(resp.body, "Alice")

# Test with query parameters
resp = client(:get, "/hello"; query=Dict("foo" => "bar"))
@test resp.status == 200
```

For deterministic async tests, `FakeExecutor` mirrors the `AsyncExecutor`
contract (queued `submit!`, `haspending`, `start!`/`stop!`) but never spawns
workers: jobs run only when the test calls `drain!`, inline in submission
order — no threads, no sleeps.

```julia
import Mongoose: submit!, haspending, drain!
fe = FakeExecutor()
@test submit!(fe, () -> "first") == true   # enqueued, not run
@test haspending(fe)
@test drain!(fe) == ["first"]                # FIFO, inline
@test !haspending(fe)
```

## Production Configuration

```julia
using Mongoose

router = Router()
# ... define routes ...

app = App(parse(Int, get(ENV, "WORKERS", "4"));   # workers from the environment
    router          = router,
    queue_size       = 2048,
    max_body_bytes        = 4_000_000,       # 4MB
    request_timeout_ms = 30_000,          # 30s
    drain_timeout_ms   = 10_000,          # 10s graceful shutdown
    ws_idle_timeout_ms = 120_000,         # 2min WS idle
    header_timeout_ms  = 10_000,          # close conns that stall before headers
    body_timeout_ms    = 30_000,          # max time to receive a request body
    max_header_bytes   = 64 * 1024,       # request-header cap
    send_buffer_bytes  = 1_048_576,       # unsent bytes/conn (streams + WS)
    max_bg_tasks       = 0,               # 0 = auto (4×workers); runaway + background cap
    max_connections    = 10_000,          # refuse beyond this many open conns
)

# Full middleware stack
app = use(app, securityheaders())
app = use(app, health(ready_check = () -> true))
# Custom probes: health(health_path="/health", ready_path="/ready", live_path=nothing)
app = use(app, metrics())
app = use(app, cors(origins=get(ENV, "CORS_ORIGINS", "*")))
app = use(app, compress(min_size_bytes=1024))
app = use(app, logger())

# Error responses
app = trap(app, 500, json(Dict("error" => "Internal error"); status=500))
app = trap(app, 413, json(Dict("error" => "Too large"); status=413))
app = trap(app, 503, json(Dict("error" => "Overloaded"); status=503))

# Services
app = provide(app, (env = get(ENV, "APP_ENV", "production"),))

# Static assets
assets!(app, "public"; prefix="/static")

start!(app; host="0.0.0.0", port=parse(Int, get(ENV, "PORT", "8080")))
```

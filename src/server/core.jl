"""
    Core server types — App, configuration constants, and lifecycle hooks.
"""

# --- RAII Manager for C library lifecycle ---

"""
    Manager — RAII wrapper around the Mongoose C `mg_mgr` struct.
"""
mutable struct Manager
    ptr::Ptr{Cvoid}
    function Manager(; empty::Bool=false)
        empty && return new(C_NULL)
        mg_log_set_level(MG_LL_NONE)
        ptr = mgjl_mgr_new()
        ptr == C_NULL && throw(ServerError("Failed to allocate manager memory"))
        return new(ptr)
    end
end

function free!(manager::Manager)
    if manager.ptr != C_NULL
        mgjl_mgr_free(manager.ptr)
        manager.ptr = C_NULL
    end
end

# --- TLS Configuration ---

Base.@kwdef struct TLSConfig
    cert::Union{String,Vector{UInt8}} = ""
    key::Union{String,Vector{UInt8}} = ""
    ca::Union{String,Vector{UInt8}} = ""
    name::String = ""
    skip_verification::Bool = false
end

function Base.show(io::IO, t::TLSConfig)
    print(io, "TLSConfig(cert=", isempty(t.cert) ? "none" : "set",
          ", key=", isempty(t.key) ? "none" : "set",
          ", ca=", isempty(t.ca) ? "none" : "set",
          ", name=", repr(t.name), ", skip_verification=", t.skip_verification, ")")
end

@doc """
    TLSConfig(; cert, key, ca="", name="", skip_verification=false)

TLS options for HTTPS/WSS servers, passed to `start!(app; tls=TLSConfig(...))`.
`cert`, `key`, and `ca` accept file paths, PEM strings, or raw bytes.

The `Mongoose_jll` build uses Mongoose's built-in TLS, which is **TLS 1.3
only** — clients pinned to TLS 1.2 (older runtimes, some corporate proxies)
cannot connect; terminate at a reverse proxy or rebuild the JLL against
OpenSSL if you need 1.2.

Setting `ca` enables **mutual TLS**: the server then requires a client
certificate signed by that CA (a handshake without one fails). TLS handshakes
have no C-level timeout, so configure `header_timeout_ms` (the accept-time
sweep reclaims stalled handshakes) and `max_connections` on public TLS
listeners.
""" TLSConfig

# --- Active streaming responses (chunk channels drained by the event loop) ---

"""
    ActiveStream — one in-flight streaming response.

    The producer writes chunks to `channel` from a separate task; the event
    loop drains the channel on the poll thread (`drain_streams!`) and sends
    bytes via the C connection (which is not thread-safe). `chunked` selects
    HTTP/1.1 chunk framing; HTTP/1.0 streams are raw close-delimited bytes.
"""
mutable struct ActiveStream
    channel::Channel{Union{Vector{UInt8},Nothing}}
    conn::MgConnection
    done::Bool
    chunked::Bool   # false for HTTP/1.0 (raw close-delimited body)
end

# --- ServerConfig — Immutable configuration separated from runtime state ---

"""
    ServerConfig — Immutable tuning parameters for the server.

    Separated from `App` runtime state to clearly distinguish what's
    configuration (set once) vs what changes during execution.
"""
struct ServerConfig
    poll_timeout_ms::Int
    max_body_bytes::Int
    drain_timeout_ms::Int
    request_timeout_ms::Int
    ws_max_frame_bytes::Int
    ws_idle_timeout_ms::Int
    header_timeout_ms::Int
    body_timeout_ms::Int
    max_header_bytes::Int
    send_buffer_bytes::Int
    max_bg_tasks::Int
    max_connections::Int
    workers::Int
    queue_size::Int
    ws_ordered::Bool
    dev_world::Bool

    function ServerConfig(;
                          poll_timeout_ms::Integer=1,
                          max_body_bytes::Integer=MAX_BODY_BYTES,
                          drain_timeout_ms::Integer=DRAIN_TIMEOUT_MS,
                          request_timeout_ms::Integer=0,
                          ws_max_frame_bytes::Integer=MAX_BODY_BYTES,
                          ws_idle_timeout_ms::Integer=0,
                          header_timeout_ms::Integer=0,
                          body_timeout_ms::Integer=0,
                          max_header_bytes::Integer=DEFAULT_MAX_HEADER_BYTES,
                          send_buffer_bytes::Integer=DEFAULT_SEND_BUFFER_BYTES,
                          max_bg_tasks::Integer=0,
                          max_connections::Integer=0,
                          workers::Integer=0,
                          queue_size::Integer=1024,
                          ws_ordered::Bool=true,
                          dev_world::Bool=false)
        max_body_bytes > 0 || throw(ServerError("max_body_bytes must be > 0"))
        max_body_bytes <= C_RECV_CEILING_BYTES ||
            throw(ServerError("max_body_bytes must be <= $C_RECV_CEILING_BYTES bytes " *
                              "(the C receive buffer resets larger uploads before a 413 can be sent)"))
        ws_max_frame_bytes > 0 || throw(ServerError("ws_max_frame_bytes must be > 0"))
        ws_max_frame_bytes <= C_RECV_CEILING_BYTES ||
            throw(ServerError("ws_max_frame_bytes must be <= $C_RECV_CEILING_BYTES bytes"))
        poll_timeout_ms >= 0 || throw(ServerError("poll_timeout_ms must be >= 0"))
        drain_timeout_ms >= 0 || throw(ServerError("drain_timeout_ms must be >= 0"))
        request_timeout_ms >= 0 || throw(ServerError("request_timeout_ms must be >= 0"))
        header_timeout_ms >= 0 || throw(ServerError("header_timeout_ms must be >= 0"))
        body_timeout_ms >= 0 || throw(ServerError("body_timeout_ms must be >= 0"))
        max_header_bytes >= 0 || throw(ServerError("max_header_bytes must be >= 0"))
        max_header_bytes <= C_RECV_CEILING_BYTES ||
            throw(ServerError("max_header_bytes must be <= $C_RECV_CEILING_BYTES bytes"))
        send_buffer_bytes >= 0 || throw(ServerError("send_buffer_bytes must be >= 0"))
        max_bg_tasks >= 0 || throw(ServerError("max_bg_tasks must be >= 0"))
        max_connections >= 0 || throw(ServerError("max_connections must be >= 0"))
        workers >= 0 || throw(ServerError("workers must be >= 0"))
        workers > 0 && queue_size > 0 || workers == 0 ||
            throw(ServerError("queue_size must be > 0 when workers > 0"))
        # 0 = auto: four runaways per worker (the concurrency budget).
        bg_cap = max_bg_tasks == 0 ? 4 * max(Int(workers), 1) : Int(max_bg_tasks)
        new(Int(poll_timeout_ms), Int(max_body_bytes), Int(drain_timeout_ms),
            Int(request_timeout_ms), Int(ws_max_frame_bytes), Int(ws_idle_timeout_ms),
            Int(header_timeout_ms), Int(body_timeout_ms), Int(max_header_bytes),
            Int(send_buffer_bytes), bg_cap, Int(max_connections), Int(workers), Int(queue_size),
            Bool(ws_ordered), Bool(dev_world))
    end
end

# --- App — unified server type ---

"""
    RequestSlot — poll-loop deadline/in-flight state for one async HTTP request.

    The worker owns execution; the poll thread only checks `deadline_ns` and
    sends `504` if it expires. `req` supplies the timeout error page / close
    echo; the monotonic connection id in `connections` prevents a late reply
    from touching a reused or closed connection. `runaway` marks a timed-out
    handler whose late reply is still owed to worker accounting.
"""
mutable struct RequestSlot
    conn::MgConnection
    req::Request
    deadline_ns::UInt64
    runaway::Bool
    RequestSlot(conn::MgConnection, req::Request, deadline_ns::UInt64) =
        new(conn, req, deadline_ns, false)
end

"""
    ConnState — single per-connection runtime record (poll thread).

    Consolidates the old five pointer-keyed Dicts: slowloris header/body
    deadlines (`headers_ns`/`body_ns`, 0 = not pending), cached peer address,
    HTTP/1.0 flag, WebSocket generation id and in-flight async HTTP request id.
    Recycled through `RunState.conn_pool` on close.
"""
mutable struct ConnState
    headers_ns::UInt64
    body_ns::UInt64
    addr::Union{Nothing,String}   # nothing = not resolved; "" = resolved to no peer IP
    http10::Bool
    ws_id::Int
    req_id::Int
    ConnState() = new(UInt64(0), UInt64(0), nothing, false, 0, 0)
end

@inline function reset_conn_state!(st::ConnState)
    st.headers_ns = UInt64(0)
    st.body_ns = UInt64(0)
    st.addr = nothing
    st.http10 = false
    st.ws_id = 0
    st.req_id = 0
    return st
end

"""
    RunState — per-instance mutable runtime, owned by App.

    Everything that changes while the server runs lives here: connection
    tracking (HTTP in-flight, WebSockets, active streams), the C manager and
    event-loop task, TLS material, lifecycle atomics, and background tasks.
    Configuration (`ServerConfig`), routes, middleware, errors and services
    are all build-phase state on `App` itself.
"""
mutable struct RunState
    running::Threads.Atomic{Bool}
    master::Union{Nothing,Task}
    url::Union{Nothing,String}
    manager::Manager
    tls::Union{Nothing,TLSConfig}
    ws_clients::Dict{Int,Kernel.WSConn}
    ws_bcast::Dict{String,Vector{Int}}   # immutable-per-path broadcast snapshot (COW)
    ws_pending::Dict{Int,Kernel.WSPending}  # ordered WS dispatch FIFOs (poll thread)
    ws_lock::Threads.SpinLock     # guards ws_clients + ws_bcast swap
    id_seq::Threads.Atomic{UInt64}       # X-Request-Id sequence
    conn_seq::Threads.Atomic{UInt64}     # Connection id sequence (HTTP async + WS)
    connections::Dict{Int,MgConnection}  # Transport-side in-flight (async): id → conn
    requests::Dict{Int,RequestSlot}      # Timed async requests + runaways (poll thread)
    timed_order::Vector{Tuple{UInt64,Int}}  # Insertion order; deadlines non-decreasing
    timed_head::Int                      # First live/stale entry in timed_order
    runaways::Threads.Atomic{Int}        # Count of timed-out handlers still in workers
    streams::Dict{Int,ActiveStream}      # Streaming responses drained by the loop
    conns::Dict{Ptr{Cvoid},ConnState}    # Per-connection state (poll thread)
    conn_pool::Vector{ConnState}         # Recycled ConnState objects
    ws_dropped::Threads.Atomic{UInt64}   # WS pushes dropped (queue full / send cap)
    bg_tasks::Vector{Task}
    bg_lock::Threads.SpinLock            # guards bg_tasks (workers push)
    wake_id::Culong                      # listener id for mg_wakeup() (0 = disabled)
    wakeups::Threads.Atomic{UInt64}      # MG_EV_WAKEUP events delivered
    cb_root::Union{Nothing,Base.CFunction}  # roots the per-server C callback closure
    scratch_done::Vector{Int}            # reusable drain_streams! id buffer (poll thread)
    scratch_stale::Vector{Ptr{Cvoid}}    # reusable connection sweep buffer (poll thread)
    scratch_ws_ids::Vector{Int}          # reusable WS idle-sweep id buffer (poll thread)
    tx_buf::Vector{UInt8}                # reusable stream-drain coalescing buffer
    hdr_buf::Vector{UInt8}               # reusable response-header block buffer (poll thread)
end

RunState() = RunState(Threads.Atomic{Bool}(false), nothing, nothing, Manager(empty=true), nothing,
    Dict{Int,Kernel.WSConn}(), Dict{String,Vector{Int}}(), Dict{Int,Kernel.WSPending}(), Threads.SpinLock(),
    Threads.Atomic{UInt64}(0), Threads.Atomic{UInt64}(0),
    Dict{Int,MgConnection}(), Dict{Int,RequestSlot}(),
    Tuple{UInt64,Int}[], 1, Threads.Atomic{Int}(0),
    Dict{Int,ActiveStream}(),
    Dict{Ptr{Cvoid},ConnState}(), ConnState[],
    Threads.Atomic{UInt64}(0), Task[], Threads.SpinLock(), Culong(0), Threads.Atomic{UInt64}(0), nothing,
    Int[], Ptr{Cvoid}[], Int[], UInt8[], UInt8[])

@inline function _conn_state!(server::AbstractServer, conn::MgConnection)::ConnState
    conns = server.runtime.conns
    st = get(conns, conn, nothing)
    st === nothing && return _new_conn_state!(server, conn)
    return st
end

function _new_conn_state!(server::AbstractServer, conn::MgConnection)::ConnState
    pool = server.runtime.conn_pool
    st = isempty(pool) ? ConnState() : pop!(pool)
    server.runtime.conns[conn] = st
    return st
end

function _drop_conn_state!(server::AbstractServer, conn::MgConnection)
    st = pop!(server.runtime.conns, conn, nothing)
    st === nothing && return nothing
    reset_conn_state!(st)
    push!(server.runtime.conn_pool, st)
    return nothing
end

# --- Background task tracking (workers push, loop prunes) ---

@inline function bg_track!(server::AbstractServer, t::Task)
    lock(server.runtime.bg_lock)
    try
        push!(server.runtime.bg_tasks, t)
    finally
        unlock(server.runtime.bg_lock)
    end
    return t
end

function bg_prune!(server::AbstractServer)
    lock(server.runtime.bg_lock)
    try
        filter!(!istaskdone, server.runtime.bg_tasks)
    finally
        unlock(server.runtime.bg_lock)
    end
    return nothing
end

"""
    bg_count(server) → Int

Number of tracked background tasks (`background` tasks) plus timed-out
handlers still occupying workers. Lock-protected: callable from worker threads.
"""
function bg_count(server::AbstractServer)::Int
    lock(server.runtime.bg_lock)
    try
        return length(server.runtime.bg_tasks) + server.runtime.runaways[]
    finally
        unlock(server.runtime.bg_lock)
    end
end

"""
    _bg_full(server) → Bool

Admission control for `request_timeout_ms`. Julia tasks cannot be killed, so
a timed-out handler keeps its worker until it returns; it is counted as a
runaway until its late reply is discarded. Once `max_bg_tasks` runaways (plus
registered `background` tasks) accumulate, new timed requests are shed with
`503` instead of piling up more expired work. Finished background tasks are
pruned first so a transient overrun does not shed.
"""
function _bg_full(server::AbstractServer)::Bool
    cap = server.config.max_bg_tasks
    cap > 0 || return false
    lock(server.runtime.bg_lock)
    try
        length(server.runtime.bg_tasks) + server.runtime.runaways[] >= cap || return false
        # Only prune once over budget: finished tasks linger until the health
        # tick, so the common (under-cap) path stays a single O(1) length check.
        filter!(!istaskdone, server.runtime.bg_tasks)
        return length(server.runtime.bg_tasks) + server.runtime.runaways[] >= cap
    finally
        unlock(server.runtime.bg_lock)
    end
end

function bg_snapshot(server::AbstractServer)
    lock(server.runtime.bg_lock)
    try
        return copy(server.runtime.bg_tasks)
    finally
        unlock(server.runtime.bg_lock)
    end
end

"""
    App — Mongoose.jl web application.

    The executor is the first-class dependency: `App()` is sync, `App(N)`
    builds an N-worker pool, and `App(executor=…)` injects one explicitly
    (type-stable by construction — the argument type selects the `App`
    specialization).

    # Constructors
    ```julia
    app = App()                              # sync (inline handlers)
    app = App(4)                             # async pool with 4 workers
    app = App(4; queue_size=2048)            # async with a larger queue
    app = App(executor=AsyncExecutor(4))     # explicit injection
    app = App(router=my_router)              # bring-your-own router
    ```

    # Configuration keyword arguments
    | Keyword                | Default            | Description                            |
    |------------------------|--------------------|----------------------------------------|
    | `poll_timeout_ms`      | `1`                | Mongoose poll interval                 |
    | `max_body_bytes`       | `MAX_BODY_BYTES`   | Max request body size                  |
    | `drain_timeout_ms`     | `DRAIN_TIMEOUT_MS` | Graceful shutdown drain                |
    | `request_timeout_ms`   | `0`                | Poll-loop request deadline (0 = off)   |
    | `ws_max_frame_bytes`   | `MAX_BODY_BYTES`   | Max WebSocket frame size               |
    | `ws_idle_timeout_ms`   | `0`                | WS idle timeout (0 = disabled)         |
    | `ws_ordered`           | `true`             | Per-connection ordered WS dispatch      |
    | `dev_world`            | `false`            | Workers use `Base.invokelatest` (hot-reload/Revise) |
    | `header_timeout_ms`    | `0`                | Close conns without complete headers   |
    | `body_timeout_ms`      | `0`                | Max time to receive a request body     |
    | `max_header_bytes`     | `64 KiB`           | Max request header size (0 = unlimited)|
    | `send_buffer_bytes`    | `1 MiB`            | Unsent bytes per conn (streams + WS)   |
    | `max_bg_tasks`         | `4×workers`        | Timed-out/background cap before 503   |
    | `max_connections`      | `0`                | Max open connections (0 = unlimited)   |
    | `router`               | `Router()`         | Custom router instance                 |
    | `tls`                  | `nothing`          | `TLSConfig` for HTTPS                  |
    | `middleware`           | `nothing`          | Static middleware tuple (`use` adds incrementally) |
    | `services`             | `NamedTuple()`     | DI services (`provide` adds incrementally) |

    `queue_size` is the second argument of the `App(N; queue_size=…)` form.

    # Structure (DESIGN G4)
    - `app.config` — immutable `ServerConfig`.
    - `app.runtime` — mutable `RunState` (connections, manager, loop, TLS…).
    - `app.router`, `app.context` — build-phase state; registration after
      `start!` throws `ServerError`.
    - `app.context` — typed request bundle (middleware tuple, DI services, error
      pages, exception handlers, lifecycle hooks).
    - `app.executor` — `SyncExecutor` or `AsyncExecutor` (the worker pool).
"""
struct App{R<:AbstractRouter,E<:AbstractExecutor,C<:RequestContext} <: AbstractServer
    config::ServerConfig
    runtime::RunState
    router::R
    mounts::Vector{Tuple{String,String}}
    executor::E
    context::C

    function App{R,E,C}(config::ServerConfig, runtime::RunState, router::R,
                        mounts::Vector{Tuple{String,String}},
                        executor::E, context::C) where {R<:AbstractRouter,E<:AbstractExecutor,C<:RequestContext}
        return new{R,E,C}(config, runtime, router, mounts, executor, context)
    end
end

# Type barrier: a concrete `exec` selects the concrete `E`, so construction is
# statically typed (and JET-clean) instead of `typeof(union)`.
function _build_app(config::ServerConfig, runtime::RunState, router::R,
                    mounts::Vector{Tuple{String,String}},
                    context::C, executor::E) where {R<:AbstractRouter,E<:AbstractExecutor,C<:RequestContext}
    return App{R,E,C}(config, runtime, router, mounts, executor, context)
end

"""
    App(executor::AbstractExecutor; kwargs...) → App

Real constructor: the executor fixes the `App{R,E,C}` specialization
(type-stable by construction, no constant propagation involved).
"""
function App(executor::AbstractExecutor;
             poll_timeout_ms::Integer=1,
             max_body_bytes::Integer=MAX_BODY_BYTES,
             drain_timeout_ms::Integer=DRAIN_TIMEOUT_MS,
             request_timeout_ms::Integer=0,
             ws_max_frame_bytes::Integer=MAX_BODY_BYTES,
             ws_idle_timeout_ms::Integer=0,
             ws_ordered::Bool=true,
             header_timeout_ms::Integer=0,
             body_timeout_ms::Integer=0,
             max_header_bytes::Integer=DEFAULT_MAX_HEADER_BYTES,
             send_buffer_bytes::Integer=DEFAULT_SEND_BUFFER_BYTES,
             max_bg_tasks::Integer=0,
             max_connections::Integer=0,
             dev_world::Bool=false,
             router::R=Router(),
             tls::Union{Nothing,TLSConfig}=nothing,
             errors::AbstractDict{Int,<:Response}=Dict{Int,Response}(),
             middleware=nothing,
             services::NamedTuple=NamedTuple()) where {R<:AbstractRouter}

    # Derive the pool config from the actual executor (a type branch: folds).
    w = executor isa AsyncExecutor ? executor.workers : 0
    q = executor isa AsyncExecutor ? executor.queue_size : 1024

    cfg = ServerConfig(;
        poll_timeout_ms, max_body_bytes, drain_timeout_ms, request_timeout_ms,
        ws_max_frame_bytes, ws_idle_timeout_ms, header_timeout_ms, body_timeout_ms,
        max_header_bytes, send_buffer_bytes, max_bg_tasks, max_connections,
        workers=w, queue_size=q, ws_ordered, dev_world)

    for code in keys(errors)
        (100 <= code <= 599) || throw(ServerError("Error status code must be in [100,599], got $code"))
    end

    rs = RunState()
    rs.tls = tls   # raw TLSConfig material; normalized at start!
    mws = asmiddlewaretuple(middleware)
    ctx = RequestContext(router; middlewares=mws, errors=errors, services=services)
    app = _build_app(cfg, rs, router, Tuple{String,String}[], ctx, executor)
    # attach! may rebuild a middleware; re-context so the App type stays concrete.
    attached = map(mw -> attach!(mw, app), mws)
    ctx = RequestContext(router; middlewares=attached, errors=errors, services=services)
    return _build_app(cfg, rs, router, Tuple{String,String}[], ctx, executor)
end

"""
    App(; executor=SyncExecutor(), kwargs...) → App
    App(workers::Integer; queue_size=1024, kwargs...) → App

Sync default and async sugar: both construct the executor and delegate to the
positional constructor, so each call site infers one concrete `App` type.
"""
App(; executor=SyncExecutor(), kwargs...) = App(executor; kwargs...)

function App(workers::Integer; queue_size::Integer=1024, kwargs...)
    workers > 0 || throw(ServerError("workers must be > 0; use App() for sync"))
    return App(AsyncExecutor(Int(workers), Int(queue_size)); kwargs...)
end

# --- Teardown ---

function teardown!(app::App)
    for st in values(app.runtime.streams)
        close(st.channel)
    end
    empty!(app.runtime.streams)
    empty!(app.runtime.conns)
    empty!(app.runtime.conn_pool)
    free!(app.runtime.manager)
end

# --- Registration-after-start guard ---

@inline function _ensure_registratable(server::AbstractServer, what::String)
    server.runtime.running[] &&
        throw(ServerError("cannot register " * what * " after start!"))
    return nothing
end

# --- Registration helpers ---

"""
    trap(app, status, handler) → App
    trap(handler, app, status) → App

Register the response used for a status code (404, 405, 500, …), returning the
rebuilt App (the argument is not mutated). `handler` may be a static `Response`
or a dynamic `Function(req) → Response`. Both argument orders are accepted; the
`(handler, app, status)` form exists so a do-block works.

# Example
```julia
app = trap(app, 404) do req
    json(Dict("error" => "not found", "path" => req.uri); status=404)
end
```
"""
function trap(app::App, status::Int, handler::Response)
    _register_error!(app, status)
    pages = copy(app.context.registries.errors)
    pages[status] = handler
    return _with_context(app, Kernel._rebuild_context(app.context,
                                               merge(app.context.registries, (; errors=pages))))
end

function trap(app::App, status::Int, handler::F) where {F<:Function}
    _register_error!(app, status)
    handlers = (app.context.registries.error_handlers..., Kernel.ErrorPage(status, handler))
    return _with_context(app, Kernel._rebuild_context(app.context,
                                               merge(app.context.registries, (; error_handlers=handlers))))
end
trap(f::Function, app::App, status::Int) = trap(app, status, f)

@inline function _register_error!(app::App, status::Int)
    (100 <= status <= 599) || throw(ServerError("Status code must be in [100,599]"))
    _ensure_registratable(app, "error responses")
    return nothing
end

"""
    trap(app, ::Type{E}, handler) → App

Trap exceptions of type `E` (or a subtype): `handler(req, e)` returns the
`Response`, returning the rebuilt App. Handlers are tried in registration
order; unhandled exceptions fall through to the built-in 500 path.

# Example
```julia
struct NoMatch <: Exception end
app = trap(app, NoMatch) do req, e
    json(Dict("error" => "not found"); status=404)
end
```
"""
function trap(app::App, ::Type{E}, handler::F) where {E<:Exception,F<:Function}
    _ensure_registratable(app, "exception handlers")
    handlers = (app.context.registries.exception_handlers..., Kernel.ExceptionHandler{E,F}(handler))
    return _with_context(app, Kernel._rebuild_context(app.context,
                                               merge(app.context.registries, (; exception_handlers=handlers))))
end
trap(handler::F, app::App, ::Type{E}) where {E<:Exception,F<:Function} =
    trap(app, E, handler)

"""
    onstart(app, f) → App
    onstart(f, app) → App

Register a callback to run after the server starts (before accepting
connections), returning the rebuilt App. Both argument orders are accepted; the
`(f, app)` form exists so `onstart(app) do … end` works.
"""
function onstart(app::App, f::F) where {F}
    _ensure_registratable(app, "start hooks")
    return _with_context(app, _add_start_hook(app.context, f))
end
onstart(f::Function, app::App) = onstart(app, f)

"""
    onstop(app, f) → App
    onstop(f, app) → App

Register a callback to run during graceful shutdown, returning the rebuilt App.
Both argument orders are accepted; the `(f, app)` form exists so
`onstop(app) do … end` works.
"""
function onstop(app::App, f::F) where {F}
    _ensure_registratable(app, "stop hooks")
    ctx = Kernel._rebuild_context(app.context,
                                  merge(app.context.registries, (; hooks_stop=(app.context.registries.hooks_stop..., f))))
    return _with_context(app, ctx)
end
onstop(f::Function, app::App) = onstop(app, f)

"""
    BackgroundTask{F} — a hook that spawns `f` as a tracked background task.
"""
struct BackgroundTask{F}
    f::F
end

@inline function _add_start_hook(ctx::RequestContext, hook::H) where {H}
    return Kernel._rebuild_context(ctx, merge(ctx.registries, (; hooks_start=(ctx.registries.hooks_start..., hook))))
end

# Typed hook runners: each tuple element is called concretely (trim-safe).
@inline _run_start_hook(h::BackgroundTask, server::AbstractServer) = bg_track!(server, @async h.f())
@inline _run_start_hook(h::F, server::AbstractServer) where {F} = h()

@inline _run_start_hooks(::Tuple{}, server::AbstractServer) = nothing
@inline function _run_start_hooks(hooks::Tuple, server::AbstractServer)
    try
        _run_start_hook(hooks[1], server)
    catch e
        @log_error "onstart hook error" e catch_backtrace()
    end
    return _run_start_hooks(Base.tail(hooks), server)
end

@inline _run_stop_hooks(::Tuple{}, server::AbstractServer) = nothing
@inline function _run_stop_hooks(hooks::Tuple, server::AbstractServer)
    try
        hooks[1]()
    catch e
        @log_error "onstop hook error" e catch_backtrace()
    end
    return _run_stop_hooks(Base.tail(hooks), server)
end

"""
    provide(app, services::NamedTuple) → App

Register dependency-injection services, returning the rebuilt App (the
argument is not mutated). Keys must be literal: the NamedTuple type carries
them, which keeps the rebuilt `App` type concrete. Retrieve services with
[`service`](@ref), [`services`](@ref), or [`withservices`](@ref).

# Example
```julia
app = provide(app, (db = MyDB.connect(), cache = redis))
```
"""
function provide(app::App{R,E,C}, services::NamedTuple) where {R,E,C}
    _ensure_registratable(app, "services")
    return _provide(app, merge(app.context.registries.services, services))
end

function _provide(app::App{R,E,C}, services::S) where {R,E,C,S<:NamedTuple}
    ctx = RequestContext(app.router, app.context.middlewares,
                         merge(app.context.registries, (; services)))
    return _with_context(app, ctx)
end

# Rebuild an App with a new RequestContext; all other state is shared.
function _with_context(app::App{R,E}, ctx::C) where {R,E,C<:RequestContext}
    return App{R,E,C}(app.config, app.runtime, app.router, app.mounts,
                      app.executor, ctx)
end

# Transport convenience: resolve an error page from the server's context.
@inline errorresponse(server::AbstractServer, req::Union{Request,Nothing}, status::Int)::Response =
    errorresponse(server.context, req, status)
@inline errorresponse(server::AbstractServer, status::Int)::Response =
    errorresponse(server.context, status)

"""
    service(req, name) → value
    service(req, ::Val{name}) → value
    service(req, name, T) → T

Retrieve a service by name. Values may be zero-arg callables, which are
invoked. The registry type travels in `Request{S}`, so the `Val` form is
type-stable; `service(req, :db, DBPool)` asserts the type and throws
otherwise. Apps with no services return `nothing`.

# Example
```julia
app = App(services=(db=pool, cache=redis))
db = service(req, Val(:db))              # static: DBPool
db = service(req, :db, DBPool)           # asserted: DBPool
```
"""
service(::Request{Nothing}, name::Symbol) = nothing
@inline service(::Request{Nothing}, ::Val{name}) where {name} = nothing

function service(req::Request{S}, name::Symbol) where {S<:NamedTuple}
    hasproperty(req.services, name) || return nothing
    v = getfield(req.services, name)
    return v isa Function ? v() : v
end

@inline function service(req::Request{S}, ::Val{name}) where {S<:NamedTuple,name}
    hasproperty(req.services, name) || return nothing
    v = getfield(req.services, name)
    return v isa Function ? v() : v
end

function service(req::Request, name::Symbol, ::Type{T})::T where {T}
    v = service(req, name)
    v isa T && return v
    v === nothing && throw(KeyError(name))
    throw(TypeError(:service, T, v))
end

"""
    services(req) → NamedTuple

The request's DI services as a concrete NamedTuple (empty when none were
registered), so field access specializes.
"""
@inline services(::Request{Nothing}) = NamedTuple()
@inline services(req::Request{S}) where {S<:NamedTuple} = req.services

"""
    withservices(f, req) → f(services(req))

Function-barrier access to DI services: the closure receives the concrete
NamedTuple, so field access inside it specializes.

# Example
```julia
withservices(req) do svcs
    svcs.db.query("select 1")
end
```
"""
@inline withservices(f::F, req::Request) where {F} = f(services(req))

"""
    background(app, f) → App
    background(f, app) → App

Schedule `f` as a tracked background task spawned when `start!` is called,
returning the rebuilt App. `f` should be a zero-argument function. Both argument
orders are accepted; the `(f, app)` form exists so `background(app) do … end`
works.

```julia
app = background(app) do
    while true
        cleanup_expired_sessions!()
        sleep(60)
    end
end
```
"""
function background(app::App, f::F) where {F}
    _ensure_registratable(app, "background tasks")
    return _with_context(app, _add_start_hook(app.context, BackgroundTask{F}(f)))
end
background(f::Function, app::App) = background(app, f)

# --- Display ---

function Base.show(io::IO, app::App)
    mode = app.config.workers == 0 ? "sync" : "async($(app.config.workers) workers)"
    print(io, "App($mode, $(length(app)) routes, $(length(app.context.middlewares)) middleware)")
end

# --- use (wires the Kernel middleware protocol onto an App) ---

"""
    use(app, middleware; paths=nothing) → App

Compose middleware into the app, returning the rebuilt App (the argument is not
mutated). `middleware` may be any callable `(req, next) → Response` or an
`AbstractMiddleware` subtype; plain functions are wrapped automatically. When
`paths` is non-empty, the middleware only applies to requests whose URI starts
with one of the given prefixes.

# Example
```julia
app = use(app, cors())
app = use(app, bearer(validate_token); paths=["/api"])
app = use(app) do req, next
    next()
end
```
"""
function use(app::App{R,E,C}, mw; paths=nothing) where {R,E,C}
    _ensure_registratable(app, "middleware")
    return _use(app, asmiddleware(mw), paths)
end

# No path scoping: single concrete call site keeps the tuple type trim-safe.
function _use(app::App{R,E,C}, inner::M, ::Nothing) where {R,E,C,M<:AbstractMiddleware}
    return _compose(app, inner)
end

function _use(app::App{R,E,C}, inner::M, paths) where {R,E,C,M<:AbstractMiddleware}
    prefixes = String[rstrip(p, '/') for p in asstrings(paths)]
    filter!(!isempty, prefixes)
    isempty(prefixes) && return _compose(app, inner)
    return _compose(app, PathFilter(inner, prefixes))
end

function _compose(app::App{R,E,C}, wrapped::M) where {R,E,C,M<:AbstractMiddleware}
    mws = (app.context.middlewares..., wrapped)
    ctx = RequestContext(app.router, mws, app.context.registries)
    newapp = _with_context(app, ctx)
    attached = attach!(wrapped, newapp)
    ctx = RequestContext(app.router, (app.context.middlewares..., attached),
                         app.context.registries)
    return _with_context(app, ctx)
end

# Do-block convenience: app = use(app) do req, next ... end
use(f::Function, app::App; paths=nothing) = use(app, f; paths=paths)

# Metrics gauges: rebuild with the server captured (callers use the return value).
function attach!(mw::Metrics{Nothing}, server::AbstractServer)
    exec = server.executor
    state = () -> (
        connections = length(server.runtime.conns),
        ws_clients = length(server.runtime.ws_clients),
        streams = length(server.runtime.streams),
        inflight = exec isa AsyncExecutor ? exec.inflight[] : 0,
        queue_depth = exec isa AsyncExecutor ? _ring_count(exec.calls) : 0,
        bg_tasks = bg_count(server),
        ws_dropped = server.runtime.ws_dropped[],
    )
    return Metrics{typeof(state)}(mw.shards, mw.path, state)
end

attach!(mw::Metrics, ::AbstractServer) = mw   # already attached

Base.show(io::IO, c::ServerConfig) =
    print(io, "ServerConfig(workers=", c.workers, ", poll_timeout_ms=", c.poll_timeout_ms,
          ", max_body_bytes=", c.max_body_bytes, ")")
Base.show(io::IO, s::RunState) =
    print(io, "RunState(running=", s.running[], ", connections=", length(s.connections),
          ", streams=", length(s.streams), ")")

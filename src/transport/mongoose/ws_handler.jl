"""
    WebSocket event handling — upgrade, message dispatch, connection lifecycle.

    New architecture: unified dispatch on AbstractServer, async branch via server.workers > 0.
"""

# --- Parse WebSocket message from FFI ---

function parse_ws_message(msg::MgWsMessage)::Message
    is_text = (msg.flags & 0x0F) == 1
    if msg.data.len > 0 && msg.data.buf != C_NULL
        if is_text
            return Message(unsafe_string(msg.data.buf, msg.data.len))
        else
            data = unsafe_wrap(Vector{UInt8}, msg.data.buf, Int(msg.data.len); own=false)
            return Message(copy(data))
        end
    end
    return is_text ? Message("") : Message(UInt8[])
end

# --- Connection tracking ---

@inline function ws_touch_id!(server::AbstractServer, conn_id::Int, now::UInt64)
    lock(server.runtime.ws_lock)
    try
        entry = get(server.runtime.ws_clients, conn_id, nothing)
        entry === nothing || (entry.last_active = now)
    finally
        unlock(server.runtime.ws_lock)
    end
    return nothing
end

@inline ws_touch!(server::AbstractServer, conn_id::Int) =
    ws_touch_id!(server, conn_id, time_ns())

# Resolve a WS generation id to its client and refresh last_active under one lock.
@inline function _ws_touch_get(server::AbstractServer, id::Int)
    now = time_ns()
    lock(server.runtime.ws_lock)
    try
        wsc = get(server.runtime.ws_clients, id, nothing)
        wsc === nothing && return nothing
        wsc.last_active = now
        return wsc
    finally
        unlock(server.runtime.ws_lock)
    end
end

@inline function ws_touch_conn!(server::AbstractServer, conn::MgConnection)
    now = time_ns()
    cst = get(server.runtime.conns, conn, nothing)
    cst === nothing && return nothing
    id = cst.ws_id
    id == 0 && return nothing
    lock(server.runtime.ws_lock)
    try
        entry = get(server.runtime.ws_clients, id, nothing)
        entry === nothing || (entry.last_active = now)
    finally
        unlock(server.runtime.ws_lock)
    end
    return nothing
end

# Monotonic per-server connection id (shared with HTTP async requests).
@inline _next_conn_id(server::AbstractServer)::Int =
    Int(Threads.atomic_add!(server.runtime.conn_seq, UInt64(1)) + UInt64(1))

# Broadcast snapshots are copy-on-write: published path vectors are never
# mutated, so broadcastws can read them outside the lock without allocation
# under contention. Register/close run on the poll thread (single writer).
function _ws_bcast_add(snap::Dict{String,Vector{Int}}, uri::String, id::Int)
    old = get(snap, uri, nothing)
    if old === nothing
        ids = Int[id]
    else
        ids = Vector{Int}(undef, length(old) + 1)
        copyto!(ids, 1, old, 1, length(old))
        ids[end] = id
    end
    new = copy(snap)
    new[uri] = ids
    return new
end

function _ws_bcast_remove(snap::Dict{String,Vector{Int}}, uri::String, id::Int)
    old = get(snap, uri, nothing)
    old === nothing && return snap
    k = findfirst(==(id), old)
    k === nothing && return snap
    if length(old) == 1
        new = copy(snap)
        delete!(new, uri)
        return new
    end
    ids = Vector{Int}(undef, length(old) - 1)
    w = 0
    @inbounds for x in old
        x == id && continue
        w += 1
        ids[w] = x
    end
    new = copy(snap)
    new[uri] = ids
    return new
end

@inline function ws_register!(server::AbstractServer, id::Int, conn::MgConnection,
                              wsc::Kernel.WSConn)
    cst = _conn_state!(server, conn)
    snap = _ws_bcast_add(server.runtime.ws_bcast, wsc.uri, id)
    lock(server.runtime.ws_lock)
    try
        server.runtime.ws_clients[id] = wsc
        server.runtime.ws_bcast = snap
        cst.ws_id = id
    finally
        unlock(server.runtime.ws_lock)
    end
    # Track the connection so idle sweeps can send close frames in sync mode
    # too (async mode also inserts it, but the mapping is mode-agnostic now).
    server.runtime.connections[id] = conn
    return id
end

# Services type of the context's registries bundle (generated constant).
@generated function _services_type(::Type{G}) where {G<:NamedTuple}
    names = G.parameters[1]
    i = findfirst(==(:services), names)
    i === nothing && return :(NamedTuple{(),Tuple{}})
    return :(fieldtype(G, $i))
end

# Per-event client handle. The request is re-asserted to the server's concrete
# request type (fixed per App), so `service(client.request, …)` stays
# statically resolvable — including under juliac --trim=safe.
@inline function _ws_client(id::Int, wsc::Kernel.WSConn, server::AbstractServer,
                            params=NamedTuple())
    S = _services_type(typeof(server.context.registries))
    R = S === NamedTuple{(),Tuple{}} ? Request{Nothing} : Request{S}
    req = wsc.request::R
    return Kernel.WSClient(id, wsc.uri, params, req, wsc.state)
end

# Generation id for reply routing: a stale worker reply cannot hit a reused pointer.
@inline function ws_id_of(server::AbstractServer, conn::MgConnection)::Int
    cst = get(server.runtime.conns, conn, nothing)
    return cst === nothing ? 0 : cst.ws_id
end

# --- Upgrade ---

"""
    WSUpgraded — marker returned by the upgrade terminal when the handshake was
    consumed (upgraded, or answered by mongoose's native 426).

    Middleware see it as the `next()` result; anything that is not a `Response`
    means "the request is handled, there is nothing to send". This mirrors how
    a `StreamResponse` already travels through the pipeline.
"""
struct WSUpgraded end
const WS_UPGRADED = WSUpgraded()

"""
    ws_upgrade!(server, conn, ev_data, uri, endpoint, msg, req) → WSUpgraded | Response

Perform the handshake for a resolved endpoint. `req` is the pipeline request
(DI services attached), so `on_open` receives the same object the middleware
saw. Endpoint-level rejections (origin allowlist, `on_open` returning `false`)
come back as `403` Responses so they travel the normal send path; a successful
upgrade (or mongoose's 426 for a non-upgrade request) returns `WS_UPGRADED`.
"""
function ws_upgrade!(server, conn, ev_data, uri, endpoint, msg, req,
                     params, route_idx::Int=0)::Union{WSUpgraded,Response}
    headers = req.headers
    # Gate on Sec-WebSocket-Key: mongoose's own acceptance criterion (else 426).
    if !haskey(headers, "sec-websocket-key")
        mg_ws_upgrade(conn, ev_data, C_NULL)
        return WS_UPGRADED
    end

    # RFC 6455 §4.2.1: require version 13 and a valid 16-byte base64 key.
    version = get(headers, "sec-websocket-version", nothing)
    version === nothing &&
        return Response(400, Pair{String,String}[], "Bad Request")
    strip(version) == "13" ||
        return Response(426, Pair{String,String}["Sec-WebSocket-Version" => "13"],
                        "Upgrade Required")
    Kernel._valid_ws_key(strip(headers["sec-websocket-key"])) ||
        return Response(400, Pair{String,String}[], "Bad Request")

    if !isempty(endpoint.allowed_origins)
        origin = get(headers, "origin", "")
        if !any(o -> o == origin, endpoint.allowed_origins)
            return Response(403, Pair{String,String}[], "Forbidden")
        end
    end

        # Allocate the record before `on_open` so the callback gets a live
        # client; a rejection discards it.
    id = _next_conn_id(server)
    wsc = Kernel.WSConn(uri, req, route_idx, route_idx == 0 ? endpoint : nothing, params)
    client = _ws_client(id, wsc, server, params)

    if endpoint.on_open !== nothing
        accepted = try
            endpoint.on_open(req, client) !== false
        catch e
            @log_error "WebSocket on_open error uri=$uri" e catch_backtrace()
            true
        end
        accepted || return Response(403, Pair{String,String}[], "Forbidden")
    end
    mg_ws_upgrade(conn, ev_data, C_NULL)
    ws_register!(server, id, conn, wsc)
    return WS_UPGRADED
end

"""
    ws_handle_upgrade(server, conn, ev_data, method, uri, msg, endpoint)

Run the WebSocket handshake through the middleware pipeline. Global (and
path-scoped) middleware observe the upgrade request; a short-circuiting
`Response` (401/403/429…) aborts the handshake and is sent normally. Otherwise
the terminal performs the upgrade and returns `WS_UPGRADED`.

Runs on the poll thread — the C upgrade is not thread-safe — so handshake
middleware should stay fast (no blocking I/O).
"""
# The upgrade path avoids closures entirely (functor fields keep every type
# concrete; closure captures would box and fail the trim verifier).
struct _WSUpgradeTerminal{S,C,E,U,Ep,P,Msg}
    server::S
    conn::C
    ev_data::E
    uri::U
    endpoint::Ep
    params::P
    msg::Msg
    route_idx::Int
end
@inline (t::_WSUpgradeTerminal)(req::Request) =
    ws_upgrade!(t.server, t.conn, t.ev_data, t.uri, t.endpoint, t.msg, req, t.params,
                t.route_idx)

# 0-arity pipeline runner for `_guarded_process` (terminal + middleware).
struct _WSRunPipeline{R,M,T}
    req::R
    middlewares::M
    terminal::T
end
@inline function (r::_WSRunPipeline)()
    isempty(r.middlewares) && return r.terminal(r.req)
    return runpipeline(r.middlewares, r.req, r.terminal)
end

struct _WSUpgradeDispatch{S,C,E,M,U,Msg}
    server::S
    conn::C
    ev_data::E
    method::M
    uri::U
    msg::Msg
end

# Runs for a matched WS endpoint (concrete per route on the static path).
# `route_idx` is the 1-based StaticRouter route position (0 for other routers).
function (d::_WSUpgradeDispatch)(route_idx::Int, endpoint, params)
    req = Kernel._attach_services(
        adapt_request(d.msg, d.method, d.uri; remote_addr=cached_remote_addr(d.server, d.conn)),
        d.server.context.registries.services)
    terminal = _WSUpgradeTerminal(d.server, d.conn, d.ev_data, d.uri, endpoint, params,
                                  d.msg, route_idx)
    res = Kernel._guarded_process(
        _WSRunPipeline(req, d.server.context.middlewares, terminal),
        d.server.context, req)
    if res isa StreamResponse
        # A short-circuiting middleware may stream its rejection (e.g. SSE).
        send_stream_response!(d.server, d.conn, res)
    elseif res isa Response
        echoed = _echo_conn_close!(res, req)
        _send_http_response!(d.server, d.conn, echoed, resolve_request_id(req, d.server))
        _response_wants_close(echoed) && mgjl_conn_close_after_send(d.conn)
    end
    return true
end

"""
    ws_handle_upgrade(server, conn, ev_data, method, uri, msg) → Bool

Resolve the WS endpoint (typed params included) and run the handshake through
the middleware pipeline. `true` means the request was a WebSocket route and is
consumed; `false` falls through to the HTTP pipeline.
"""
function ws_handle_upgrade(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid},
                           method::Symbol, uri::String, msg)::Bool
    dispatch = _WSUpgradeDispatch(server, conn, ev_data, method, uri, msg)
    return _ws_match_dispatch(server.router, uri, dispatch) === true
end

# Typed upgrade dispatch: StaticRouter scans with `k` (concrete per branch);
# other routers resolve through the `matchws` protocol.
@inline function _ws_match_dispatch(router::AbstractRouter, uri::AbstractString, k)
    matched = matchws(router, uri)
    matched === nothing && return nothing
    return k(0, matched[1], matched[2])
end

function _ws_match_dispatch(router::StaticRouter, uri::AbstractString, k)
    clean = stripquery(uri)
    parts = Kernel._parts_for(Val(Kernel._has_ws_patterns(router.ws_routes)), clean)
    return Kernel._scan_ws_match_idx(router.ws_routes, clean, parts, k)
end

# --- WS Control Frames (Ping/Pong/Close) ---

function on_ws_control(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid})
    msg = MgWsMessage(ev_data)
    op = msg.flags & 0x0F
    fin = (msg.flags & 0x80) != 0
    rsv = (msg.flags & 0x70) != 0
    len = Int(msg.data.len)
    # RFC 6455 §5.5: control frames must be unfragmented, ≤125 bytes, RSV=0;
    # a CLOSE payload is 0 or ≥2 bytes.
    if rsv || !fin || len > 125 || (op == WS_OP_CLOSE && len == 1)
        # RFC 6455 §5.5 violation: send a protocol-error Close frame and drain.
        mgjl_ws_close(conn, 1002, "WebSocket control-frame violation")
        return nothing
    end
    # Keep-alive bookkeeping only; mongoose already auto-replies PING/CLOSE.
    if op == WS_OP_PING || op == WS_OP_PONG
        ws_touch_conn!(server, conn)
    end
    return nothing
end

# --- WS Message ---

function on_ws_message(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid})
    msg = MgWsMessage(ev_data)
    if (msg.flags & 0x70) != 0
        mgjl_ws_close(conn, 1002, "WebSocket RSV bit set")
        return
    end

    if msg.data.len > server.config.ws_max_frame_bytes
        mgjl_ws_close(conn, 1009, "WebSocket frame too large")
        return
    end

    ws_msg = parse_ws_message(msg)
    # RFC 6455 §5.6: text frames must carry valid UTF-8.
    if (msg.flags & 0x0F) == 0x01 && ws_msg.data isa String && !isvalid(ws_msg.data)
        mgjl_ws_close(conn, 1007, "WebSocket invalid UTF-8")
        return
    end
    cst = get(server.runtime.conns, conn, nothing)
    cst === nothing && return
    conn_id = cst.ws_id
    conn_id == 0 && return
    wsc = _ws_touch_get(server, conn_id)
    wsc === nothing && return

    if server.executor isa AsyncExecutor
        server.runtime.connections[conn_id] = conn
        tagged = Kernel.Tagged(conn_id, Kernel.Intent(ws_msg, wsc.uri, wsc))
        if server.config.ws_ordered
            _ws_enqueue_ordered!(server, tagged)
        elseif !submit!(server.executor, WSJob(server, tagged))
            @log_warn "WebSocket message dropped: worker queue full conn_id=$conn_id"
        end
    else
        tagged = Kernel.Tagged(conn_id, Kernel.Intent(ws_msg, wsc.uri, wsc))
        result = invoke_ws(server, tagged)
        if result !== nothing
            send_ws_frame!(conn, result.message)
        end
    end
end

# --- Ordered WebSocket dispatch (per-connection FIFO; poll thread only) ---
# One handler job in flight per connection; the next message is submitted only
# after the poll thread has sent the previous reply (RFC 6455 §5.4 ordering).

struct WSJob{S,T} <: Kernel.AbstractJob
    server::S
    tagged::T
end
@inline (j::WSJob)() = invoke_ws(j.server, j.tagged)

struct _WSOrderedJob{S,T} <: Kernel.AbstractJob
    server::S
    tagged::T
end

@inline function (j::_WSOrderedJob)()
    msg::Union{Nothing,Message} = nothing
    try
        r = invoke_ws(j.server, j.tagged)
        if r isa Kernel.WSMessageReply
            msg = r.message
        end
    catch e
        @log_error "WebSocket message error uri=$(j.tagged.payload.uri)" e catch_backtrace()
    end
    # Always returns a completion marker so a failure cannot stall the queue.
    return Kernel.WSOrderedReply(j.tagged.id, msg)
end

@inline _ws_waiting(p::Kernel.WSPending)::Int = length(p.queue) - p.head + 1

function _ws_enqueue_ordered!(server::AbstractServer, tagged::Kernel.Tagged{Kernel.Intent})
    conn_id = tagged.id
    p = get(server.runtime.ws_pending, conn_id, nothing)
    if p === nothing
        p = Kernel.WSPending()
        server.runtime.ws_pending[conn_id] = p
    end
    if _ws_waiting(p) + (p.running ? 1 : 0) >= server.config.queue_size
        Threads.atomic_add!(server.runtime.ws_dropped, UInt64(1))
        @log_warn "WebSocket message dropped: ordered queue full conn_id=$conn_id"
        return nothing
    end
    push!(p.queue, tagged)
    if !p.running
        p.running = true
        _ws_submit_next!(server, conn_id, p)
    end
    return nothing
end

# Pop from the head index (no O(n) shift); compact consumed prefixes so the
# backing vector stays bounded across long-lived connections.
function _ws_submit_next!(server::AbstractServer, conn_id::Int, p::Kernel.WSPending)
    while p.head <= length(p.queue)
        tagged = p.queue[p.head]
        p.head += 1
        consumed = p.head - 1
        if consumed * 2 >= length(p.queue)
            deleteat!(p.queue, 1:consumed)
            p.head = 1
        end
        if submit!(server.executor, _WSOrderedJob(server, tagged))
            return nothing
        end
        Threads.atomic_add!(server.runtime.ws_dropped, UInt64(1))
        @log_warn "WebSocket message dropped: worker queue full conn_id=$conn_id"
    end
    empty!(p.queue)
    p.head = 1
    p.running = false
    delete!(server.runtime.ws_pending, conn_id)
    return nothing
end

# Called on the poll thread after an ordered message completed (reply sent).
function _ws_finish_message!(server::AbstractServer, conn_id::Int)
    p = get(server.runtime.ws_pending, conn_id, nothing)
    p === nothing && return nothing
    _ws_submit_next!(server, conn_id, p)
    return nothing
end

# --- Connection Close ---

function on_connection_close(server::AbstractServer, conn::MgConnection, ::Ptr{Cvoid})
    st = pop!(server.runtime.conns, conn, nothing)
    req_id = st === nothing ? 0 : st.req_id
    conn_id = st === nothing ? 0 : st.ws_id
    req_id != 0 && delete!(server.runtime.connections, req_id)
    conn_id != 0 && delete!(server.runtime.connections, conn_id)
    if st !== nothing
        reset_conn_state!(st)
        push!(server.runtime.conn_pool, st)
    end
    if conn_id != 0
        delete!(server.runtime.ws_pending, conn_id)
        close_ws!(server, conn_id)
    end
    # Abort any active stream on this connection: unblocks the producer.
    ast = pop!(server.runtime.streams, Int(conn), nothing)
    ast !== nothing && close(ast.channel)
end

function close_ws!(server::AbstractServer, conn_id::Int)
    delete!(server.runtime.ws_pending, conn_id)
    entry = nothing
    lock(server.runtime.ws_lock)
    try
        entry = pop!(server.runtime.ws_clients, conn_id, nothing)
    finally
        unlock(server.runtime.ws_lock)
    end
    entry === nothing && return nothing
    snap = _ws_bcast_remove(server.runtime.ws_bcast, entry.uri, conn_id)
    if snap !== server.runtime.ws_bcast
        lock(server.runtime.ws_lock)
        try
            server.runtime.ws_bcast = snap
        finally
            unlock(server.runtime.ws_lock)
        end
    end
    ws_close(server, server.router, conn_id, entry)
    return nothing
end

# --- WS Idle Sweep ---

function ws_idle_sweep!(server::AbstractServer)
    now = time_ns()                       # monotonic; `last_active` is time_ns()
    timeout_ns = UInt64(server.config.ws_idle_timeout_ms) * UInt64(1_000_000)
    stale = server.runtime.scratch_ws_ids
    lock(server.runtime.ws_lock)
    try
        empty!(stale)
        for (id, entry) in server.runtime.ws_clients
            age = now > entry.last_active ? now - entry.last_active : UInt64(0)
            if age > timeout_ns
                entry.closing = true
                push!(stale, id)
            end
        end
    finally
        unlock(server.runtime.ws_lock)
    end
    for id in stale
        conn = get(server.runtime.connections, id, nothing)
        conn === nothing && continue
        # Send a proper Close frame (1001 "going away") and drain. The poll
        # loop then runs the real close path (epoll DEL + closesocket).
        mgjl_ws_close(conn, 1001, "WebSocket idle timeout")
    end
    empty!(stale)
end

"""
    broadcastws(server, path, data)

Server-initiated WebSocket push: enqueue a text frame for every open client of
`path` (async executors only — the frame is routed through the same reply
queue the worker pool uses, so it is sent on the poll/callback thread and is
safe to call from any task). Idle/closed clients are skipped naturally: a stale
conn id is dropped when drained.
"""
function broadcastws(server::AbstractServer, path::AbstractString, data::AbstractString)
    exec = server.executor
    exec isa AsyncExecutor || return nothing
    _ring_isopen(exec.replies) || return nothing
    ids = nothing
    lock(server.runtime.ws_lock)
    try
        ids = get(server.runtime.ws_bcast, path, nothing)
    finally
        unlock(server.runtime.ws_lock)
    end
    ids === nothing && return nothing
    frame = Message(String(data))
    for id in ids
        reply = Kernel.WSMessageReply(id, frame)
        # Non-blocking: a full reply queue drops the frame for that client
        # rather than stalling the caller (which may be a request handler).
        _offer_reply!(exec, reply) ||
            Threads.atomic_add!(server.runtime.ws_dropped, UInt64(1))
    end
    return nothing
end

"""
    sendws(server, client::WSClient, data) → nothing

Send one frame to a single WebSocket client (`Message`, `String`, or
`Vector{UInt8}`; `nothing` is a no-op). With an async executor the frame is
routed through the reply queue like `broadcastws`, so it is safe to call from
any task; with a sync executor it is written directly and must be called from
the poll thread (i.e. inside a handler). A closed/stale client is skipped.
"""
function sendws(server::AbstractServer, client::Kernel.WSClient, data)
    tagged = tag_ws(client.id, data)
    tagged === nothing && return nothing
    exec = server.executor
    if exec isa AsyncExecutor
        _offer_reply!(exec, tagged) ||
            Threads.atomic_add!(server.runtime.ws_dropped, UInt64(1))
    else
        conn = get(server.runtime.connections, client.id, nothing)
        conn === nothing && return nothing
        send_ws_frame!(conn, tagged.message)
    end
    return nothing
end

# --- WS Dispatch ---

# WS dispatch hooks: the route resolved at upgrade is cached on `WSConn` so
# message and close callbacks never re-run `matchws`/param decoding. Dynamic
# routers store the endpoint; StaticRouter stores route index + params and
# recovers the concrete route/param types in the generated dispatch below.
function ws_message(server::AbstractServer, router::AbstractRouter,
                    request::Kernel.Tagged{Kernel.Intent})
    wsc = request.payload.conn
    endpoint = wsc.cached_endpoint
    if endpoint !== nothing
        client = _ws_client(request.id, wsc, server, wsc.cached_params)
        return call_ws_endpoint(endpoint, request, client)
    end
    matched = matchws(router, request.payload.uri)
    matched === nothing && return nothing
    endpoint, params = matched
    client = _ws_client(request.id, wsc, server, params)
    return call_ws_endpoint(endpoint, request, client)
end

function ws_close(server::AbstractServer, router::AbstractRouter, conn_id::Int,
                  wsc::Kernel.WSConn)
    endpoint = wsc.cached_endpoint
    params = wsc.cached_params
    if endpoint === nothing
        matched = matchws(router, wsc.uri)
        matched === nothing && return nothing
        endpoint, params = matched
    end
    endpoint.on_close === nothing && return nothing
    try
        endpoint.on_close(_ws_client(conn_id, wsc, server, params))
    catch e
        @log_error "WebSocket on_close error uri=$(wsc.uri)" e catch_backtrace()
    end
    return nothing
end

# --- StaticRouter: typed WS dispatch (no Dict, no abstract handler call) ---

@inline function _invoke_ws_static(route::Kernel.StaticWSRoute{M,O,C,PT},
                                   request::Kernel.Tagged{Kernel.Intent},
                                   client::Kernel.WSClient) where {M,O,C,PT}
    try
        res = route.on_message(request.payload.body, client)
        return tag_ws(request.id, res)
    catch e
        @log_error "WebSocket on_message error uri=$(request.payload.uri)" e catch_backtrace()
    end
    return nothing
end

# Typed dispatch by cached static route index: the params NamedTuple type comes
# from the route's path type, keeping handlers and `WSClient{P,R}` concrete.
@generated function _dispatch_ws_static(routes::Routes, idx::Int, request, server) where {Routes<:Tuple}
    exprs = Any[]
    for i in 1:length(Routes.parameters)
        RT = Routes.parameters[i]
        PT = RT.parameters[4]
        ParamsT = Kernel._ws_params_nt_type(PT)
        push!(exprs, quote
            if idx == $i
                params = request.payload.conn.cached_params::$(ParamsT)
                client = _ws_client(request.id, request.payload.conn, server, params)
                return _invoke_ws_static(routes[$i], request, client)
            end
        end)
    end
    push!(exprs, :(return nothing))
    return Expr(:block, exprs...)
end

@generated function _dispatch_ws_static_close(routes::Routes, idx::Int, conn_id::Int,
                                               wsc::Kernel.WSConn, server) where {Routes<:Tuple}
    exprs = Any[]
    for i in 1:length(Routes.parameters)
        RT = Routes.parameters[i]
        if RT.parameters[3] === Nothing
            push!(exprs, :(idx == $i && return nothing))
        else
            PT = RT.parameters[4]
            ParamsT = Kernel._ws_params_nt_type(PT)
            push!(exprs, quote
                if idx == $i
                    params = wsc.cached_params::$(ParamsT)
                    return _run_ws_close(routes[$i].on_close,
                        _ws_client(conn_id, wsc, server, params))
                end
            end)
        end
    end
    push!(exprs, :(return nothing))
    return Expr(:block, exprs...)
end

@inline _scan_ws_msg(::Tuple{}, uri, parts, request, server) = nothing
@inline function _scan_ws_msg(routes::Tuple, uri, parts, request, server)
    route = routes[1]
    params = Kernel._match_ws_static(route, uri, parts)
    if params !== nothing
        client = _ws_client(request.id, request.payload.conn, server, params)
        return _invoke_ws_static(route, request, client)
    end
    return _scan_ws_msg(Base.tail(routes), uri, parts, request, server)
end

function ws_message(server::AbstractServer, router::StaticRouter,
                    request::Kernel.Tagged{Kernel.Intent})
    wsc = request.payload.conn
    idx = wsc.route_idx
    idx > 0 && return _dispatch_ws_static(router.ws_routes, idx, request, server)
    # Fallback for manually registered / synthetic connections without a cached
    # handshake route (tests and direct `ws_register!` callers).
    uri = request.payload.uri
    parts = Kernel._parts_for(Val(Kernel._has_ws_patterns(router.ws_routes)), uri)
    return _scan_ws_msg(router.ws_routes, uri, parts, request, server)
end

@inline _run_ws_close(::Nothing, client) = nothing
@inline function _run_ws_close(f::F, client) where {F}
    try
        f(client)
    catch e
        @log_error "WebSocket on_close error" e catch_backtrace()
    end
    return nothing
end

@inline _scan_ws_close(::Tuple{}, uri, parts, conn_id, wsc, server) = nothing
@inline function _scan_ws_close(routes::Tuple, uri, parts, conn_id, wsc, server)
    route = routes[1]
    params = Kernel._match_ws_static(route, uri, parts)
    if params !== nothing
        return _run_ws_close(route.on_close, _ws_client(conn_id, wsc, server, params))
    end
    return _scan_ws_close(Base.tail(routes), uri, parts, conn_id, wsc, server)
end

function ws_close(server::AbstractServer, router::StaticRouter, conn_id::Int, wsc::Kernel.WSConn)
    idx = wsc.route_idx
    idx > 0 && return _dispatch_ws_static_close(router.ws_routes, idx, conn_id, wsc, server)
    parts = Kernel._parts_for(Val(Kernel._has_ws_patterns(router.ws_routes)), wsc.uri)
    return _scan_ws_close(router.ws_routes, wsc.uri, parts, conn_id, wsc, server)
end

# --- Transport entry points ---

invoke_ws(server::AbstractServer, request::Kernel.Tagged{Kernel.Intent}) =
    ws_message(server, server.router, request)

tag_ws(id, res::Message)        = Kernel.WSMessageReply(id, res)
tag_ws(id, res::String)         = tag_ws(id, Message(res))
tag_ws(id, res::Vector{UInt8})  = tag_ws(id, Message(res))
tag_ws(id, ::Nothing)           = nothing

function call_ws_endpoint(endpoint::WSEndpoint, request::Kernel.Tagged{Kernel.Intent},
                          client::Kernel.WSClient)
    try
        res = endpoint.on_message(request.payload.body, client)
        return tag_ws(request.id, res)
    catch e
        @log_error "WebSocket on_message error uri=$(request.payload.uri)" e catch_backtrace()
    end
    return nothing
end

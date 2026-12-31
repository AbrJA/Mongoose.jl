"""
    WebSocket types — loaded early (before Router) since Router references WSEndpoint.
"""

# --- Connection tracking ---

"""
    WSConn — internal per-connection record (one per open WebSocket).

    Owns the per-connection `state` (user data, released with the connection)
    and the handshake `request` (headers, DI services, remote address), so
    callbacks can receive a [`WSClient`](@ref) handle without re-parsing FFI
    data. The route resolved at upgrade is cached on the connection so message
    and close callbacks never re-run `matchws` or decode path parameters:
    `route_idx` is the 1-based position in a `StaticRouter`'s route tuple (0
    for other routers), `cached_endpoint` holds the resolved endpoint for
    dynamic routers, and `cached_params` the route's typed `NamedTuple`.
    Guarded by `WSRegistry.lock` for the registry maps; `state` itself is
    shared with handlers.
"""
mutable struct WSConn
    const uri::String
    const request::Request
    const state::Dict{Symbol,Any}
    last_active::UInt64
    closing::Bool
    const route_idx::Int
    const cached_endpoint::Any
    const cached_params::Any
    WSConn(uri::String, request::Request, t::UInt64=time_ns(), closing::Bool=false) =
        new(uri, request, Dict{Symbol,Any}(), t, closing, 0, nothing, NamedTuple())
    WSConn(uri::String, request::Request, route_idx::Int, cached_endpoint, cached_params,
           t::UInt64=time_ns(), closing::Bool=false) =
        new(uri, request, Dict{Symbol,Any}(), t, closing, route_idx,
            cached_endpoint, cached_params)
end

# --- WSMessage ---

"""
    WSMessage — one WebSocket frame.

    `data` is either the UTF-8 text of a text frame or the raw bytes of a
    binary frame. WebSocket handlers receive a `WSMessage` plus a
    [`WSClient`](@ref) handle, and may return a `WSMessage` to reply (or
    `nothing` for no reply).
"""
struct WSMessage
    data::Union{String,Vector{UInt8}}
end

# --- WSClient (public per-connection handle) ---

"""
    WSClient{P,R} — the per-connection context passed to WebSocket callbacks.

    Fields:
    - `id::Int` — stable connection id (unique per server, monotonic).
    - `uri::String` — the path this connection upgraded on.
    - `params::P` — typed route parameters (a `NamedTuple`; empty for exact
      routes).
    - `request::R` — the handshake request, with DI services attached:
      `service(client.request, Val(:db))`, headers, `remote_addr`. `R` is the
      server's concrete request type, so DI access stays type-stable and
      trim-safe.
    - `state::Dict{Symbol,Any}` — per-connection state; create it in `on_open`
      and release it in `on_close` (it dies with the connection).

    ```julia
    ws!(app, "/chat";
        on_open    = (req, client) -> (client.state[:joined] = time(); true),
        on_message = (msg, client) -> WSMessage("echo: \$(msg.data)"),
        on_close   = client -> audit(client.uri, client.state))
    ```

    Messages from one connection are dispatched in arrival order by default
    (`ws_ordered=true`, one in-flight handler per connection). Set
    `App(N; ws_ordered=false)` to run them concurrently on the worker pool;
    guard `state` mutations (and any shared state touched from `on_close`)
    with a lock when callbacks can overlap.
"""
struct WSClient{P,R}
    id::Int
    uri::String
    params::P
    request::R
    state::Dict{Symbol,Any}
end

# --- Intent (internal: received WS message + source connection) ---

struct Intent
    body::WSMessage
    uri::String
    conn::WSConn
end

# --- WebSocket endpoint ---

struct WSEndpoint{M,O,C}
    on_message::M
    on_open::O
    on_close::C
    allowed_origins::Vector{String}   # empty = allow any Origin
end

function WSEndpoint(; on_message::M, on_open::O=nothing,
                    on_close::C=nothing,
                    allowed_origins=nothing) where {M,O,C}
    return WSEndpoint{M,O,C}(on_message, on_open, on_close, asstrings(allowed_origins))
end

# --- Internal tagged message wrapper (ordered WS queue) ---

struct Tagged{T}
    id::Int
    payload::T
end

# --- Ordered dispatch (per-connection FIFO, poll thread only) ---

"""
    WSOrderedReply — completion marker for one ordered WS message job.

    Carries the handler's optional reply `WSMessage` (or `nothing`) so the poll
    thread sends the reply and only then releases the next queued message for
    the same connection.
"""
struct WSOrderedReply
    id::Int
    reply::Union{Nothing,WSMessage}
end

"""
    WSMessageReply — one unordered WebSocket frame reply for connection `id`.

    The connection id travels in the reply object itself; dispatch selects
    `_deliver_reply!` by concrete type instead of unwrapping a `Tagged`.
"""
struct WSMessageReply
    id::Int
    message::WSMessage
end

"""
    WSPending — per-connection pending queue for ordered WebSocket dispatch.

    `queue` holds messages waiting behind the in-flight job with `head` as the
    index of the next waiting entry (FIFO without O(n) `popfirst!` shifts;
    consumed prefixes are compacted amortized). `running` is true while a job
    is submitted. Only the poll thread mutates it.
"""
mutable struct WSPending
    queue::Vector{Tagged{Intent}}
    head::Int
    running::Bool
    WSPending() = new(Tagged{Intent}[], 1, false)
end

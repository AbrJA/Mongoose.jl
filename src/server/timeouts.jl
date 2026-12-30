# --- Per-request timeouts (poll-loop deadlines) ---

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
    RequestTracker — poll-thread deadline/runaway state for async HTTP requests.

    Deadlines are registered in poll-thread order; with a fixed
    `request_timeout_ms` this insertion order is non-decreasing in deadline, so
    a lazy-head vector suffices instead of a heap or an O(pending) scan per
    poll. `runaways` counts timed-out slots whose worker reply is still owed.
"""
mutable struct RequestTracker
    requests::Dict{Int,RequestSlot}
    order::Vector{Tuple{UInt64,Int}}
    head::Int
    runaways::Threads.Atomic{Int}
    RequestTracker() = new(Dict{Int,RequestSlot}(), Tuple{UInt64,Int}[],
                            1, Threads.Atomic{Int}(0))
end

@inline function _reset_tracker!(t::RequestTracker)
    empty!(t.requests)
    empty!(t.order)
    t.head = 1
    t.runaways[] = 0
    return t
end

function _register_timeout!(server::AbstractServer, id::Int, conn::MgConnection,
                            req::Request, timeout_ms::Int)
    deadline = time_ns() + UInt64(timeout_ms) * UInt64(1_000_000)
    t = server.runtime.timeouts
    t.requests[id] = RequestSlot(conn, req, deadline)
    push!(t.order, (deadline, id))
    return nothing
end

@inline function _slot_active(requests::Dict{Int,RequestSlot}, id::Int)::Bool
    slot = get(requests, id, nothing)
    return slot !== nothing && !slot.runaway
end

function _next_deadline_ns(server::AbstractServer)::UInt64
    t = server.runtime.timeouts
    requests = t.requests
    isempty(requests) && return typemax(UInt64)
    order = t.order
    head = t.head
    n = length(order)
    while head <= n && !_slot_active(requests, order[head][2])
        head += 1
    end
    if head > n
        empty!(order)
        t.head = 1
        return typemax(UInt64)
    end
    if head > 1024 && head * 2 > n
        w = 0
        @inbounds for i in head:n
            e = order[i]
            if _slot_active(requests, e[2])
                w += 1
                order[w] = e
            end
        end
        resize!(order, w)
        head = 1
    end
    t.head = head
    return order[head][1]
end

function _async_poll_timeout_ms(server::AbstractServer)::Int
    base = server.config.poll_timeout_ms
    isempty(server.runtime.timeouts.requests) && return base
    dn = _next_deadline_ns(server)
    dn == typemax(UInt64) && return base
    now = time_ns()
    dn <= now && return 0
    rem_ms = cld(dn - now, UInt64(1_000_000))
    rem_ms >= UInt64(base) && return base
    return Int(rem_ms)
end

function _expire_request!(server::AbstractServer, id::Int, slot::RequestSlot)::Bool
    conns = server.runtime.connections
    conn = get(conns, id, nothing)
    bound = conn !== nothing && conn == slot.conn
    bound && delete!(conns, id)
    st = get(server.runtime.conns, slot.conn, nothing)
    st !== nothing && st.req_id == id && (st.req_id = 0)
    # The worker is still inside the handler: count it until its late reply
    # arrives (discarded by id) so max_bg_tasks still reflects real occupancy.
    slot.runaway = true
    Threads.atomic_add!(server.runtime.timeouts.runaways, 1)
    req = slot.req
    @log_warn "Request timeout uri=$(req.uri)"
    bound || return false
    resp = errorresponse(server, req, 504)
    rid = _resolve_rid(req, server)
    echo = _close_echo_flag(resp, req)
    _send_http_response!(server, conn, resp, rid, echo)
    (_response_wants_close(resp) || echo) && mgjl_conn_close_after_send(conn)
    return true
end

function expire_timeouts!(server::AbstractServer)::Bool
    t = server.runtime.timeouts
    requests = t.requests
    isempty(requests) && return false
    order = t.order
    head = t.head
    n = length(order)
    now = time_ns()
    did_send = false
    while head <= n
        deadline, id = order[head]
        deadline > now && break
        head += 1
        slot = get(requests, id, nothing)
        (slot === nothing || slot.runaway) && continue
        _expire_request!(server, id, slot) && (did_send = true)
    end
    t.head = head
    if head > n
        empty!(order)
        t.head = 1
    elseif head > 1024 && head * 2 > n
        w = 0
        @inbounds for i in head:n
            e = order[i]
            if _slot_active(requests, e[2])
                w += 1
                order[w] = e
            end
        end
        resize!(order, w)
        t.head = 1
    end
    return did_send
end

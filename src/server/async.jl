mutable struct AsyncExecutor <: AbstractExecutor
    workers::Int
    queue_size::Int
    worker_tasks::Vector{Task}
    calls::Channel{Function}
    replies::Channel{Kernel.Tagged{Kernel.ReplyPayload}}
    inflight::Threads.Atomic{Int}
    stopping::Threads.Atomic{Bool}
    wake_mgr::Ptr{Cvoid}
    wake_target::Culong
    wake_pending::Threads.Atomic{Bool}
end

@doc """
    AsyncExecutor — bounded worker pool with a reply queue.

    Architecture:
    - Transport submits closures (`() → Union{Nothing,Kernel.Tagged}`) via `submit!`.
    - `workers` threads dequeue and run jobs, pushing replies onto `replies`.
    - The event loop drains `replies` (see `dispatch_replies!`) and sends them
      through the transport's connections.
    - `supervise_workers!` respawns dead workers on a timer.

    The executor never interprets requests/responses; it only runs jobs and
    ships the replies they produce. Timeout policy is applied by the transport
    when it builds a job.
""" AsyncExecutor

function AsyncExecutor(workers::Int, queue_size::Int)
    return AsyncExecutor(workers, queue_size, Task[],
        Channel{Function}(queue_size),
        Channel{Kernel.Tagged{Kernel.ReplyPayload}}(queue_size),
        Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false),
        C_NULL, Culong(0), Threads.Atomic{Bool}(false))
end

AsyncExecutor(workers::Integer; queue_size::Integer=1024) =
    AsyncExecutor(Int(workers), Int(queue_size))

Base.show(io::IO, e::AsyncExecutor) =
    print(io, "AsyncExecutor(", e.workers, " workers, queue ", e.queue_size, ")")

# --- Lifecycle ---

function init_executor!(exec::AsyncExecutor)
    exec.calls = Channel{Function}(exec.queue_size)
    exec.replies = Channel{Kernel.Tagged{Kernel.ReplyPayload}}(exec.queue_size)
    exec.stopping[] = false
    exec.wake_mgr = C_NULL
    exec.wake_target = Culong(0)
    exec.wake_pending[] = false
    empty!(exec.worker_tasks)
    return exec
end

function start!(exec::AsyncExecutor, app::AbstractServer)
    exec.wake_mgr = app.runtime.manager.ptr
    exec.wake_target = app.runtime.wake_id
    exec.wake_pending[] = false
    spawn_workers!(exec)
    return exec
end

# Standalone executor (unit tests): no manager to wake.
function start!(exec::AsyncExecutor, ::Nothing)
    exec.wake_mgr = C_NULL
    exec.wake_target = Culong(0)
    exec.wake_pending[] = false
    spawn_workers!(exec)
    return exec
end

function spawn_workers!(exec::AsyncExecutor)
    empty!(exec.worker_tasks)
    for _ in 1:exec.workers
        push!(exec.worker_tasks, Threads.@spawn worker_loop(exec))
    end
end

"""
    stop!(exec::AsyncExecutor; timeout=5.0)

Stop the worker pool. `calls` is closed first, then replies are drained while
workers are joined so a full reply queue cannot deadlock the join. The join is
bounded by `timeout` seconds: a handler that never returns is abandoned (its
task keeps running, as before) instead of hanging shutdown forever.
"""
function stop!(exec::AsyncExecutor; timeout::Real=5.0)
    exec.stopping[] = true
    # Disable wakeup before teardown: a worker abandoned after `timeout` must
    # not touch a manager that shutdown! may free once stop! returns.
    exec.wake_mgr = C_NULL
    exec.wake_target = Culong(0)
    exec.wake_pending[] = false
    close(exec.calls)
    deadline = time() + timeout
    while time() < deadline
        all(istaskdone, exec.worker_tasks) && break
        # Consume replies so workers blocked in put! can finish their loop.
        while isready(exec.replies)
            try take!(exec.replies) catch; break; end
        end
        yield()
    end
    if !all(istaskdone, exec.worker_tasks)
        @log_warn "Executor stop: $(count(!istaskdone, exec.worker_tasks)) worker(s) still running after $(timeout)s; abandoning"
    end
    close(exec.replies)
    empty!(exec.worker_tasks)
    return exec
end

haspending(exec::AsyncExecutor) =
    isready(exec.calls) || isready(exec.replies) || exec.inflight[] > 0

# --- Cross-thread poll wakeup (mg_wakeup) ---

# One const byte; mg_wakeup() requires a non-null payload buffer only when
# len > 0 (we send one byte so the packet is always [8-byte id, 1-byte data]).
const _WAKEUP_PAYLOAD = UInt8[0]

@inline function _signal_wakeup!(exec::AsyncExecutor)
    exec.stopping[] && return nothing
    mgr = exec.wake_mgr
    target = exec.wake_target
    (mgr == C_NULL || target == 0) && return nothing
    # Coalesce bursts: only the first producer between poll iterations sends
    # a datagram; the event loop clears the flag right after mg_mgr_poll.
    Threads.atomic_xchg!(exec.wake_pending, true) === false || return nothing
    ok = mg_wakeup(mgr, target, pointer(_WAKEUP_PAYLOAD), 1)
    ok || (exec.wake_pending[] = false)
    return nothing
end

# --- Submission ---

@inline function submit!(exec::AsyncExecutor, job::F) where {F<:Function}
    isopen(exec.calls) || return false
    Base.n_avail(exec.calls) >= exec.queue_size && return false
    try
        put!(exec.calls, job)
    catch e
        e isa InvalidStateException || rethrow(e)
        return false
    end
    return true
end

# --- Worker loop ---

function worker_loop(exec::AsyncExecutor)
    for job in exec.calls
        Threads.atomic_add!(exec.inflight, 1)
        try
            # Long-lived workers are pinned to their spawn world age;
            # `invokelatest` lets them run jobs submitted later.
            reply = Base.invokelatest(job)
            reply === nothing && continue
            if isopen(exec.replies)
                put!(exec.replies, reply)
                _signal_wakeup!(exec)
            end
        catch e
            # A failing job must not kill the worker (and thus the pool).
            e isa InvalidStateException ||
                @log_error "Worker job error" e catch_backtrace()
        finally
            Threads.atomic_sub!(exec.inflight, 1)
        end
    end
end

# --- Supervisor ---

function supervise_workers!(exec::AsyncExecutor)
    exec.stopping[] && return nothing
    for i in eachindex(exec.worker_tasks)
        t = exec.worker_tasks[i]
        if istaskdone(t)
            istaskfailed(t) && @log_warn "Worker $i died, respawning"
            exec.worker_tasks[i] = Threads.@spawn worker_loop(exec)
        end
    end
    return nothing
end

# Async executor shutdown uses the configured drain budget.
_stop_executor(exec::AsyncExecutor, timeout::Real) = stop!(exec; timeout=timeout)

# --- App wiring (server-level orchestration) ---

function init_server!(app::App)
    verify_abi!()
    app.runtime.manager = Manager()
    _init_executor!(app.executor)
    empty!(app.runtime.connections)
    empty!(app.runtime.timed)
    empty!(app.runtime.timed_order)
    app.runtime.timed_head = 1
    empty!(app.runtime.runaway_ids)
    app.runtime.runaways[] = 0
    empty!(app.runtime.streams)
    empty!(app.runtime.ws_clients)
    empty!(app.runtime.ws_gen_ids)
    empty!(app.runtime.ws_pending)
    empty!(app.runtime.conn_times)
    empty!(app.runtime.awaiting_headers)
    empty!(app.runtime.awaiting_body)
    empty!(app.runtime.conn_addr)
    empty!(app.runtime.conn_http10)
    app.runtime.wake_id = Culong(0)
    app.runtime.wakeups[] = 0
end

# Executor-specific barriers: `App{R,E}` carries the concrete executor, so
# these resolve statically instead of an `isa` branch per call.
_init_executor!(::SyncExecutor) = nothing
_init_executor!(exec::AsyncExecutor) = init_executor!(exec)

haspending(app::App) = _haspending(app.executor, app)
_haspending(::SyncExecutor, app::App) = !isempty(app.runtime.streams)
_haspending(exec::AsyncExecutor, app::App) = haspending(exec) || !isempty(app.runtime.streams)

# --- Per-request timeouts (poll-loop deadlines) ---

# Deadlines are registered in poll-thread order; with a fixed
# `request_timeout_ms` this insertion order is non-decreasing in deadline, so
# a lazy-head vector suffices instead of a heap or an O(pending) scan per poll.
function _register_timeout!(server::AbstractServer, id::Int, conn::MgConnection,
                            req::Request, timeout_ms::Int)
    deadline = time_ns() + UInt64(timeout_ms) * UInt64(1_000_000)
    server.runtime.timed[id] = TimedRequest(deadline, conn, req)
    push!(server.runtime.timed_order, (deadline, id))
    return nothing
end

function _next_deadline_ns(server::AbstractServer)::UInt64
    timed = server.runtime.timed
    isempty(timed) && return typemax(UInt64)
    order = server.runtime.timed_order
    head = server.runtime.timed_head
    n = length(order)
    while head <= n && !haskey(timed, order[head][2])
        head += 1
    end
    if head > n
        empty!(order)
        server.runtime.timed_head = 1
        return typemax(UInt64)
    end
    if head > 1024 && head * 2 > n
        w = 0
        @inbounds for i in head:n
            e = order[i]
            if haskey(timed, e[2])
                w += 1
                order[w] = e
            end
        end
        resize!(order, w)
        head = 1
    end
    server.runtime.timed_head = head
    return order[head][1]
end

function _async_poll_timeout_ms(server::AbstractServer)::Int
    base = server.config.poll_timeout_ms
    isempty(server.runtime.timed) && return base
    dn = _next_deadline_ns(server)
    dn == typemax(UInt64) && return base
    now = time_ns()
    dn <= now && return 0
    rem_ms = cld(dn - now, UInt64(1_000_000))
    rem_ms >= UInt64(base) && return base
    return Int(rem_ms)
end

function _expire_request!(server::AbstractServer, id::Int, pending::TimedRequest)::Bool
    conns = server.runtime.connections
    conn = get(conns, id, nothing)
    bound = conn !== nothing && conn == pending.conn
    bound && delete!(conns, id)
    # The worker is still inside the handler: count it until its late reply
    # arrives (discarded by id) so max_bg_tasks still reflects real occupancy.
    push!(server.runtime.runaway_ids, id)
    Threads.atomic_add!(server.runtime.runaways, 1)
    req = pending.req
    @log_warn "Request timeout uri=$(req.uri)"
    bound || return false
    resp = errorresponse(server, req, 504)
    rid = _resolve_rid(req, server)
    echo = _close_echo_flag(resp, req)
    send_http_response!(conn, resp, rid, echo)
    (_response_wants_close(resp) || echo) && mgjl_conn_close_after_send(conn)
    return true
end

function expire_timeouts!(server::AbstractServer)::Bool
    timed = server.runtime.timed
    isempty(timed) && return false
    order = server.runtime.timed_order
    head = server.runtime.timed_head
    n = length(order)
    now = time_ns()
    did_send = false
    while head <= n
        deadline, id = order[head]
        deadline > now && break
        head += 1
        pending = pop!(timed, id, nothing)
        pending === nothing && continue
        _expire_request!(server, id, pending) && (did_send = true)
    end
    server.runtime.timed_head = head
    if head > n
        empty!(order)
        server.runtime.timed_head = 1
    elseif head > 1024 && head * 2 > n
        w = 0
        @inbounds for i in head:n
            e = order[i]
            if haskey(timed, e[2])
                w += 1
                order[w] = e
            end
        end
        resize!(order, w)
        server.runtime.timed_head = 1
    end
    return did_send
end

function drain_poll!(app::App)
    mg_mgr_poll(app.runtime.manager.ptr, 10)
    app.executor isa AsyncExecutor &&
        Threads.atomic_xchg!(app.executor.wake_pending, false)
    did_send = dispatch_replies!(app)
    expire_timeouts!(app) && (did_send = true)
    did_send && mg_mgr_poll(app.runtime.manager.ptr, 0)
    # The event loop may already have exited during shutdown; drain streams
    # here too so `drain!` can actually finish them (poll-thread only).
    drain_streams!(app)
end

dispatch_replies!(app::App)::Bool = _dispatch_replies!(app.executor, app)
_dispatch_replies!(::SyncExecutor, app::App)::Bool = false

# Non-blocking offer: false when full (callers drop frames). `isready` is a
# consumer predicate; producers compare n_avail to capacity.
@inline function _offer_reply!(exec::AsyncExecutor, reply)::Bool
    isopen(exec.replies) || return false
    Base.n_avail(exec.replies) < exec.queue_size || return false
    put!(exec.replies, reply)
    _signal_wakeup!(exec)
    return true
end

# Send one WS frame on the poll thread; false when dropped (slow reader) or failed.
function _send_ws_message!(app::App, conn::MgConnection, payload::Message)::Bool
    cap = app.config.send_buffer_bytes
    if cap > 0 && _send_buffered(conn) >= cap
        # Slow reader: drop the frame (observable via mongoose_ws_frames_dropped).
        Threads.atomic_add!(app.runtime.ws_dropped, UInt64(1))
        return false
    end
    try
        send_ws_frame!(conn, payload)
        return true
    catch e
        @log_error "WebSocket send error" e catch_backtrace()
        return false
    end
end

function _dispatch_replies!(exec::AsyncExecutor, app::App)::Bool
    did_send = false
    while isopen(exec.replies) && isready(exec.replies)
        reply = try take!(exec.replies) catch e; e isa InvalidStateException && break; rethrow(e) end
        if app.config.request_timeout_ms > 0
            delete!(app.runtime.timed, reply.id)
            if reply.id in app.runtime.runaway_ids
                delete!(app.runtime.runaway_ids, reply.id)
                Threads.atomic_sub!(app.runtime.runaways, 1)
            end
        end
        conn = get(app.runtime.connections, reply.id, nothing)
        if conn === nothing
            # Connection gone (or request timed out): drop the late reply by
            # monotonic id and release any collection state it owned.
            if reply.payload isa Kernel.StreamStart
                close(reply.payload.chan)
            elseif reply.payload isa Kernel.WSOrderedReply
                _ws_finish_message!(app, reply.id)
            end
            continue
        end
        if reply.payload isa Response
            send_http_response!(conn, reply.payload)
            _response_wants_close(reply.payload) && mgjl_conn_close_after_send(conn)
            delete!(app.runtime.connections, reply.id)
            did_send = true
        elseif reply.payload isa Kernel.HTTPReply
            hp = reply.payload
            send_http_response!(conn, hp.response, hp.rid, hp.close)
            hp.close && mgjl_conn_close_after_send(conn)
            delete!(app.runtime.connections, reply.id)
            did_send = true
        elseif reply.payload isa Kernel.StreamStart
            try
                send_stream_start!(app, conn, reply.payload)
                did_send = true
            catch e
                @log_error "Stream error" e catch_backtrace()
            end
            delete!(app.runtime.connections, reply.id)
        elseif reply.payload isa Kernel.WSOrderedReply
            msg = reply.payload.reply
            if msg !== nothing
                _send_ws_message!(app, conn, msg) && (did_send = true)
            end
            # Reply is on the wire before the next queued message is released.
            _ws_finish_message!(app, reply.id)
        else  # Message (WebSocket, unordered dispatch)
            _send_ws_message!(app, conn, reply.payload) && (did_send = true)
        end
    end
    return did_send
end

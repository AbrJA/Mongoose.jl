# --- Bounded lock-free MPMC ring buffer (Vyukov sequence slots) ---
#
# Used for both queues: `calls` is SPMC (poll thread → workers) and `replies`
# is MPSC (workers/tasks → poll thread); the same algorithm handles both with
# a per-slot sequence number, no global lock on the fast path, and true
# non-blocking offers. Waiting consumers/producers park on Threads.Condition
# after a short recheck; `dev`/wake logic stays outside the ring.

mutable struct RingSlot
    @atomic seq::Int
    value::Any
    RingSlot(seq::Int) = new(seq, nothing)
end

mutable struct RingBuffer{T}
    const slots::Vector{RingSlot}
    const mask::Int
    const capacity::Int
    const limit::Int
    const enq_pos::Threads.Atomic{Int}
    const deq_pos::Threads.Atomic{Int}
    const count::Threads.Atomic{Int}
    const closed::Threads.Atomic{Bool}
    const wait_get::Threads.Atomic{Int}
    const wait_put::Threads.Atomic{Int}
    const get_cond::Threads.Condition
    const put_cond::Threads.Condition
end

function RingBuffer{T}(capacity::Int) where {T}
    limit = max(capacity, 1)
    # Vyukov's sequence protocol needs at least 2 physical slots; non-power-of-two
    # logical capacities are enforced exactly through the reservation counter.
    cap = limit <= 1 ? 2 : nextpow(2, limit)
    slots = Vector{RingSlot}(undef, cap)
    @inbounds for i in 1:cap
        slots[i] = RingSlot(i - 1)
    end
    return RingBuffer{T}(slots, cap - 1, cap, limit,
        Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        Threads.Atomic{Bool}(false), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        Threads.Condition(), Threads.Condition())
end

@inline _ring_count(r::RingBuffer) = r.count[]
@inline _ring_isopen(r::RingBuffer) = !r.closed[]

@inline function _ring_claim_publish!(r::RingBuffer{T}, x::T, counted::Bool)::Bool where {T}
    pos = r.enq_pos[]
    slots = r.slots
    mask = r.mask
    while true
        slot = slots[(pos & mask) + 1]
        seq = @atomic :acquire slot.seq
        dif = seq - pos
        if dif == 0
            if Threads.atomic_cas!(r.enq_pos, pos, pos + 1) == pos
                counted || Threads.atomic_add!(r.count, 1)
                slot.value = x
                @atomic :release slot.seq = pos + 1
                return true
            end
            pos = r.enq_pos[]
        elseif dif < 0
            return false
        else
            pos = r.enq_pos[]
        end
    end
end

@inline function _ring_try_put!(r::RingBuffer{T}, x::T)::Bool where {T}
    r.closed[] && return false
    if r.limit < r.capacity
        # Exact logical capacity (queue_size=1 or non-power-of-two): reserve a
        # count slot first; the physical ring has room for every reservation.
        while true
            c = r.count[]
            c >= r.limit && return false
            Threads.atomic_cas!(r.count, c, c + 1) == c && break
        end
        if r.closed[]
            Threads.atomic_sub!(r.count, 1)
            return false
        end
        if _ring_claim_publish!(r, x, true)
            return true
        end
        Threads.atomic_sub!(r.count, 1)
        return false
    end
    return _ring_claim_publish!(r, x, false)
end

@inline function _ring_try_get!(r::RingBuffer{T})::Union{Nothing,T} where {T}
    pos = r.deq_pos[]
    slots = r.slots
    mask = r.mask
    while true
        slot = slots[(pos & mask) + 1]
        seq = @atomic :acquire slot.seq
        dif = seq - (pos + 1)
        if dif == 0
            if Threads.atomic_cas!(r.deq_pos, pos, pos + 1) == pos
                x = slot.value::T
                slot.value = nothing
                @atomic :release slot.seq = pos + r.capacity
                Threads.atomic_sub!(r.count, 1)
                return x
            end
            pos = r.deq_pos[]
        elseif dif < 0
            return nothing
        else
            pos = r.deq_pos[]
        end
    end
end

@inline function _ring_wake_get!(r::RingBuffer)
    r.wait_get[] > 0 || return nothing
    lock(r.get_cond)
    try
        notify(r.get_cond; all=false)
    finally
        unlock(r.get_cond)
    end
    return nothing
end

@inline function _ring_wake_put!(r::RingBuffer)
    r.wait_put[] > 0 || return nothing
    lock(r.put_cond)
    try
        notify(r.put_cond; all=true)
    finally
        unlock(r.put_cond)
    end
    return nothing
end

function _ring_close!(r::RingBuffer)
    r.closed[] = true
    lock(r.get_cond)
    try
        notify(r.get_cond; all=true)
    finally
        unlock(r.get_cond)
    end
    lock(r.put_cond)
    try
        notify(r.put_cond; all=true)
    finally
        unlock(r.put_cond)
    end
    return nothing
end

# Recommended non-blocking consumer pop: consumes one item and wakes a
# producer blocked on a full ring. `_ring_try_get!` is the low-level primitive.
@inline function _ring_try_take!(r::RingBuffer{T})::Union{Nothing,T} where {T}
    x = _ring_try_get!(r)
    x === nothing || _ring_wake_put!(r)
    return x
end

# Drain all currently ready items, invoking `f` on each; wakes blocked
# producers when at least one item was consumed. Returns the item count.
function _ring_drain!(r::RingBuffer{T}, f::F)::Int where {T,F}
    n = 0
    while true
        x = _ring_try_take!(r)
        x === nothing && break
        f(x)
        n += 1
    end
    return n
end

# Blocking take: returns nothing only when the ring is closed and drained.
function _ring_take!(r::RingBuffer{T})::Union{Nothing,T} where {T}
    while true
        x = _ring_try_get!(r)
        if x !== nothing
            _ring_wake_put!(r)
            return x
        end
        r.closed[] && return nothing
        x = nothing
        lock(r.get_cond)
        try
            Threads.atomic_add!(r.wait_get, 1)
            x = _ring_try_get!(r)
            if x === nothing
                r.closed[] && return nothing
                wait(r.get_cond)
                x = _ring_try_get!(r)
            end
        finally
            Threads.atomic_sub!(r.wait_get, 1)
            unlock(r.get_cond)
        end
        if x !== nothing
            _ring_wake_put!(r)
            return x
        end
    end
end

# Blocking put (workers only): waits for space; false when closed.
function _ring_put!(r::RingBuffer{T}, x::T)::Bool where {T}
    while true
        if _ring_try_put!(r, x)
            _ring_wake_get!(r)
            return true
        end
        r.closed[] && return false
        lock(r.put_cond)
        try
            Threads.atomic_add!(r.wait_put, 1)
            if _ring_try_put!(r, x)
                _ring_wake_get!(r)
                return true
            end
            r.closed[] && return false
            wait(r.put_cond)
        finally
            Threads.atomic_sub!(r.wait_put, 1)
            unlock(r.put_cond)
        end
    end
end

# --- Padded per-worker inflight counters (no shared cache-line contention) ---

mutable struct PaddedCounter
    @atomic value::Int
    pad::NTuple{15,Int}
    PaddedCounter() = new(0, (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
end

struct InflightCounters
    counters::Vector{PaddedCounter}
end
InflightCounters(n::Int) =
    InflightCounters([PaddedCounter() for _ in 1:max(n, 1)])

function Base.getindex(ic::InflightCounters)::Int
    total = 0
    for c in ic.counters
        total += @atomic :monotonic c.value
    end
    return total
end

mutable struct AsyncExecutor <: AbstractExecutor
    workers::Int
    queue_size::Int
    worker_tasks::Vector{Task}
    calls::RingBuffer{Any}
    replies::RingBuffer{Kernel.ReplyPayload}
    inflight::InflightCounters
    stopping::Threads.Atomic{Bool}
    wake_mgr::Ptr{Cvoid}
    wake_target::Culong
    wake_pending::Threads.Atomic{Bool}
    dev_world::Bool
end

@doc """
    AsyncExecutor — bounded worker pool with lock-free ring queues.

    Architecture:
    - Transport submits typed jobs (`<: Kernel.AbstractJob`) or closures via
      `submit!`; the worker pool dequeues them from a bounded SPMC ring.
    - `workers` tasks run jobs and push typed replies onto a bounded MPSC ring
      (`replies`); `_offer_reply!` is a true non-blocking offer, while workers
      wait for space so HTTP replies are never dropped.
    - The event loop drains replies in batches (`dispatch_replies!`) and sends
      them through the transport's connections.
    - `supervise_workers!` respawns dead workers on a timer.
    - `dev_world=true` (config) routes jobs through `Base.invokelatest` for
      Revise/hot-reload; production workers run in their spawn world age.

    The executor never interprets requests/responses; it only runs jobs and
    ships the replies they produce. Timeout policy is applied by the transport
    when it builds a job.
""" AsyncExecutor

function AsyncExecutor(workers::Int, queue_size::Int; dev_world::Bool=false)
    return AsyncExecutor(workers, queue_size, Task[],
        RingBuffer{Any}(queue_size),
        RingBuffer{Kernel.ReplyPayload}(queue_size),
        InflightCounters(workers), Threads.Atomic{Bool}(false),
        C_NULL, Culong(0), Threads.Atomic{Bool}(false), dev_world)
end

AsyncExecutor(workers::Integer; queue_size::Integer=1024, dev_world::Bool=false) =
    AsyncExecutor(Int(workers), Int(queue_size); dev_world=dev_world)

Base.show(io::IO, e::AsyncExecutor) =
    print(io, "AsyncExecutor(", e.workers, " workers, queue ", e.queue_size, ")")

# --- Lifecycle ---

function init_executor!(exec::AsyncExecutor)
    exec.calls = RingBuffer{Any}(exec.queue_size)
    exec.replies = RingBuffer{Kernel.ReplyPayload}(exec.queue_size)
    exec.inflight = InflightCounters(exec.workers)
    exec.stopping[] = false
    exec.wake_mgr = C_NULL
    exec.wake_target = Culong(0)
    exec.wake_pending[] = false
    empty!(exec.worker_tasks)
    return exec
end

function start!(exec::AsyncExecutor, app::AbstractServer)
    exec.dev_world = exec.dev_world || app.config.dev_world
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

function _spawn_worker(exec::AsyncExecutor, counter::PaddedCounter)
    if exec.dev_world
        return Threads.@spawn worker_loop(exec, counter, Val(true))
    else
        return Threads.@spawn worker_loop(exec, counter, Val(false))
    end
end

function spawn_workers!(exec::AsyncExecutor)
    empty!(exec.worker_tasks)
    for i in 1:exec.workers
        push!(exec.worker_tasks, _spawn_worker(exec, exec.inflight.counters[i]))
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
    _ring_close!(exec.calls)
    deadline = time() + timeout
    while time() < deadline
        all(istaskdone, exec.worker_tasks) && break
        # Consume replies so workers blocked on a full reply ring can finish.
        while _ring_try_take!(exec.replies) !== nothing
        end
        yield()
    end
    if !all(istaskdone, exec.worker_tasks)
        @log_warn "Executor stop: $(count(!istaskdone, exec.worker_tasks)) worker(s) still running after $(timeout)s; abandoning"
    end
    _ring_close!(exec.replies)
    empty!(exec.worker_tasks)
    return exec
end

haspending(exec::AsyncExecutor) =
    _ring_count(exec.calls) > 0 || _ring_count(exec.replies) > 0 || exec.inflight[] > 0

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

@inline function _enqueue_job!(exec::AsyncExecutor, job)::Bool
    _ring_try_put!(exec.calls, job) || return false
    _ring_wake_get!(exec.calls)
    return true
end

@inline submit!(exec::AsyncExecutor, job::F) where {F<:Function} =
    _enqueue_job!(exec, job)
@inline submit!(exec::AsyncExecutor, job::Kernel.AbstractJob) =
    _enqueue_job!(exec, job)

# --- Worker loop ---

@inline _invoke_job(j::F) where {F} = j()
@inline _run_job(job, ::Val{false}) = _invoke_job(job)
@inline _run_job(job, ::Val{true}) = Base.invokelatest(job)

function worker_loop(exec::AsyncExecutor, counter::PaddedCounter, dev::Val)
    calls = exec.calls
    replies = exec.replies
    while true
        job = _ring_take!(calls)
        job === nothing && break
        @atomic :monotonic counter.value += 1
        try
            # Production workers run jobs in their spawn world age (routing is
            # frozen before start!); `dev_world=true` restores invokelatest for
            # Revise/hot-reload. The Val keeps the dead branch out of prod.
            reply = _run_job(job, dev)
            reply === nothing && continue
            if !_ring_try_put!(replies, reply)
                replies.closed[] && continue
                # Full: wake the poll loop so it drains, then wait for space.
                _signal_wakeup!(exec)
                _ring_put!(replies, reply) || continue
            end
            _ring_wake_get!(replies)
            _signal_wakeup!(exec)
        catch e
            # A failing job must not kill the worker (and thus the pool).
            e isa InvalidStateException ||
                @log_error "Worker job error" e catch_backtrace()
        finally
            @atomic :monotonic counter.value -= 1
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
            exec.worker_tasks[i] = _spawn_worker(exec, exec.inflight.counters[i])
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
    empty!(app.runtime.requests)
    empty!(app.runtime.timed_order)
    app.runtime.timed_head = 1
    app.runtime.runaways[] = 0
    empty!(app.runtime.streams)
    empty!(app.runtime.ws_clients)
    empty!(app.runtime.ws_bcast)
    empty!(app.runtime.ws_pending)
    empty!(app.runtime.conns)
    empty!(app.runtime.conn_pool)
    empty!(app.runtime.scratch_done)
    empty!(app.runtime.scratch_stale)
    empty!(app.runtime.scratch_ws_ids)
    empty!(app.runtime.tx_buf)
    empty!(app.runtime.hdr_buf)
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
    server.runtime.requests[id] = RequestSlot(conn, req, deadline)
    push!(server.runtime.timed_order, (deadline, id))
    return nothing
end

@inline function _slot_active(requests::Dict{Int,RequestSlot}, id::Int)::Bool
    slot = get(requests, id, nothing)
    return slot !== nothing && !slot.runaway
end

function _next_deadline_ns(server::AbstractServer)::UInt64
    requests = server.runtime.requests
    isempty(requests) && return typemax(UInt64)
    order = server.runtime.timed_order
    head = server.runtime.timed_head
    n = length(order)
    while head <= n && !_slot_active(requests, order[head][2])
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
            if _slot_active(requests, e[2])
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
    isempty(server.runtime.requests) && return base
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
    Threads.atomic_add!(server.runtime.runaways, 1)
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
    requests = server.runtime.requests
    isempty(requests) && return false
    order = server.runtime.timed_order
    head = server.runtime.timed_head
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
    server.runtime.timed_head = head
    if head > n
        empty!(order)
        server.runtime.timed_head = 1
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

# Non-blocking offer: false when full or closed (callers drop frames).
@inline function _offer_reply!(exec::AsyncExecutor, reply::Kernel.ReplyPayload)::Bool
    _ring_try_put!(exec.replies, reply) || return false
    _ring_wake_get!(exec.replies)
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

@inline function _release_request_conn!(app::App, conn::MgConnection, id::Int)
    delete!(app.runtime.connections, id)
    st = get(app.runtime.conns, conn, nothing)
    st !== nothing && st.req_id == id && (st.req_id = 0)
    return nothing
end

# Drop a reply whose connection is gone (closed or timed out). Stream replies
# release the producer, ordered WS replies unblock the connection's FIFO.
@inline _drop_reply!(app::App, reply::Kernel.HTTPReply) = nothing
@inline _drop_reply!(app::App, reply::Kernel.WSMessageReply) = nothing
@inline _drop_reply!(app::App, reply::Kernel.StreamStart) = (close(reply.chan); nothing)
@inline function _drop_reply!(app::App, reply::Kernel.WSOrderedReply)
    _ws_finish_message!(app, reply.id)
    return nothing
end

@inline function _deliver_reply!(app::App, conn::MgConnection, reply::Kernel.HTTPReply)::Bool
    _send_http_response!(app, conn, reply.response, reply.rid, reply.close)
    reply.close && mgjl_conn_close_after_send(conn)
    _release_request_conn!(app, conn, reply.id)
    return true
end

function _deliver_reply!(app::App, conn::MgConnection, reply::Kernel.StreamStart)::Bool
    did_send = false
    try
        send_stream_start!(app, conn, reply)
        did_send = true
    catch e
        @log_error "Stream error" e catch_backtrace()
    end
    _release_request_conn!(app, conn, reply.id)
    return did_send
end

@inline function _deliver_reply!(app::App, conn::MgConnection, reply::Kernel.WSOrderedReply)::Bool
    sent = false
    if reply.reply !== nothing
        sent = _send_ws_message!(app, conn, reply.reply)
    end
    # Reply is on the wire before the next queued message is released.
    _ws_finish_message!(app, reply.id)
    return sent
end

@inline function _deliver_reply!(app::App, conn::MgConnection, reply::Kernel.WSMessageReply)::Bool
    return _send_ws_message!(app, conn, reply.message)
end

function _dispatch_replies!(exec::AsyncExecutor, app::App)::Bool
    did_send = false
    while true
        reply = _ring_try_take!(exec.replies)
        reply === nothing && break
        id = reply.id
        if app.config.request_timeout_ms > 0
            slot = pop!(app.runtime.requests, id, nothing)
            slot !== nothing && slot.runaway &&
                Threads.atomic_sub!(app.runtime.runaways, 1)
        end
        conn = get(app.runtime.connections, id, nothing)
        if conn === nothing
            # Connection gone (or request timed out): drop the late reply by
            # monotonic id and release any collection state it owned.
            _drop_reply!(app, reply)
            continue
        end
        _deliver_reply!(app, conn, reply) && (did_send = true)
    end
    return did_send
end

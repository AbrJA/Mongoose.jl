# --- Async worker pool and event-loop dispatch ---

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

@inline _is_async(::AsyncExecutor) = true
@inline _executor_workers(e::AsyncExecutor) = e.workers
@inline _executor_queue_size(e::AsyncExecutor) = e.queue_size
@inline _executor_inflight(e::AsyncExecutor) = e.inflight[]
@inline _executor_queue_depth(e::AsyncExecutor) = _ring_count(e.calls)
@inline _mode_label(e::AsyncExecutor) = "async($(e.workers) workers)"
@inline _set_dev_world!(e::AsyncExecutor) = (e.dev_world = true; nothing)
@inline _clear_wake_pending!(e::AsyncExecutor) =
    (Threads.atomic_xchg!(e.wake_pending, false); nothing)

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
    - `dev_world=true` (executor) routes jobs through `Base.invokelatest` for
      Revise/hot-reload; production workers run in their spawn world age.

    The executor never interprets requests/responses; it only runs jobs and
    ships the replies they produce. Timeout policy is applied by the transport
    when it builds a job.
""" AsyncExecutor

function AsyncExecutor(workers::Int, queue_size::Int; dev_world::Bool=false)
    workers >= 0 || throw(ServerError("workers must be >= 0"))
    (workers == 0 || queue_size > 0) ||
        throw(ServerError("queue_size must be > 0 when workers > 0"))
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
        _ring_drain!(exec.replies, identity)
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
    _reset_tracker!(app.runtime.timeouts)
    empty!(app.runtime.streams)
    _reset_ws!(app.runtime.ws)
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

function drain_poll!(app::App)
    mg_mgr_poll(app.runtime.manager.ptr, 10)
    _clear_wake_pending!(app.executor)
    did_send = dispatch_replies!(app)
    expire_timeouts!(app) && (did_send = true)
    did_send && mg_mgr_poll(app.runtime.manager.ptr, 0)
    # The event loop may already have exited during shutdown; drain streams
    # here too so `drain_server!` can actually finish them (poll-thread only).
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
function _send_ws_message!(app::App, conn::MgConnection, payload::WSMessage)::Bool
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

@inline function _handle_reply!(app::App, reply::Kernel.ReplyPayload)::Bool
    id = reply.id
    if app.config.request_timeout_ms > 0
        tracker = app.runtime.timeouts
        slot = pop!(tracker.requests, id, nothing)
        slot !== nothing && slot.runaway &&
            Threads.atomic_sub!(tracker.runaways, 1)
    end
    conn = get(app.runtime.connections, id, nothing)
    if conn === nothing
        # Connection gone (or request timed out): drop the late reply by
        # monotonic id and release any collection state it owned.
        _drop_reply!(app, reply)
        return false
    end
    return _deliver_reply!(app, conn, reply)
end

# Batch-drain the reply ring (wakes blocked producers once per batch).
function _ring_drain!(r::RingBuffer{Kernel.ReplyPayload}, app::App)::Bool
    did_send = false
    n = 0
    while true
        reply = _ring_try_get!(r)
        reply === nothing && break
        n += 1
        did_send = _handle_reply!(app, reply) || did_send
    end
    n > 0 && _ring_wake_put!(r)
    return did_send
end

function _dispatch_replies!(exec::AsyncExecutor, app::App)::Bool
    return _ring_drain!(exec.replies, app)
end

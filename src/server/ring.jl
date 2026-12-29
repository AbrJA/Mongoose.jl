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

# Low-level primitive: pops without waking blocked producers. Use
# `_ring_try_take!` (single pop) or `_ring_drain!` (batch) for consumption.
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
# producers once when at least one item was consumed. Returns the item count.
function _ring_drain!(r::RingBuffer{T}, f::F)::Int where {T,F}
    n = 0
    while true
        x = _ring_try_get!(r)
        x === nothing && break
        f(x)
        n += 1
    end
    n > 0 && _ring_wake_put!(r)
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


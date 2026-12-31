"""
    AbstractExecutor — controls where and how middleware + handlers run.

    The executor is the "where/how to run" half of the runtime. It owns the
    concurrency policy (inline vs worker pool), backpressure, and lifecycle of
    execution, so the transport and `App` never see `Channel`s or `Task`s.

    Job payloads are typed command structs (`<: AbstractJob`, callable
    functors) or closures producing the reply to deliver (or `nothing` to
    drop). The executor only runs them and ships replies; it never interprets
    `Request`/`Response`/`Intent`.

    Reference implementations:
    - `SyncExecutor` — runs each job inline on the calling thread.
    - `AsyncExecutor` (server layer) — bounded worker pool + reply queue.

    ## Contract

    - `submit!(executor, job) → Bool` — schedule/run a job and return whether
      it was accepted (inline executors always return `true`; queued executors
      return `false` when full/closed). The job's value is delivered through
      the executor's own channel/reply mechanism, not through `submit!`.
    - `start!(executor, app)` / `stop!(executor)` — lifecycle.
    - `haspending(executor)` — is work still in flight? (drain support)

    Missing methods fail loudly via fallback methods below.
"""
abstract type AbstractExecutor end


"""
    AbstractJob — a typed executor job (callable command object).

    Concrete jobs live in the transport layer and capture their server/request
    types as parameters, so the worker's dynamic dispatch at the queue boundary
    specializes the job call statically instead of going through `invokelatest`.
"""
abstract type AbstractJob end

# --- Reply payloads (the executor's reply-queue contract) ---

"""
    StreamStart — a prepared streamed reply.

    Holds the headers to send plus the bounded chunk channel whose producer
    task is already running. It is concrete (no producer type parameter), so a
    worker can prepare a `StreamResponse{P}` and ship it through the reply
    queue without erasing `P` at the poll-thread boundary.
"""
struct StreamStart
    id::Int
    chan::Channel{Union{Vector{UInt8},Nothing}}
    status::Int
    content_type::String
    headers::Headers
end

"""
    HTTPReply — buffered HTTP response plus transport metadata.

    Carries the request id (sanitized client string or internal sequence
    number, formatted directly into the header block) and whether the
    connection must close after sending (explicit response `Connection: close`
    or the echoed request close). Avoids copying the response header vector in
    async jobs just to append transport-owned headers.
"""
struct HTTPReply
    id::Int
    response::Response
    rid::Union{String,UInt64}
    close::Bool
end

"""Payloads that can travel through an executor's reply queue."""
const ReplyPayload = Union{HTTPReply,StreamStart,WSOrderedReply,WSMessageReply}

# --- Reference implementation: inline execution ---

"""
    SyncExecutor — runs every job inline on the calling thread.

    This is the transport-agnostic equivalent of `App()` sync mode.
"""
struct SyncExecutor <: AbstractExecutor end

submit!(::SyncExecutor, job::F) where {F<:Function} = (job(); true)
submit!(::SyncExecutor, job::AbstractJob) = (job(); true)
start!(::SyncExecutor, app) = nothing
stop!(::SyncExecutor) = nothing

"""
    FakeExecutor — deterministic, thread-free executor for tests.

    Mirrors the `AsyncExecutor` contract (queued `submit!`, `haspending`,
    `start!`/`stop!`) but never spawns workers: jobs are queued and only run
    when the test calls `drain!`, inline in submission order. This makes
    reply-order/backpressure tests deterministic — no threads, no sleeps.

    ```julia
    fe = FakeExecutor()
    submit!(fe, () -> "first")
    submit!(fe, () -> "second")
    @assert haspending(fe)
    @assert drain!(fe) == ["first", "second"]
    @assert !haspending(fe)
    ```
"""
mutable struct FakeExecutor <: AbstractExecutor
    jobs::Vector{Any}
    results::Vector{Any}
end
FakeExecutor() = FakeExecutor(Any[], Any[])

Base.show(io::IO, fe::FakeExecutor) = print(io, "FakeExecutor(", length(fe.jobs), " jobs)")

start!(fe::FakeExecutor, app) = fe
stop!(fe::FakeExecutor) = (empty!(fe.jobs); empty!(fe.results); fe)

haspending(fe::FakeExecutor) = !isempty(fe.jobs)

# Queued jobs are never run implicitly: submit! only enqueues (accepted=true).
submit!(fe::FakeExecutor, job) = (push!(fe.jobs, job); true)

"""
    drain!(fe::FakeExecutor) → Vector{Any}

Run every queued job inline in submission order, clearing the queue and
recording each result.
"""
function drain!(fe::FakeExecutor)
    ret = Any[]
    while !isempty(fe.jobs)
        job = popfirst!(fe.jobs)
        result = job()
        push!(fe.results, result)
        push!(ret, result)
    end
    return ret
end

# --- Contract-by-fallback methods ---

function submit!(executor::AbstractExecutor, job)
    throw(MethodError(submit!, (executor, job)))
end

function start!(executor::AbstractExecutor, app)
    throw(MethodError(start!, (executor, app)))
end

function stop!(executor::AbstractExecutor)
    throw(MethodError(stop!, (executor,)))
end

haspending(::AbstractExecutor) = false

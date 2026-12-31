# Typed jobs are defined before executor startup so workers spawned at a
# later world age can invoke them on Julia 1.10 LTS (closures defined after
# start! require dev_world=true / invokelatest).
import Mongoose: submit!, stop!, haspending, drain!

struct _SleepJob <: Mongoose.Kernel.AbstractJob end
(::_SleepJob)() = sleep(5.0)

struct _ReplyJob <: Mongoose.Kernel.AbstractJob
    id::Int
end
(j::_ReplyJob)() = Mongoose.Kernel.WSMessageReply(j.id, WSMessage("x"))

@testset "Executor contract" begin
    # SyncExecutor runs jobs inline and reports acceptance like every executor.
    s = SyncExecutor()
    ran = Ref(false)
    @test submit!(s, () -> (ran[] = true; 42)) === true
    @test ran[]
    @test haspending(s) == false

    # Missing capabilities fail loudly.
    struct _NoExec <: Mongoose.AbstractExecutor end
    @test_throws MethodError submit!(_NoExec(), () -> 1)
    @test_throws MethodError stop!(_NoExec())
end

@testset "FakeExecutor (deterministic)" begin
    fe = FakeExecutor()
    @test !haspending(fe)

    # submit! only enqueues (never runs) and reports acceptance like Async.
    @test submit!(fe, () -> "first") == true
    @test haspending(fe)

    # drain! executes inline in submission order and clears the queue.
    submit!(fe, () -> string("x", 2))
    @test drain!(fe) == Any["first", "x2"]
    @test !haspending(fe)
    @test fe.results == Any["first", "x2"]

    # Order/backpressure determinism: jobs run FIFO, results recorded.
    fe2 = FakeExecutor()
    order = String[]
    for i in 1:3
        submit!(fe2, () -> (push!(order, "job$i"); i))
    end
    @test drain!(fe2) == Any[1, 2, 3]
    @test order == ["job1", "job2", "job3"]

    # stop! clears queued work.
    fe3 = FakeExecutor()
    submit!(fe3, () -> 1)
    stop!(fe3)
    @test !haspending(fe3)

    # Typed jobs are accepted by the deterministic executor too.
    struct _FakeJob <: Mongoose.Kernel.AbstractJob end
    (::_FakeJob)() = 7
    fe4 = FakeExecutor()
    @test submit!(fe4, _FakeJob()) === true
    @test drain!(fe4) == Any[7]
end


@testset "AsyncExecutor stop! is bounded and drains replies" begin
    # A worker stuck in a never-returning job must not hang stop! forever.
    exec = AsyncExecutor(1, 4)
    start!(exec, nothing)
    submit!(exec, _SleepJob())
    sleep(0.1)                          # let the worker pick up the job
    t0 = time()
    @test_logs (:warn, r"still running") stop!(exec; timeout=0.2)
    @test time() - t0 < 3.0

    # A full reply queue (worker blocked in put!) must not deadlock the join.
    exec2 = AsyncExecutor(1, 1)
    start!(exec2, nothing)
    for i in 1:6
        submit!(exec2, _ReplyJob(i))
    end
    ok = timedwait(10.0; pollint=0.05) do
        stop!(exec2; timeout=2.0)
        true
    end
    @test ok == :ok
end

@testset "AsyncExecutor reply offer is non-blocking" begin
    exec = AsyncExecutor(1, 1)                      # no workers: fully deterministic
    reply = Mongoose.Kernel.WSMessageReply(1, WSMessage("x"))
    @test Mongoose._offer_reply!(exec, reply) === true
    @test Mongoose._offer_reply!(exec, reply) === false   # full → caller drops
    @test Mongoose._ring_try_take!(exec.replies) === reply
    @test Mongoose._offer_reply!(exec, reply) === true
end

@testset "worker supervisor respawns dead workers; submit! rejects when stopped" begin
    exec = AsyncExecutor(2, 4)
    Mongoose.init_executor!(exec)
    Mongoose.start!(exec, nothing)
    t1 = exec.worker_tasks[1]
    Base.schedule(t1, InterruptException(); error=true)
    wait_until(timeout=3.0) do
        istaskdone(t1)
    end
    Mongoose.supervise_workers!(exec)
    @test exec.worker_tasks[1] !== t1
    @test !istaskdone(exec.worker_tasks[1])
    Mongoose.stop!(exec)
    @test submit!(exec, () -> nothing) == false
end


@testset "RingBuffer bounds and FIFO (all capacities)" begin
    for cap in (1, 2, 3, 5, 8)
        r = Mongoose.RingBuffer{Int}(cap)
        @test Mongoose._ring_count(r) == 0
        for round in 1:3
            for i in 1:cap
                @test Mongoose._ring_try_put!(r, i) === true
            end
            @test Mongoose._ring_try_put!(r, 999) === false
            @test Mongoose._ring_count(r) == cap
            for i in 1:cap
                @test Mongoose._ring_try_get!(r) == i
            end
            @test Mongoose._ring_try_get!(r) === nothing
            @test Mongoose._ring_count(r) == 0
        end
        Mongoose._ring_close!(r)
        @test Mongoose._ring_try_put!(r, 1) === false
        @test Mongoose._ring_take!(r) === nothing
    end
end

@testset "AsyncExecutor dev_world runs newer-world jobs" begin
    exec = AsyncExecutor(1, 4; dev_world=true)
    start!(exec, nothing)
    @eval _mongoose_dev_world_probe() = 123
    submit!(exec, () -> Mongoose.Kernel.WSMessageReply(_mongoose_dev_world_probe(), WSMessage("d")))
    reply = Mongoose._ring_take!(exec.replies)
    @test reply.id == 123
    stop!(exec)
end


@testset "RingBuffer wakes a blocked producer on consume" begin
    r = Mongoose.RingBuffer{Int}(2)
    @test Mongoose._ring_try_put!(r, 1) && Mongoose._ring_try_put!(r, 2)
    t = Threads.@spawn Mongoose._ring_put!(r, 3)
    sleep(0.05)
    @test !istaskdone(t)
    @test Mongoose._ring_try_take!(r) == 1
    @test fetch(t) === true
    @test Mongoose._ring_try_take!(r) == 2
    @test Mongoose._ring_try_take!(r) == 3
    @test Mongoose._ring_try_take!(r) === nothing
    Mongoose._ring_close!(r)
end

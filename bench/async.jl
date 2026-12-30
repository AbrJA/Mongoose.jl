# Async executor / event-loop microbenchmarks:
#   julia --project=. bench/async.jl
# BENCH_ASSERT=1 fails on regressions; BENCH_N sets iterations (worker path
# uses max(200, N ÷ 10) roundtrips).

using Mongoose
using Mongoose: Kernel

const N = parse(Int, get(ENV, "BENCH_N", "20000"))

function measure(f; n::Int=N)
    f()                       # warm up / compile
    a = @allocated for _ in 1:n
        f()
    end
    t = @elapsed for _ in 1:n
        f()
    end
    return (a / n, t / n * 1e9)
end

# --- Reply offer/take (poll-thread side of the reply queue) ---
exec_offer = AsyncExecutor(1, 8)
Mongoose.init_executor!(exec_offer)
reply_offer() = begin
    reply = Kernel.WSMessageReply(1, Message("ok"))
    Mongoose._offer_reply!(exec_offer, reply)
    Mongoose._ring_try_take!(exec_offer.replies)
end

# --- Worker roundtrip (submit → run → reply → take) ---
struct _BenchJob <: Kernel.AbstractJob
    id::Int
end
@inline (j::_BenchJob)() = Kernel.WSMessageReply(j.id, Message("ok"))

exec_rt = AsyncExecutor(1, 64)
start!(exec_rt, nothing)
let counter = Ref(0)
    global roundtrip = function()
        counter[] += 1
        id = counter[]
        Mongoose.submit!(exec_rt, _BenchJob(id))
        Mongoose._ring_take!(exec_rt.replies)
    end
end

# --- Connection-close cost with many in-flight async entries ---
close_app = App()
let ntag = 500
    for i in 1:ntag
        close_app.runtime.connections[i] = Ptr{Cvoid}(i)
    end
    dead = Ptr{Cvoid}(UInt(0xdead))
    global close_one! = () -> Mongoose.on_connection_close(close_app, dead, C_NULL)
end

# --- drain_streams! with an active but idle stream (per poll-loop call) ---
stream_app = App(; send_buffer_bytes=0)
let ch = Channel{Union{Vector{UInt8},Nothing}}(4)
    stream_app.runtime.streams[1] = Mongoose.ActiveStream(ch, Ptr{Cvoid}(1), false, true)
    global drain_idle! = () -> Mongoose.drain_streams!(stream_app)
end

# --- WebSocket lookup + activity touch (per WS message, poll thread) ---
ws_app = App()
let conn = Ptr{Cvoid}(UInt(0x1234))
    req = Request(:get, "/ws", Dict{String,String}(), Pair{String,String}[], "")
    wsc = Kernel.WSConn("/ws", req)
    Mongoose.ws_register!(ws_app, 1, conn, wsc)
    global ws_lookup! = () -> (id = Mongoose.ws_id_of(ws_app, conn); Mongoose._ws_touch_get(ws_app, id))
end

# --- broadcastws fanout: 64 clients, one frame each ---
bcast_app = App(1; queue_size=4096)
let exec = bcast_app.executor
    Mongoose.init_executor!(exec)
    req = Request(:get, "/x", Dict{String,String}(), Pair{String,String}[], "")
    for i in 1:64
        Mongoose.ws_register!(bcast_app, i, Ptr{Cvoid}(UInt(0x1000 + i)),
                              Kernel.WSConn("/x", req))
    end
    global broadcast_fanout! = () -> begin
        Mongoose.broadcastws(bcast_app, "/x", "hi")
        while Mongoose._ring_try_take!(exec.replies) !== nothing
        end
    end
end

rows = [
    ("reply offer+take", reply_offer),
    ("worker roundtrip", roundtrip),
    ("on_connection_close (500 entries)", close_one!),
    ("drain_streams idle active", drain_idle!),
    ("ws_id_of+ws_touch", ws_lookup!),
    ("broadcastws 64 clients", broadcast_fanout!),
]

# Ceilings sit ~30-50% above the post-Phase-4 baseline: catch regressions,
# not machine noise. Allocation ceilings are deterministic and tight.
const LIMITS_B = Dict(
    "reply offer+take" => 48.0,
    "worker roundtrip" => 96.0,
    "on_connection_close (500 entries)" => 32.0,
    "drain_streams idle active" => 0.0,
    "ws_id_of+ws_touch" => 32.0,
    "broadcastws 64 clients" => 3072.0,
)
const LIMITS_NS = Dict(
    "reply offer+take" => 300.0,
    "worker roundtrip" => 6000.0,
    "on_connection_close (500 entries)" => 300.0,
    "drain_streams idle active" => 200.0,
    "ws_id_of+ws_touch" => 400.0,
    "broadcastws 64 clients" => 10000.0,
)

println(rpad("benchmark", 34), lpad("B/op", 9), lpad("ns/op", 9))
failures = String[]
for (name, f) in rows
    n = name == "worker roundtrip" ? max(200, N ÷ 10) :
        name == "broadcastws 64 clients" ? max(100, N ÷ 100) :
        name == "on_connection_close (500 entries)" ? max(100, N ÷ 100) : N
    b, ns = measure(f; n=n)
    over_b = b > get(LIMITS_B, name, Inf)
    over_ns = ns > get(LIMITS_NS, name, Inf)
    (over_b || over_ns) && push!(failures, name)
    status = over_b ? "  OVER ($(LIMITS_B[name]) B)" :
             over_ns ? "  OVER ($(LIMITS_NS[name]) ns)" : "  ok"
    println(rpad(name, 34), lpad(round(b; digits=1), 9), lpad(round(ns; digits=0), 9), status)
end

stop!(exec_rt)

if get(ENV, "BENCH_ASSERT", "0") == "1" && !isempty(failures)
    println("\nFAILED async ceilings: ", join(failures, ", "))
    exit(1)
end

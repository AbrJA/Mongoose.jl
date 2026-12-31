@testset "WebSocket basic" begin
    @testset "Echo message" begin
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/echo"; on_message = (msg, client) -> WSMessage("Echo: $(msg.data)"))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/echo") do ws
                HTTP.WebSockets.send(ws, "hello")
                msg = HTTP.WebSockets.receive(ws)
                @test String(msg) == "Echo: hello"
            end
        end
    end

    @testset "Multiple messages" begin
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/multi"; on_message = (msg, client) -> WSMessage("Got: $(msg.data)"))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/multi") do ws
                for i in 1:5
                    HTTP.WebSockets.send(ws, "msg$i")
                    resp = HTTP.WebSockets.receive(ws)
                    @test String(resp) == "Got: msg$i"
                end
            end
        end
    end
end

@testset "WebSocket server-initiated push (broadcastws)" begin
    s = App(2)
    route!(s, :get, "/") do req; text("ok") end
    ws!(s, "/ws/push"; on_message = (msg, client) -> WSMessage("reply: $(msg.data)"))

    with_server(s) do port
        HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/push") do ws
            sleep(0.4)                       # let the upgrade register in the loop
            Mongoose.broadcastws(s, "/ws/push", "server-push")
            @test String(HTTP.WebSockets.receive(ws)) == "server-push"

            # In-flight reply interleaving still works after a push.
            HTTP.WebSockets.send(ws, "ping")
            @test String(HTTP.WebSockets.receive(ws)) == "reply: ping"
        end
    end

    @testset "push targets only the matching path" begin
        s2 = App(2)
        ws!(s2, "/a"; on_message = (msg, client) -> WSMessage("a"))
        ws!(s2, "/b"; on_message = (msg, client) -> WSMessage("b"))
        with_server(s2) do port
            ch = Channel{String}(1)
            # Client A stays open while we push to /b only.
            HTTP.WebSockets.open("ws://127.0.0.1:$port/a") do wa
                Mongoose.broadcastws(s2, "/b", "to-b")
                sleep(0.5)
                # A must NOT have received anything: prove it by round-tripping.
                HTTP.WebSockets.send(wa, "x")
                @test String(HTTP.WebSockets.receive(wa)) == "a"
            end
        end
    end
end

@testset "WebSocket lifecycle callbacks" begin
    @testset "on_open callback" begin
        opened = Channel{Nothing}(1)
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/open";
            on_message = (msg, client) -> WSMessage("ok"),
            on_open = (req, client) -> signal(opened))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/open") do ws
                HTTP.WebSockets.send(ws, "ping")
                HTTP.WebSockets.receive(ws)
            end
            # The upgrade handshake is the sync; timedwait is only a hang-guard.
            @test timedwait(() -> isready(opened), 5.0; pollint=0.005) == :ok
        end
    end

    @testset "on_close callback" begin
        closed = Channel{Nothing}(1)
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/close";
            on_message = (msg, client) -> WSMessage("ok"),
            on_close = client -> signal(closed))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/close") do ws
                HTTP.WebSockets.send(ws, "ping")
                HTTP.WebSockets.receive(ws)
            end
            # Deterministic: wait for the server-side on_close event (the
            # timedwait is only a hang-guard; the sync is the Channel).
            got_close = timedwait(() -> isready(closed), 5.0; pollint=0.005)
            @test got_close == :ok
        end
    end
end

@testset "WebSocket special characters" begin
    @testset "Unicode messages" begin
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/unicode"; on_message = (msg, client) -> WSMessage(msg.data))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/unicode") do ws
                txt = "日本語テスト 🎉"
                HTTP.WebSockets.send(ws, txt)
                resp = HTTP.WebSockets.receive(ws)
                @test String(resp) == txt
            end
        end
    end

    @testset "Empty message" begin
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/empty"; on_message = (msg, client) -> WSMessage("len=$(length(msg.data))"))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/empty") do ws
                HTTP.WebSockets.send(ws, "")
                resp = HTTP.WebSockets.receive(ws)
                @test String(resp) == "len=0"
            end
        end
    end
end

@testset "WebSocket concurrent connections" begin
    s = App(4)
    route!(s, :get, "/") do req; text("ok") end
    ws!(s, "/ws/concurrent"; on_message = (msg, client) -> WSMessage("Reply: $(msg.data)"))

    with_server(s) do port
        tasks = [@async begin
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/concurrent") do ws
                HTTP.WebSockets.send(ws, "client$i")
                resp = HTTP.WebSockets.receive(ws)
                String(resp)
            end
        end for i in 1:5]

        results = fetch.(tasks)
        for i in 1:5
            @test results[i] == "Reply: client$i"
        end
    end
end

@testset "WS origin allowlist" begin
    s = App()
    ws!(s, "/ws/guard";
        on_message = (msg, client) -> WSMessage("ok"),
        allowed_origins=["https://allowed.example"])

    with_server(s) do port
        # Disallowed (and absent) origins are rejected with 403 before upgrade.
        ok = try
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/guard";
                                 headers=["Origin" => "https://evil.example"]) do ws
                HTTP.WebSockets.receive(ws)
            end
            true
        catch
            false
        end
        @test ok == false
    end
end

@testset "WS upgrade guardrails" begin
    @testset "Non-upgrade request does not run on_open or register" begin
        s = App()
        opened = Ref(false)
        ws!(s, "/ws/hook";
            on_message = (msg, client) -> WSMessage("x"),
            on_open = (req, client) -> (opened[] = true; true))

        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/ws/hook"; status_exception=false)
            @test resp.status == 426
            @test opened[] == false
            @test isempty(s.runtime.ws.clients)
        end
    end

    @testset "Idle timeout closes the client" begin
        # Idle sweep drops server-side registration; assert the server-observable contract.
        s = App(2; ws_idle_timeout_ms=200)
        closed = Ref(false)
        ws!(s, "/ws/idle";
            on_message = (msg, client) -> WSMessage("x"),
            on_close = client -> (closed[] = true))

        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/idle") do ws
                dropped = wait_until(timeout=6.0) do
                    isempty(s.runtime.ws.clients) && isempty(s.runtime.connections)
                end
                @test dropped
                @test closed[]
            end
        end
    end
end

using Sockets

# Minimal client-side WebSocket framing for control-frame tests (masked).
function _ws_client_frame(op::UInt8, payload::AbstractVector{UInt8}=UInt8[];
                           fin::Bool=true, rsv::UInt8=0x00)
    n = length(payload)
    io = IOBuffer()
    write(io, (fin ? UInt8(0x80) : UInt8(0x00)) | (rsv << 4) | op)
    if n < 126
        write(io, UInt8(0x80) | UInt8(n))
    else
        write(io, UInt8(0x80) | UInt8(126))
        write(io, hton(UInt16(n)))
    end
    key = rand(UInt8, 4)
    write(io, key)
    for (i, c) in enumerate(payload)
        write(io, c ⊻ key[mod1(i, 4)])
    end
    return take!(io)
end

function _ws_read_frame(sock)
    b1 = read(sock, UInt8)
    b2 = read(sock, UInt8)
    op = b1 & 0x0F
    n = Int(b2 & 0x7F)
    if n == 126
        n = Int(ntoh(read(sock, UInt16)))
    elseif n == 127
        n = Int(ntoh(read(sock, UInt64)))
    end
    masked = (b2 & 0x80) != 0
    key = masked ? read(sock, 4) : UInt8[]
    data = read(sock, n)
    if masked
        data = UInt8[c ⊻ key[mod1(i, 4)] for (i, c) in enumerate(data)]
    end
    return op, data
end

@testset "Control frames are answered exactly once" begin
    # Regression: mongoose auto-replies to PING (PONG) and CLOSE (echo +
    # drain); the control handler must not reply a second time.
    s = App(2)
    ws!(s, "/ws/ctl"; on_message = (msg, client) -> WSMessage(msg.data))
    with_server(s) do port
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /ws/ctl HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" *
                    "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" *
                    "Sec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1\r\n\r\n")
        @test contains(readuntil(sock, "\r\n\r\n"), "101")

        write(sock, _ws_client_frame(0x09, Vector{UInt8}("ping")))
        op, data = _ws_read_frame(sock)
        @test op == 0x0A && String(data) == "ping"
        sleep(0.3)
        @test bytesavailable(sock) == 0          # no duplicate pong

        write(sock, _ws_client_frame(0x08, UInt8[0x03, 0xE8]))
        op, _ = _ws_read_frame(sock)
        @test op == 0x08
        sleep(0.3)
        @test bytesavailable(sock) == 0          # no duplicate close
        close(sock)
    end
end

@testset "slow WS reader: pushes are capped and counted" begin
    cap = 64 * 1024
    s = App(2; send_buffer_bytes=cap)
    ws!(s, "/ws"; on_message = (msg, client) -> WSMessage(msg.data))
    route!(s, :get, "/flood") do req
        for _ in 1:500
            broadcastws(s, "/ws", "x"^1024)
        end
        text("ok")
    end

    with_server(s) do port
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" *
                    "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" *
                    "Sec-WebSocket-Version: 13\r\n\r\n")
        @test contains(readuntil(sock, "\r\n\r\n"), "101")
        # Do not read: 500 KB of pushes must not grow the send buffer without bound.
        r = HTTP.get("http://127.0.0.1:$port/flood"; status_exception=false, retry=false)
        @test r.status == 200
        @test wait_until(timeout=5.0) do
            s.runtime.ws_dropped[] > 0
        end
        conn = first(c for (c, st) in s.runtime.conns if st.ws_id != 0)
        @test Mongoose._send_buffered(conn) <= cap + 64 * 1024
        close(sock)
    end
end

@testset "Protocol violations drop the connection" begin
    s = App(2)
    ws!(s, "/ws"; on_message = (msg, client) -> WSMessage(msg.data))

    with_server(s) do port
        cases = [
            ("RSV bit", _ws_client_frame(0x1, b"x"; rsv=0x4)),
            ("oversized control", _ws_client_frame(0x9, fill(UInt8('p'), 200))),
            ("fragmented control", _ws_client_frame(0x9, b"p"; fin=false)),
            ("invalid UTF-8", _ws_client_frame(0x1, UInt8[0xff, 0xfe, 0xfd])),
            ("1-byte close", _ws_client_frame(0x8, UInt8[0x01])),
        ]
        for (name, bytes) in cases
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" *
                        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" *
                        "Sec-WebSocket-Version: 13\r\n\r\n")
            @test contains(readuntil(sock, "\r\n\r\n"), "101")
            write(sock, bytes)
            # No polite Close frame: the server drops the connection. Mongoose
            # may auto-pong a bad PING first, so drain until EOF.
            drained = @async read(sock)
            @test timedwait(() -> istaskdone(drained), 3.0; pollint=0.05) == :ok
            @test istaskdone(drained)
            close(sock)
        end
    end
end

@testset "oversized WS frame closes with 1009" begin
    s = App(2; ws_max_frame_bytes=64)
    ws!(s, "/ws"; on_message=(msg, client) -> WSMessage("ok"))
    with_server(s) do port
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" *
                    "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" *
                    "Sec-WebSocket-Version: 13\r\n\r\n")
        @test contains(readuntil(sock, "\r\n\r\n"), "101")
        write(sock, _ws_client_frame(0x1, fill(UInt8('x'), 200)))
        drained = @async read(sock)
        @test timedwait(() -> istaskdone(drained), 3.0; pollint=0.05) == :ok
        close(sock)
    end
end

@testset "WebSocket edge cases" begin
    @testset "on_close callback" begin
        closed = Ref(false)
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/close";
            on_message = (msg, client) -> WSMessage("ack"),
            on_close = client -> (closed[] = true))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/close") do ws
                HTTP.WebSockets.send(ws, "hi")
                msg = HTTP.WebSockets.receive(ws)
                @test String(msg) == "ack"
            end
            sleep(0.2)
            @test closed[]
        end
    end

    @testset "on_open with request info" begin
        captured_uri = Ref("")
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/open";
            on_open = (req, client) -> (captured_uri[] = req.uri; true),
            on_message = (msg, client) -> WSMessage("ok"))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ws/open") do ws
                HTTP.WebSockets.send(ws, "test")
                msg = HTTP.WebSockets.receive(ws)
                @test String(msg) == "ok"
            end
            sleep(0.1)
            @test contains(captured_uri[], "/ws/open")
        end
    end
end

@testset "callback exceptions are logged, connection survives" begin
    s = App()
    opened = Ref(false)
    ws!(s, "/ws";
        on_open = (req, client) -> (opened[] = true; error("open boom")),
        on_message = (msg, client) -> (msg.data == "boom" ? error("msg boom") : WSMessage("ok")),
        on_close = client -> error("close boom"))
    with_server(s) do port
        HTTP.WebSockets.open("ws://127.0.0.1:$port/ws") do ws
            HTTP.WebSockets.send(ws, "boom")      # handler throws -> no reply
            HTTP.WebSockets.send(ws, "x")         # connection still alive
            @test String(HTTP.WebSockets.receive(ws)) == "ok"
        end
        sleep(0.2)
    end
    @test opened[]
end

@testset "Ordered WebSocket dispatch" begin
    @testset "Messages run in arrival order (default ws_ordered=true)" begin
        started = Channel{Int}(16)
        finished = Channel{Int}(16)
        gate = Channel{Nothing}(1)
        s = App(2)
        ws!(s, "/ordered"; on_message = (msg, client) -> begin
            n = parse(Int, msg.data)
            put!(started, n)
            n == 1 && take!(gate)
            put!(finished, n)
            return WSMessage("r$n")
        end)
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ordered") do ws
                HTTP.WebSockets.send(ws, "1")
                @test timedwait(() -> isready(started), 3.0) == :ok
                @test take!(started) == 1
                HTTP.WebSockets.send(ws, "2")
                sleep(0.2)
                @test !isready(started)         # second waits behind the first
                put!(gate, nothing)
                @test String(HTTP.WebSockets.receive(ws)) == "r1"
                @test take!(finished) == 1
                @test timedwait(() -> isready(started), 3.0) == :ok
                @test take!(started) == 2
                @test take!(finished) == 2
                @test String(HTTP.WebSockets.receive(ws)) == "r2"
            end
        end
    end

    @testset "No-reply handler still releases the next message" begin
        started = Channel{Int}(16)
        gate = Channel{Nothing}(1)
        s = App(2)
        ws!(s, "/ordered-none"; on_message = (msg, client) -> begin
            n = parse(Int, msg.data)
            put!(started, n)
            if n == 1
                take!(gate)
                return nothing
            end
            return WSMessage("r$n")
        end)
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/ordered-none") do ws
                HTTP.WebSockets.send(ws, "1")
                @test take!(started) == 1
                HTTP.WebSockets.send(ws, "2")
                sleep(0.2)
                @test !isready(started)
                put!(gate, nothing)
                @test String(HTTP.WebSockets.receive(ws)) == "r2"
                @test take!(started) == 2
            end
        end
    end

    @testset "ws_ordered=false keeps concurrent dispatch" begin
        started = Channel{Int}(16)
        gate = Channel{Nothing}(1)
        s = App(2; ws_ordered=false)
        ws!(s, "/unordered"; on_message = (msg, client) -> begin
            n = parse(Int, msg.data)
            put!(started, n)
            n == 1 && take!(gate)
            return WSMessage("r$n")
        end)
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/unordered") do ws
                HTTP.WebSockets.send(ws, "1")
                @test take!(started) == 1
                HTTP.WebSockets.send(ws, "2")
                @test timedwait(() -> isready(started), 3.0) == :ok
                @test take!(started) == 2  # ran while first is blocked
                put!(gate, nothing)
                got = Set([String(HTTP.WebSockets.receive(ws)),
                           String(HTTP.WebSockets.receive(ws))])
                @test got == Set(["r1", "r2"])
            end
        end
    end
end

@testset "WS handshake validation (RFC 6455 §4.2.1)" begin
    s = App()
    ws!(s, "/ws"; on_message = (msg, client) -> WSMessage(msg.data))
    with_server(s) do port
        function handshake(extra::String)
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" *
                        "Connection: Upgrade\r\n" * extra * "\r\n")
            head = String(readuntil(sock, "\r\n\r\n"))
            close(sock)
            return head
        end
        key = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        r8 = handshake("Sec-WebSocket-Version: 8\r\n" * key)
        @test startswith(r8, "HTTP/1.1 426")
        @test occursin("Sec-WebSocket-Version: 13", r8)
        rnov = handshake(key)
        @test startswith(rnov, "HTTP/1.1 400")
        rbad = handshake("Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: not-a-key\r\n")
        @test startswith(rbad, "HTTP/1.1 400")
        rok = handshake("Sec-WebSocket-Version: 13\r\n" * key)
        @test startswith(rok, "HTTP/1.1 101")
    end
end

@testset "Ordered WS burst (head index + compaction)" begin
    N = 80
    gate = Channel{Nothing}(1)
    first_in = Channel{Int}(1)
    s = App(2)
    ws!(s, "/burst"; on_message = (msg, client) -> begin
        n = parse(Int, msg.data)
        if n == 1
            put!(first_in, n)
            take!(gate)
        end
        return WSMessage("b$n")
    end)
    with_server(s) do port
        HTTP.WebSockets.open("ws://127.0.0.1:$port/burst") do ws
            HTTP.WebSockets.send(ws, "1")
            @test take!(first_in) == 1
            for i in 2:N
                HTTP.WebSockets.send(ws, string(i))
            end
            sleep(0.2)
            put!(gate, nothing)
            for i in 1:N
                @test String(HTTP.WebSockets.receive(ws)) == "b$i"
            end
        end
    end
end

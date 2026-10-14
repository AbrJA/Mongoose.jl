@testset "WebSocket edge cases" begin
    @testset "on_close callback" begin
        closed = Ref(false)
        s = App(2)
        route!(s, :get, "/") do req; text("ok") end
        ws!(s, "/ws/close";
            on_message = (msg, client) -> Message("ack"),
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
            on_message = (msg, client) -> Message("ok"))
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
        on_message = (msg, client) -> (msg.data == "boom" ? error("msg boom") : Message("ok")),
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

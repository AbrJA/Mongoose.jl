# Parametric WS routes: typed captures arrive as client.params on both routers;
# a failed parse is "no WS match" and falls through to HTTP (404).

using Sockets

@testset "Parametric WS routes" begin
    @testset "dynamic Router: typed params in all callbacks" begin
        s = App()
        opened = Channel{Any}(1)
        closed = Ref{Any}(nothing)
        ws!(s, "/rooms/:id::Int";
            on_open = (req, client) -> (put!(opened, client.params); true),
            on_message = (msg, client) -> WSMessage("room=$(client.params.id):$(msg.data)"),
            on_close = client -> (closed[] = client.params))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/rooms/42") do ws
                HTTP.WebSockets.send(ws, "hi")
                @test String(HTTP.WebSockets.receive(ws)) == "room=42:hi"
            end
            wait_until(timeout=5.0) do
                closed[] !== nothing
            end
        end
        params = take!(opened)
        @test params.id == 42
        @test params.id isa Int
        @test closed[].id == 42
    end

    @testset "dynamic Router: string + wildcard captures" begin
        s = App()
        ws!(s, "/u/:name"; on_message=(msg, client) -> WSMessage("hi $(client.params.name)"))
        ws!(s, "/files/*rest"; on_message=(msg, client) -> WSMessage("file $(client.params.rest)"))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/u/ada") do ws
                HTTP.WebSockets.send(ws, "x")
                @test String(HTTP.WebSockets.receive(ws)) == "hi ada"
            end
            HTTP.WebSockets.open("ws://127.0.0.1:$port/files/a/b/c") do ws
                HTTP.WebSockets.send(ws, "x")
                @test String(HTTP.WebSockets.receive(ws)) == "file a/b/c"
            end
        end
    end

    @testset "StaticRouter: typed params via @routes" begin
        closed = Channel{Any}(1)
        router = @routes begin
            ws("/rooms/:id::Int", (msg, client) -> WSMessage("static room=$(client.params.id)");
               on_open = (req, client) -> true,
               on_close = client -> put!(closed, client.params))
            ws("/files/*rest", (msg, client) -> WSMessage("static file $(client.params.rest)"))
        end
        app = App(router=router)
        with_server(app) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/rooms/7") do ws
                HTTP.WebSockets.send(ws, "x")
                @test String(HTTP.WebSockets.receive(ws)) == "static room=7"
                HTTP.WebSockets.send(ws, "y")
                @test String(HTTP.WebSockets.receive(ws)) == "static room=7"
            end
            @test take!(closed).id == 7
            HTTP.WebSockets.open("ws://127.0.0.1:$port/files/a/b/c") do ws
                HTTP.WebSockets.send(ws, "x")
                @test String(HTTP.WebSockets.receive(ws)) == "static file a/b/c"
            end
        end
    end

    @testset "unparseable capture falls through to HTTP (404)" begin
        s = App()
        ws!(s, "/rooms/:id::Int"; on_message=(msg, client) -> WSMessage("n"))
        with_server(s) do port
            r = HTTP.get("http://127.0.0.1:$port/rooms/abc"; status_exception=false)
            @test r.status == 404
        end
    end

    @testset "exact routes win over patterns" begin
        s = App()
        ws!(s, "/rooms/:id::Int"; on_message=(msg, client) -> WSMessage("param"))
        ws!(s, "/rooms/new"; on_message=(msg, client) -> WSMessage("exact"))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/rooms/new") do ws
                HTTP.WebSockets.send(ws, "x")
                @test String(HTTP.WebSockets.receive(ws)) == "exact"
            end
        end
    end

    @testset "broadcastws to a concrete parametric uri" begin
        s = App(2)
        ws!(s, "/rooms/:id::Int"; on_message=(msg, client) -> WSMessage("ack"))
        with_server(s) do port
            HTTP.WebSockets.open("ws://127.0.0.1:$port/rooms/5") do ws
                sleep(0.4)
                broadcastws(s, "/rooms/5", "push")
                @test String(HTTP.WebSockets.receive(ws)) == "push"
            end
        end
    end
end

@testset "param edge cases" begin
    s = App()
    ws!(s, "/rooms/:id::Int"; on_message=(msg, client) -> WSMessage("room=$(client.params.id)"))
    ws!(s, "/u/:name"; on_message=(msg, client) -> WSMessage("hi $(client.params.name)"))
    ws!(s, "/files/*rest"; on_message=(msg, client) -> WSMessage("file[$(client.params.rest)]"))
    ws!(s, "/pair/:a/:b"; on_message=(msg, client) -> WSMessage("$(client.params.a)-$(client.params.b)"))
    ws!(s, "/n/:v::Float64"; on_message=(msg, client) -> WSMessage("v=$(client.params.v)"))
    ws!(s, "/b/:v::Bool"; on_message=(msg, client) -> WSMessage("b=$(client.params.v)"))
    with_server(s) do port
        # Query strings are stripped before matching.
        HTTP.WebSockets.open("ws://127.0.0.1:$port/rooms/7?x=1") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "room=7"
        end
        # Percent-encoded and unicode captures are decoded.
        HTTP.WebSockets.open("ws://127.0.0.1:$port/u/a%20b") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "hi a b"
        end
        HTTP.WebSockets.open("ws://127.0.0.1:$port/u/h%C3%A9llo") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "hi héllo"
        end
        # A wildcard matches an empty remainder.
        HTTP.WebSockets.open("ws://127.0.0.1:$port/files/") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "file[]"
        end
        HTTP.WebSockets.open("ws://127.0.0.1:$port/pair/a/b") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "a-b"
        end
        HTTP.WebSockets.open("ws://127.0.0.1:$port/n/1.5") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "v=1.5"
        end
        HTTP.WebSockets.open("ws://127.0.0.1:$port/b/true") do ws
            HTTP.WebSockets.send(ws, "x")
            @test String(HTTP.WebSockets.receive(ws)) == "b=true"
        end
    end
end

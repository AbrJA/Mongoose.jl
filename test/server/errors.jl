@testset "Custom error responses" begin
    app = App()
    route!(app, :get, "/") do req; text("ok") end
    app = trap(app, 404, Response(404, Pair{String,String}[], "Custom Not Found"))

    with_server(app) do port
        resp = HTTP.get("http://127.0.0.1:$port/nonexistent"; status_exception=false)
        @test resp.status == 404
        @test contains(String(resp.body), "Not Found")
    end
end

@testset "trap validation" begin
    app = App()
    ok = Response(200, Pair{String,String}[], "ok")
    @test_throws ServerError trap(app, 99, ok)
    @test_throws ServerError trap(app, 600, ok)
end

@testset "Response status code validation" begin
    @test Response(100, Pair{String,String}[], "").status == 100
    @test Response(599, Pair{String,String}[], "").status == 599
    for bad in (-1, 0, 99, 600, 1000)
        @test_throws ArgumentError Response(bad, Pair{String,String}[], "x")
        @test_throws ArgumentError Response(bad, "x")
        @test_throws ArgumentError Response(Plain, "x"; status=bad)
    end
end


@testset "exception handlers are tried in registration order" begin
    s = App()
    s = trap(s, KeyError) do req, e
        text("key"; status=400)
    end
    s = trap(s, ArgumentError) do req, e
        text("arg"; status=400)
    end
    route!(s, :get, "/k") do req; throw(KeyError(:x)) end
    route!(s, :get, "/a") do req; throw(ArgumentError("x")) end
    with_server(s) do port
        @test String(HTTP.get("http://127.0.0.1:$port/k"; status_exception=false).body) == "key"
        @test String(HTTP.get("http://127.0.0.1:$port/a"; status_exception=false).body) == "arg"
    end
end

@testset "a non-Response dynamic error page falls back to the default" begin
    app = App()
    app = trap(app, 418) do req
        "not a response"
    end
    route!(app, :get, "/teapot") do req; Response(418, "") end
    with_server(app) do port
        r = HTTP.get("http://127.0.0.1:$port/teapot"; status_exception=false)
        @test r.status == 418
        @test occursin("Teapot", String(r.body))
    end
end

import Mongoose: process

@testset "Route groups via mount!" begin
    @testset "Basic route group" begin
        s = App()
        grp = group("/api/v1")
        route!(grp, :get, "/users") do req; text("users") end
        route!(grp, :post, "/users") do req; Response(201, "created") end
        route!(grp, :get, "/health") do req; text("ok") end
        mount!(s, grp)

        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/api/v1/users"; status_exception=false)
            @test resp.status == 200
            @test String(resp.body) == "users"

            resp = HTTP.post("http://127.0.0.1:$port/api/v1/users"; status_exception=false, body="")
            @test resp.status == 201

            resp = HTTP.get("http://127.0.0.1:$port/api/v1/health"; status_exception=false)
            @test String(resp.body) == "ok"
        end
    end
end

@testset "Route groups" begin
    @testset "Basic group via mount!" begin
        app = App()
        grp = group("/api/v1")
        route!(grp, :get, "/users") do req; text("users list") end
        route!(grp, :get, "/items") do req; text("items list") end
        @test mount!(app, grp) === app

        with_server(app) do port
            resp = HTTP.get("http://127.0.0.1:$port/api/v1/users"; status_exception=false)
            @test resp.status == 200
            @test String(resp.body) == "users list"

            resp2 = HTTP.get("http://127.0.0.1:$port/api/v1/items"; status_exception=false)
            @test resp2.status == 200
            @test String(resp2.body) == "items list"
        end
    end

    @testset "group middleware= input forms" begin
        for mws in (cors(), (cors(),), [cors()])
            app = App()
            grp = group("/api"; middleware=mws) do g
                route!(g, :get, "/x", req -> text("x"))
            end
            @test mount!(app, grp) === app
            resp = Mongoose.FakeTransport(app)(:get, "/api/x"; headers=["Origin" => "https://a.test"])
            @test get(resp.headers, "access-control-allow-origin", nothing) == "*"
        end
    end
end


@testset "nested groups inherit prefix + middleware" begin
    api = group("/api") do g
        group!(g, "/v1"; middleware=[cors()]) do inner
            route!(inner, :get, "/items", req -> text("items"))
        end
    end
    app = App()
    mount!(app, api)
    @test Mongoose.hasroute(app, "/api/v1/items")
    res = process(app.context,
                  Request(:get, "/api/v1/items", Dict{String,String}(), Pair{String,String}[], ""))
    @test res.status == 200
    @test String(res.body) == "items"
end

import Mongoose: AbstractRouter

@testset "Pluggable router (AbstractRouter protocol)" begin
    r = DictRouter()
    @test r isa AbstractRouter

    app = App(router=r)
    @test app isa App{DictRouter}
    route!(app, :get, "/custom") do req; text("custom router") end

    with_server(app) do port
        resp = HTTP.get("http://127.0.0.1:$port/custom"; status_exception=false)
        @test resp.status == 200
        @test String(resp.body) == "custom router"

        resp404 = HTTP.get("http://127.0.0.1:$port/unknown"; status_exception=false)
        @test resp404.status == 404
    end

    # The default Router still dispatches through the same seam.
    app_default = App()
    route!(app_default, :get, "/default") do req; text("default router") end
    with_server(app_default) do port
        resp = HTTP.get("http://127.0.0.1:$port/default"; status_exception=false)
        @test resp.status == 200
    end
end

# Minimal router implementing only `getwsendpoint`: exercises the `matchws`
# protocol default (exact endpoint + empty params) and the `_method_bit` guard.
struct _WSDefaultRouter <: AbstractRouter end
Mongoose.Kernel.getwsendpoint(::_WSDefaultRouter, uri::AbstractString) =
    uri == "/ws" ? Mongoose.Kernel.WSEndpoint(on_message=(m, c) -> nothing) : nothing

@testset "matchws protocol default" begin
    r = _WSDefaultRouter()
    matched = Mongoose.Kernel.matchws(r, "/ws")
    @test matched !== nothing
    ep, params = matched
    @test ep isa Mongoose.Kernel.WSEndpoint
    @test params === NamedTuple()
    @test Mongoose.Kernel.matchws(r, "/missing") === nothing
end

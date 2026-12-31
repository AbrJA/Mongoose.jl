import Mongoose: PipelineContext, process

@testset "Metrics middleware" begin
    @testset "Exposes /metrics endpoint" begin
        s = App()
        route!(s, :get, "/") do req; text("ok") end
        s = use(s, metrics())

        with_server(s) do port
            for _ in 1:3
                HTTP.get("http://127.0.0.1:$port/"; status_exception=false)
            end
            resp = HTTP.get("http://127.0.0.1:$port/metrics"; status_exception=false)
            @test resp.status == 200
            body = String(resp.body)
            @test contains(body, "http_requests_total")
            @test contains(body, "http_request_duration_seconds")
            # Server-state gauges are present once `attach!` captured the server.
            @test contains(body, "mongoose_connections")
            @test contains(body, "mongoose_ws_clients")
            @test contains(body, "mongoose_executor_queue_depth")
            @test occursin(r"mongoose_connections \d+", body)
        end
    end

    @testset "Custom metrics path" begin
        s = App()
        route!(s, :get, "/") do req; text("ok") end
        s = use(s, metrics(path="/stats"))

        with_server(s) do port
            HTTP.get("http://127.0.0.1:$port/"; status_exception=false)
            resp = HTTP.get("http://127.0.0.1:$port/stats"; status_exception=false)
            @test resp.status == 200
            @test contains(String(resp.body), "http_requests_total")
        end
    end
end


@testset "Metrics count streaming responses" begin
    app = App()
    route!(app, :get, "/events") do req
        sse(req) do writer
            emit(writer; data="one")
        end
    end
    app = use(app, metrics())

    with_server(app) do port
        HTTP.get("http://127.0.0.1:$port/events"; status_exception=false)
        body = String(HTTP.get("http://127.0.0.1:$port/metrics"; status_exception=false).body)
        # The streamed SSE response is counted as a GET_200.
        @test occursin("http_requests_total{method=\"GET\",status=\"200\"} 1", body)
    end
end

@testset "Exceptions are counted (500 and HTTPError status)" begin
    s = App()
    route!(s, :get, "/boom") do req; error("boom") end
    route!(s, :get, "/teapot") do req; throw(ImATeapotError("short and stout")) end
    s = use(s, metrics())

    with_server(s) do port
        base = "http://127.0.0.1:$port"
        HTTP.get("$base/boom"; status_exception=false, retry=false)
        HTTP.get("$base/teapot"; status_exception=false, retry=false)
        body = String(HTTP.get("$base/metrics"; status_exception=false, retry=false).body)
        @test contains(body, "http_requests_total{method=\"GET\",status=\"500\"} 1")
        @test contains(body, "http_requests_total{method=\"GET\",status=\"418\"} 1")
    end
end

@testset "WS drop gauge is exposed" begin
    s = App()
    route!(s, :get, "/") do req; text("ok") end
    s = use(s, metrics())
    with_server(s) do port
        body = String(HTTP.get("http://127.0.0.1:$port/metrics"; retry=false).body)
        @test contains(body, "mongoose_ws_frames_dropped 0")
    end
end

@testset "counters for every method + +Inf histogram bucket" begin
    mw = metrics()
    ctx = PipelineContext(Router(); middlewares=(mw,))
    for m in (:post, :put, :delete, :patch, :options, :head, :brew)
        process(ctx, Request(m, "/x", Dict{String,String}(), Pair{String,String}[], ""))
    end
    resp = process(ctx, Request(:get, "/metrics", Dict{String,String}(), Pair{String,String}[], ""))
    body = String(resp.body)
    for name in ("POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "OTHER")
        @test occursin("method=\"$name\"", body)
    end
    @test occursin("le=\"+Inf\"", body)
    @test Mongoose.Kernel._histidx(20.0) == Mongoose.Kernel._N_HIST_BUCKETS
end

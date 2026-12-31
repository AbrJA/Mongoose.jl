@testset "Compression middleware (unit)" begin
    mw = compress(min_size_bytes=10)
    @test mw isa Mongoose.Compress

    @testset "Skips small responses" begin
        req = Request(:get, "/", "/", Dict{String,String}(),
            Headers(["accept-encoding" => "gzip"]), "")
        handler = () -> Response(Json, "hi")  # Too small
        resp = mw(req, handler)
        @test resp.status == 200
        # Should NOT be compressed (body too small)
        @test !any(p -> p.first == "Content-Encoding", resp.headers)
    end

    @testset "Compresses large JSON" begin
        req = Request(:get, "/", "/", Dict{String,String}(),
            Headers(["accept-encoding" => "gzip, deflate"]), "")
        large_body = repeat("a", 2000)
        handler = () -> Response(Json, large_body)
        resp = mw(req, handler)
        @test resp.status == 200
        @test any(p -> p.first == "Content-Encoding" && p.second == "gzip", resp.headers)
        @test resp.body isa Vector{UInt8}
        # The wire format must be valid gzip (cross-checked with CodecZlib).
        inflated = String(CodecZlib.transcode(CodecZlib.GzipDecompressor, resp.body))
        @test inflated == large_body
        # Gzip MTIME (bytes 5-8) must be zero or wire-byte ETags vary.
        @test resp.body[5:8] == UInt8[0, 0, 0, 0]
        @test mw.compressors[Threads.threadid()] !== nothing
    end

    @testset "Skips if no Accept-Encoding" begin
        req = Request(:get, "/", "/", Dict{String,String}(), Headers(), "")
        large_body = repeat("x", 2000)
        handler = () -> Response(Plain, large_body)
        resp = mw(req, handler)
        @test !any(p -> p.first == "Content-Encoding", resp.headers)
    end
end

@testset "Scoped middleware as route metadata (Endpoint)" begin
    r = Router()
    sink = String[]

    route!(r, :get, "/s", req -> (push!(sink, "handler"); text("ok"));
           middleware=[_RecordMw("route", sink)], metadata=:docs)

    ep = r.fixed["/s"].handlers.get
    @test ep isa Mongoose.Endpoint
    @test length(ep.middleware) == 1
    @test ep.metadata === :docs

    # Global ball then route-scoped middleware compose: g → route → handler.
    global_mw = _RecordMw("global", sink)
    res = Mongoose.process(Mongoose.PipelineContext(r; middlewares=[_RecordMw("global", sink)]),
        Request(:get, "/s", Dict{String,String}(), Pair{String,String}[], ""))
    @test res.status == 200
    @test sink == ["global", "route", "handler", "route:after", "global:after"]
end

@testset "Group middleware is metadata, not closures" begin
    r = Router()
    sink = String[]
    grp = group("/api", middleware=[_RecordMw("grp", sink)])
    route!(grp, :get, "/x") do req; push!(sink, "handler"); text("ok") end
    mount!(r, grp)

    ep = r.fixed["/api/x"].handlers.get
    @test ep isa Mongoose.Endpoint
    @test length(ep.middleware) == 1
    @test ep.middleware[1].label == "grp"

    res = Mongoose.process(Mongoose.PipelineContext(r),
        Request(:get, "/api/x", Dict{String,String}(), Pair{String,String}[], ""))
    @test res.status == 200
    @test sink == ["grp", "handler", "grp:after"]
end

@testset "Plain callable middleware (no subtype needed)" begin
    r = Router()
    hang = String[]
    route!(r, :get, "/c", req -> (push!(hang, "handler"); text("ok")))

    # use accepts a plain closure.
    app = App()
    app = use(app) do req, next
        push!(hang, "mw")
        next()
    end
    @test app.context.middlewares[1] isa Mongoose.FunctionMiddleware

    res = Mongoose.process(Mongoose.PipelineContext(r; middlewares=app.context.middlewares),
        Request(:get, "/c", Dict{String,String}(), Pair{String,String}[], ""))
    @test res.status == 200
    @test hang == ["mw", "handler"]

    # route!(; middleware=[...]) accepts closures too.
    route!(r, :get, "/s", req -> (push!(hang, "shandler"); text("ok"));
           middleware=[(req, next) -> (push!(hang, "smw"); next())])
    @test r.fixed["/s"].handlers.get.middleware[1] isa Mongoose.FunctionMiddleware
end


@testset "Compression sets Vary even when skipped" begin
    mw = compress(min_size_bytes=10_000)
    req = Request(:get, "/", "/", Dict{String,String}(),
        Headers(["accept-encoding" => "gzip"]), "")
    handler = () -> Response(Json, "small")   # too small to compress
    resp = mw(req, handler)
    @test !any(p -> p.first == "Content-Encoding", resp.headers)
    # Cache-correctness: representation varies with Accept-Encoding regardless.
    @test any(p -> p.first == "Vary" && p.second == "Accept-Encoding", resp.headers)
end

@testset "Logger includes request id" begin
    mw = logger(threshold_ms=0, output=IOBuffer())
    req = Request(:get, "/", "/", Dict{String,String}(), Headers(), "")
    handler = () -> Response(200, Pair{String,String}["X-Request-Id" => "abc123"], "ok")
    resp = mw(req, handler)
    @test resp.status == 200
    io = mw.output
    content = String(take!(io))
    @test occursin("abc123", content)
end

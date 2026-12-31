# Hot-path perf guards: loose (~2x) allocation ceilings; baselines in julia-performance skill.

import Mongoose: PipelineContext, process

@testset "Hot-path allocation ceilings" begin
    frozen = Router()
    route!(frozen, :get, "/", r -> text("ok"))
    route!(frozen, :get, "/users/:id::Int", (r, id) -> text("u"))
    freeze!(frozen)

    ctx = PipelineContext(frozen)
    ctx_mw = PipelineContext(frozen; middlewares=(cors(), etag()))
    req = Request(:get, "/", Dict{String,String}(), Pair{String,String}[], "")
    reqp = Request(:get, "/users/42", Dict{String,String}(), Pair{String,String}[], "")

    fixed() = process(ctx, req)
    param() = process(ctx, reqp)
    with_mw() = process(ctx_mw, req)
    fixed(); param(); with_mw()                 # warm up

    @test @allocated(fixed()) <= 400            # baseline ~192 B
    @test @allocated(param()) <= 1100           # baseline ~528 B
    @test @allocated(with_mw()) <= 2200         # baseline ~1088 B

    # Route-scoped middleware runs through the tuple pipeline: no per-request
    # closure, same allocation as a route without scoped middleware.
    scoped = Router()
    route!(scoped, :get, "/", r -> text("ok");
           middleware=((req, next) -> next(), (req, next) -> next()))
    freeze!(scoped)
    ctx_scoped = PipelineContext(scoped)
    scoped_call() = process(ctx_scoped, req)
    scoped_call()
    @test @allocated(scoped_call()) <= 400
end

@testset "Composed middleware tuple is allocation-flat" begin
    frozen = Router()
    route!(frozen, :get, "/", r -> text("ok"))
    freeze!(frozen)
    noop = (req, next) -> next()
    ctx1 = PipelineContext(frozen; middlewares=(noop,))
    ctx8 = PipelineContext(frozen; middlewares=ntuple(_ -> noop, 8))
    req = Request(:get, "/", Dict{String,String}(), Pair{String,String}[], "")
    f1() = process(ctx1, req)
    f8() = process(ctx8, req)
    f1(); f8()                                 # warm up
    a1 = @allocated(f1())
    a8 = @allocated(f8())
    @test a1 <= 400                            # baseline ~224 B
    # Windows boxes one small `Next` per level (inlining); allow it, catch closures.
    @test a8 <= a1 + 8 * 128                   # baseline: a8 == a1
end

@testset "Typed DI does not allocate a context" begin
    frozen = Router()
    route!(frozen, :get, "/", r -> text("ok"))
    freeze!(frozen)
    ctx = PipelineContext(frozen; services=(db="pool",))
    req = Request(:get, "/", Dict{String,String}(), Pair{String,String}[], "")
    f() = process(ctx, req)
    f()
    # Attaching services rebuilds the request with a concrete registry type —
    # no Dict{Symbol,Any} (the old eager injection cost ~304 B/op).
    @test @allocated(f()) <= 400
    r = Request(; method=:get, uri="/", services=(db="pool",))
    @test r.services.db == "pool"
    @test service(r, Val(:db)) == "pool"
end

@testset "Method token parsing" begin
    for (wire, sym) in (("GET", :get), ("POST", :post), ("PUT", :put),
                        ("DELETE", :delete), ("PATCH", :patch),
                        ("OPTIONS", :options), ("HEAD", :head))
        @test Mongoose.parse_method(Mongoose.MgStr(pointer(wire), ncodeunits(wire))) === sym
    end
    # Case-sensitive per RFC 9110 §9.1; unknown tokens are rejected.
    for wire in ("get", "Get", "BREW", "G")
        @test Mongoose.parse_method(Mongoose.MgStr(pointer(wire), ncodeunits(wire))) === :unknown
    end
    @test Mongoose.parse_method(Mongoose.MgStr(C_NULL, 0)) === :unknown
end

@testset "bytesequal" begin
    buf = Vector{UInt8}("GET")
    GC.@preserve buf begin
        p = pointer(buf)
        @test Mongoose.Kernel.bytesequal(p, 3, "GET")
        @test !Mongoose.Kernel.bytesequal(p, 3, "get")
        @test !Mongoose.Kernel.bytesequal(p, 3, "POST")
        @test !Mongoose.Kernel.bytesequal(p, 2, "GET")
    end
end

@testset "Header + connection-token allocation ceilings" begin
    mixed = Headers(["Content-Type" => "text/plain", "X-Custom" => "1"])
    req = Request(:get, "/", Dict{String,String}(), mixed.data, "")
    get(mixed, "connection", nothing); haskey(mixed, "x-custom"); header(req, "content-type")
    @test @allocated(get(mixed, "connection", nothing)) == 0
    @test @allocated(haskey(mixed, "x-custom")) == 0
    @test @allocated(header(req, "content-type")) == 0

    creq = Request(:get, "/", Dict{String,String}(), ["Connection" => "keep-alive"], "")
    @test !Mongoose.conn_close_requested(creq)
    @test @allocated(Mongoose.conn_close_requested(creq)) == 0

    pf = Mongoose.Kernel.PathFilter(Mongoose.Kernel.asmiddleware((r, n) -> n()), ["/api"])
    preq = Request(:get, "/api/x", Dict{String,String}(), Pair{String,String}[], "")
    next0() = 1
    pf(preq, next0)
    @test @allocated(pf(preq, next0)) == 0

    # Allocation count, not bytes: the fast path is 4-5 allocs, the old
    # delegating path allocated 7 (byte sizes vary by Julia version).
    h0 = Headers()                                        # hoisted: not measured
    Mongoose.Kernel.mergeheaders(h0, "A" => "1")          # warm up
    g0 = Base.gc_num()
    Mongoose.Kernel.mergeheaders(h0, "A" => "1")
    g1 = Base.gc_num()
    @test Base.gc_alloc_count(Base.GC_Diff(g1, g0)) <= 5
end

@testset "Path helper and header block (transport allocation cuts)" begin
    p0 = Mongoose.Kernel._path_of
    @test p0("/api/items") === "/api/items"
    @test p0("/a/b?x=1") == "/a/b"
    @test p0("/?x") == "/"
    @test p0("?x=1") == ""
    @test p0("") == ""
    u = "/api/items"
    @test @allocated(Mongoose.Kernel._path_of(u)) == 0

    r = Response(200, Pair{String,String}[], "x")
    @test occursin("X-Request-Id: 123\r\n", Mongoose._header_block(r, UInt64(123)))
    @test occursin("X-Request-Id: abc\r\n", Mongoose._header_block(r, "abc"))
    @test occursin("X-Request-Id: 0\r\n", Mongoose._header_block(r, UInt64(0)))
    @test occursin("X-Request-Id: 18446744073709551615\r\n",
                   Mongoose._header_block(r, typemax(UInt64)))
    close_block = Mongoose._header_block(r, UInt64(7), true)
    @test occursin("Connection: close\r\n", close_block)
    @test occursin("X-Request-Id: 7\r\n", close_block)
end

@testset "Hot helper inference" begin
    @test @inferred(Mongoose.Kernel.asheaders(("a" => "1",))) isa Headers
    @test @inferred(Mongoose.Kernel.mergeheaders(Response(200, "x"), ["A" => "1"])) isa Response
    @test @inferred(Mongoose.parse_method(Mongoose.MgStr(pointer("GET"), 3))) === :get
    @test @allocated(Mongoose.parse_method(Mongoose.MgStr(pointer("GET"), 3))) <= 16
    @test @inferred(Mongoose.Kernel.parsequery("a=1")) isa Dict{String,String}
    noq = Request(:get, "/q", "/q", nothing, "", Headers(), "")
    @test @inferred(Mongoose.hasquery(noq)) === false
    @test @inferred(Mongoose.query(noq, "x", 1)) === 1
    Mongoose.query(noq, "x", 1)
    @test @allocated(Mongoose.query(noq, "x", 1)) == 0
    @test @allocated(Mongoose.hasquery(noq)) == 0
    ct = "application/json; charset=utf-8"
    @test @inferred(Mongoose.ismediatype(ct, "application/json")) === true
    Mongoose.ismediatype(ct, "application/json")
    @test @allocated(Mongoose.ismediatype(ct, "application/json")) == 0
    mt_req = Request(:post, "/", "/", Dict{String,String}(),
        Headers(["content-type" => ct]), "")
    @test @inferred(Mongoose.mediatype(ct)) == "application/json"
    @test Mongoose.mediatype(mt_req) == "application/json"
    @test @inferred(Mongoose.ismediatype(mt_req, "application/json")) === true
    Mongoose.ismediatype(mt_req, "application/json")
    @test @allocated(Mongoose.ismediatype(mt_req, "application/json")) == 0
    @test @inferred(Mongoose.statusreason(200)) isa String
    @test @inferred(Mongoose.Kernel.stripquery("/a?b=1")) isa SubString{String}
    @test @inferred(Mongoose.formatheaders(Headers(["A" => "1"]))) isa String
    @test @inferred(Mongoose.Kernel.errorstatus(NotFoundError("x"))) isa Int
end

@testset "App construction is type-stable" begin
    # Pin the executor selection: a silent inference regression (Sync/Async
    # union) would re-introduce union splitting on every `app` use.
    @test length(Base.return_types(() -> App(), ())) == 1
    @test length(Base.return_types(() -> App(2), ())) == 1
    @test length(Base.return_types(() -> App(executor=AsyncExecutor(2)), ())) == 1
    @test App().executor isa SyncExecutor
    @test App(2).executor isa AsyncExecutor
    @test App(executor=AsyncExecutor(2)).executor isa AsyncExecutor
end

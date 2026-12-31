# Compiled dispatch: parity with generic dispatch + freeze!/getterminal codegen contract.

import Mongoose: AbstractMiddleware, matchroute, freeze!, process,
    getterminal, isfrozen, RouteError, PipelineContext

mkreq(method, path) = Request(method, path, Dict{String,String}(),
    Pair{String,String}[], "")

# Seam helper: build a PipelineContext over a router for these tests (empty
# error pages by default; middleware/services overridable).
mkctx(r; mws=AbstractMiddleware[], errs=ERRORS, svcs=NamedTuple()) =
    PipelineContext(r; middlewares=mws, errors=errs, services=svcs)

# --- Registry of routes and probe requests (mirror routers) ---

function _sample_router!(r)
    route!(r, :get,    "/health",               req -> text("ok"))
    route!(r, :post,   "/health",               req -> text("posted"))
    route!(r, :put,    "/health",               req -> text("put"))
    route!(r, :delete, "/health",               req -> text("del"))
    route!(r, :patch,  "/health",               req -> text("patch"))
    route!(r, :options,"/health",               req -> text("opts"))
    route!(r, :head,   "/health",               req -> text("head"))
    route!(r, :get,    "/users/:id::Int",       (req, id) -> text("u:$id:$(typeof(id))"))
    route!(r, :get,    "/users/:name",          (req, name) -> text("name:$name"))
    route!(r, :get,    "/org/:org/repo/:repo",  (req, org, repo) -> text("$org/$repo"))
    route!(r, :get,    "/temp/:val::Float64",   (req, val) -> text("t=$val"))
    route!(r, :get,    "/flag/:v::Bool",        (req, v) -> text("f=$v"))
    route!(r, :get,    "/id/:n::UInt",          (req, n) -> text("n=$n"))
    route!(r, :get,    "/api/:v/users/:uid::Int/posts/:pid::Int",
        (req, v, uid, pid) -> text("$v:$uid:$pid"))
    route!(r, :get,    "/files/*path",          (req, path) -> text("path=$path"))
    route!(r, :get,    "/search",               req -> text("q=$(get(parsequery(req), "q", "none"))"))
    route!(r, :get,    "/*deep",                (req, deep) -> text("catch:$deep"))
    route!(r, :get,    "/scop", req -> text("s"); middleware=[_NoopMw("x")])
    return r
end

# Route-scoped middleware must run (and pass through) on the compiled path.
struct _NoopMw <: AbstractMiddleware
    tag::String
end
(mw::_NoopMw)(req::Request, next::Function) = next()

struct _PassMw <: AbstractMiddleware
    tag::String
    sink::Vector{String}
end
(mw::_PassMw)(req::Request, next::Function) = (push!(mw.sink, mw.tag); next())

const ERRORS = Dict{Int,Response}()

@testset "Compiled dispatch: 404/405/HEAD parity (frozen vs generic)" begin
    # Same routes: one frozen (compiled), one open (generic dispatch).
    rf = freeze!(_sample_router!(Router()))
    rg = _sample_router!(Router())

    probes = [
        (:get,    "/health"), (:post, "/health"), (:put, "/health"),
        (:delete, "/health"), (:patch, "/health"), (:options, "/health"),
        (:head,   "/health"),                       # explicit HEAD route
        (:get,    "/health?x=1"),                   # query stripped
        (:get,    "/users/42"),                     # Int param wins (order)
        (:get,    "/users/42.5"),                   # Int fails → String route
        (:get,    "/users/alice"),
        (:get,    "/org/julia/repo/mongoose"),
        (:get,    "/temp/36.6"),                    # Float64
        (:get,    "/temp/abc"),                     # parse fail → 400
        (:get,    "/flag/true"), (:get, "/flag/false"), (:get, "/flag/maybe"),
        (:get,    "/id/42"), (:get, "/id/-1"),
        (:get,    "/api/v2/users/5/posts/10"),
        (:get,    "/files/a/b/c.txt"),              # wildcard with prefix
        (:get,    "/files"),                        # wildcard with empty capture
        (:get,    "/foo/bar/baz"),                  # bare catch-all
        (:get,    "/nope"),                         # 404
        (:post,   "/users/42"),                     # 405 (route has other methods)
        (:head,   "/users/42"),                     # auto-HEAD → GET route
        (:head,   "/org/julia/repo/mongoose"),      # auto-HEAD → GET route
        (:head,   "/files/x/y.txt"),                # auto-HEAD → GET route
        (:get,    "/search?q=hello&page=1"),        # query + fixed
        (:get,    "/scop"),                         # route-scoped middleware
        (:get,    "/health//"),                     # trailing slashes (keepempty)
        (:get,    "/users//42"),                    # empty segment collapsed
        (:get,    "/users/john%20doe"),             # URL-decoded param
        (:get,    "/users/a+b"),                    # '+' stays literal in paths
    ]

    for (method, path) in probes
        req = mkreq(method, path)
        rf_resp = process(mkctx(rf), req)
        rg_resp = process(mkctx(rg), req)
        @test rf_resp.status == rg_resp.status
        @test rf_resp.body == rg_resp.body
    end
end

@testset "Compiled dispatch: trailing literal cannot match an exhausted path" begin
    # Regression: a shorter path must not alias a longer route's trailing literal.
    r = Router()
    route!(r, :post, "/api/orders/:id::Int/payments") do req, id; text("pay:$id") end
    route!(r, :get, "/api/orders/:id::Int") do req, id; text("get:$id") end
    route!(r, :post, "/api/orders/:id::Int/cancel") do req, id; text("cancel:$id") end
    freeze!(r)

    resp = process(mkctx(r), mkreq(:get, "/api/orders/1"))
    @test resp.status == 200
    @test String(resp.body) == "get:1"

    resp = process(mkctx(r), mkreq(:post, "/api/orders/1/payments"))
    @test resp.status == 200
    @test String(resp.body) == "pay:1"

    resp = process(mkctx(r), mkreq(:post, "/api/orders/1"))
    @test resp.status == 405
    allow = get(resp.headers, "allow", "")
    @test occursin("GET", allow) && !occursin("POST", allow)
end

@testset "Compiled dispatch: matchroute still agrees" begin
    rf = freeze!(_sample_router!(Router()))
    rg = _sample_router!(Router())
    for (method, path) in [(:get, "/users/42"), (:get, "/users/alice"),
                           (:get, "/files/a/b.txt"), (:get, "/x/y/z"),
                           (:get, "/missing"), (:get, "/health")]
        mf = matchroute(rf, method, path)
        mg = matchroute(rg, method, path)
        @test (mf isa Mongoose.NoMatch) == (mg isa Mongoose.NoMatch)
        if mf isa Mongoose.NoMatch
            @test mg isa Mongoose.NoMatch
            continue
        end
        @test (mf isa Mongoose.MethodMismatch) == (mg isa Mongoose.MethodMismatch)
        if mf isa Mongoose.MethodMismatch
            @test mf.allowed == mg.allowed
            continue
        end
        @test mf.params == mg.params
        hf = Mongoose.gethandler(mf, method)
        hg = Mongoose.gethandler(mg, method)
        @test (hf === nothing) == (hg === nothing)
    end
end

@testset "Compiled dispatch: getterminal contract" begin
    r = Router()
    route!(r, :get, "/a", req -> text("a"))
    # Unfrozen routers fall back to the generic pipeline.
    @test getterminal(r, mkreq(:get, "/a")) === nothing
    freeze!(r)
    @test getterminal(r, mkreq(:get, "/a")) !== nothing
    @test getterminal(r, mkreq(:get, "/missing")) !== nothing  # 404 terminal

    # Empty frozen router → 404 through the compiled path.
    re = freeze!(Router())
    resp = process(mkctx(re),
        mkreq(:get, "/anything"))
    @test resp.status == 404

    # Frozen routers still reject registration.
    @test_throws RouteError route!(r, :get, "/b", req -> text("b"))
    @test_throws RouteError ws!(r, "/ws"; on_message = (req, client) -> nothing)
    @test isfrozen(r)
end

@testset "Compiled dispatch: scoped middleware order" begin
    sink = String[]
    r = Router()
    route!(r, :get, "/scop", req -> text("ok");
        middleware=[_NoopMw("m1"), _NoopMw("m2")])
    freeze!(r)

    passthrough = _PassMw("global", sink)
    resp = process(mkctx(r; mws=AbstractMiddleware[passthrough]),
        mkreq(:get, "/scop"))
    @test resp.status == 200
    @test resp.body == "ok"
    # Global middleware still wraps the compiled (scoped-fused) terminal.
    @test sink == ["global"]

    # Global-only middleware over a scoped-free compiled terminal — parity
    # with the generic path (which concatenates [global; scoped]).
    rf = freeze!(_sample_router!(Router()))
    rgo = _sample_router!(Router())
    for (method, path) in [(:get, "/health"), (:get, "/users/42"),
                           (:head, "/org/julia/repo/mongoose"), (:get, "/nope")]
        rf_resp = process(mkctx(rf; mws=AbstractMiddleware[_PassMw("g", sink)]),
            mkreq(method, path))
        rg_resp = process(mkctx(rgo; mws=AbstractMiddleware[_PassMw("g", sink)]),
            mkreq(method, path))
        @test rf_resp.status == rg_resp.status
        @test rf_resp.body == rg_resp.body
    end
end

@testset "Compiled dispatch: error remap + services still apply" begin
    r = Router()
    route!(r, :get, "/svc", req -> text(string(service(req, Val(:db)))))
    freeze!(r)
    resp = process(mkctx(r; svcs=(db=42,)),
        mkreq(:get, "/svc"))
    @test String(resp.body) == "42"

    errs = Dict{Int,Response}(
        404 => Response(Plain, "custom 404"; status=404))
    resp = process(mkctx(r; errs=errs),
        mkreq(:get, "/missing"))
    @test resp.status == 404
    @test String(resp.body) == "custom 404"
end

@testset "Compiled dispatch: live server with a frozen router" begin
    app = App(router=freeze!(_sample_router!(Router())))
    with_server(app) do port
        resp = HTTP.get("http://127.0.0.1:$port/health"; status_exception=false)
        @test resp.status == 200
        @test String(resp.body) == "ok"

        resp = HTTP.get("http://127.0.0.1:$port/users/42"; status_exception=false)
        @test resp.status == 200
        @test String(resp.body) == "u:42:Int64"

        resp = HTTP.get("http://127.0.0.1:$port/files/a/b.txt"; status_exception=false)
        @test resp.status == 200
        @test String(resp.body) == "path=a/b.txt"

        resp = HTTP.get("http://127.0.0.1:$port/missing"; status_exception=false)
        # The bare `/*deep` catch-all handles any GET path.
        @test resp.status == 200

        # … but only for GET: other methods fall through to 405.
        resp = HTTP.request("PATCH", "http://127.0.0.1:$port/missing"; status_exception=false)
        @test resp.status == 405

        resp = HTTP.request("POST", "http://127.0.0.1:$port/users/42"; status_exception=false)
        @test resp.status == 405

        # Auto-HEAD: /users/42 is GET-only; HEAD reuses the GET handler with
        # the body suppressed, and 405 Allow lists HEAD whenever GET exists.
        resp = HTTP.head("http://127.0.0.1:$port/users/42"; status_exception=false)
        @test resp.status == 200
        @test isempty(resp.body)
        allow = HTTP.header(HTTP.request("POST", "http://127.0.0.1:$port/users/42";
                                         status_exception=false), "Allow")
        @test occursin("GET", allow)
        @test occursin("HEAD", allow)
    end
end

@testset "Compiled dispatch: parametric route with explicit head!" begin
    s = App()
    route!(s, :get, "/u/:id::Int", (req, id) -> text("g:$id"))
    route!(s, :head, "/u/:id::Int", (req, id) -> text("h:$id"))
    with_server(s) do port
        r = HTTP.get("http://127.0.0.1:$port/u/7"; status_exception=false)
        @test r.status == 200
        @test String(r.body) == "g:7"
        h = HTTP.head("http://127.0.0.1:$port/u/7"; status_exception=false)
        @test h.status == 200
        @test isempty(h.body)
    end
end

@testset "frozen param route with scoped middleware" begin
    r = Router()
    route!(r, :get, "/users/:id::Int", (req, id) -> text("u$id");
           middleware=((req, next) -> next(),))
    freeze!(r)
    ctx = PipelineContext(r)
    res = process(ctx, Request(:get, "/users/7", Dict{String,String}(), Pair{String,String}[], ""))
    @test res.status == 200
    @test String(res.body) == "u7"
end

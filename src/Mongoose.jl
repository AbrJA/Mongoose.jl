module Mongoose

using Mongoose_jll
using PrecompileTools
import JSON

# Facade exports the user surface only; extension protocols live in Kernel.
export App, AbstractServer, ServerConfig, Router, AbstractRouter, Request, Response, StreamResponse,
    StaticRouter, @routes,
    Plain, Html, Json, Css, Js, Xml, Binary,
    start!, shutdown!, isrunning, url, route!, use, serve!, trap, onstart, onstop,
    context, Cookie, Headers, setcookie, parsecookies, parseform, header,
    ws!, broadcastws, sendws, Message, WSClient,
    cors, ratelimit, bearer, apikey, basicauth, logger, health, metrics, security, compress, etag,
    RouteError, ServerError, BindError,
    HTTPError, errorstatus,
    BadRequestError, UnauthorizedError, PaymentRequiredError, ForbiddenError,
    NotFoundError, MethodNotAllowedError, NotAcceptableError, ProxyAuthenticationRequiredError, RequestTimeoutError,
    ConflictError, GoneError, LengthRequiredError, PreconditionFailedError,
    PayloadTooLargeError, URITooLongError, UnsupportedMediaTypeError,
    RangeNotSatisfiableError, ExpectationFailedError, ImATeapotError,
    UnprocessableEntityError, MisdirectedRequestError, LockedError, FailedDependencyError, TooEarlyError,
    UpgradeRequiredError, PreconditionRequiredError, TooManyRequestsError, RequestHeaderFieldsTooLargeError,
    UnavailableForLegalReasonsError, InternalServerError,
    BadGatewayError, ServiceUnavailableError, GatewayTimeoutError,
    HTTPVersionNotSupportedError, VariantAlsoNegotiatesError, InsufficientStorageError,
    LoopDetectedError, NotExtendedError, NetworkAuthenticationRequiredError,
    TLSConfig,
    provide, service, services, withservices, background,
    AbstractExecutor, SyncExecutor, AsyncExecutor, FakeExecutor, run!,
    submit!, stop!, haspending,
    AbstractTransport, FakeTransport, close!,
    supportsws, supportstls, supportsstream,
    AbstractMiddleware,
    group, group!, RouteGroup, mount!,
    freeze!, isfrozen,
    RequestContext, process,
    SSEWriter, emit, sse,
    json, parsejson, html, text, redirect,
    query, hasquery, parsequery, body, mediatype, ismediatype,
    parsemultipart, parsemultipart_parts, parsemultipart_each, parsemultipart_file, MultipartFile,
    validate, ValidationError

# --- Core layer (transport-agnostic, no FFI) ---
include("core/kernel.jl")      # nested module: protocol, router, middleware
using .Kernel
# Server/transport layers extend these core generics; `using` alone is read-only.
import .Kernel: route!, ws!,
    submit!, start!, stop!, haspending,
    supportsws, supportstls, supportsstream,
    freeze!, isfrozen, matchroute, hasroute, haswsroutes, getwsendpoint,
    attach!, getterminal, errorresponse

# --- FFI layer (C constants, structs, bindings) ---
include("ffi/constants.jl")
include("ffi/structs.jl")
include("ffi/bindings.jl")

# --- Utilities (server-aware logging) ---
include("util/log.jl")

# --- Server layer (AbstractServer, App, registry, lifecycle) ---
include("server/base.jl")            # abstract type AbstractServer
include("server/timeouts.jl")        # RequestSlot, RequestTracker (poll-loop deadlines)
include("server/ws_registry.jl")     # WSRegistry (clients, broadcast snapshot, pending)
include("server/core.jl")            # App, Manager, ServerConfig, TLSConfig
include("server/ring.jl")            # bounded lock-free RingBuffer + counters
include("server/registry.jl")        # Global server registry (GC-safe callback recovery)
include("server/lifecycle.jl")       # start!, shutdown!, TLS, bind, drain
include("server/async.jl")           # Async worker pool
include("server/sync.jl")            # Server event loop

# --- Transport layer (Mongoose C adapter) ---
include("transport/mongoose/adapter.jl")      # FFI → Request conversion
include("transport/mongoose/connection.jl")    # shared connection helpers
include("transport/mongoose/http_response.jl") # response header block + C send
include("transport/mongoose/streaming.jl")     # StreamWriter + drain_streams!
include("transport/mongoose/ws_handler.jl")    # WS event handlers (upgrade, message, close)
include("transport/mongoose/events.jl")        # C callback dispatch
include("transport/mongoose/http_validation.jl") # HTTP header/authority validation
include("transport/mongoose/http_handler.jl")  # HTTP request processing hot path
include("transport/fake.jl")                    # FakeTransport — reference transport

# --- Module initialization ---
function __init__()
    init_tty!()
    atexit(_shutdown_registered!)
end

# --- Precompilation ---
@setup_workload begin
    @compile_workload begin
        # --- Router setup ---
        router = Router()
        route!(router, :get,    "/",               req -> Response(200, Pair{String,String}[], ""))
        route!(router, :get,    "/users/:id::Int", (req, id) -> Response(200, Pair{String,String}[], ""))
        route!(router, :post,   "/data",           req -> Response(200, Pair{String,String}[], ""))

        matchroute(router, :get,  "/")
        matchroute(router, :get,  "/users/1")
        matchroute(router, :post, "/data")
        matchroute(router, :get,  "/nonexistent")

        # --- Static router (@routes) ---
        static_router = @routes begin
            get("/", req -> Response(200, Pair{String,String}[], ""))
            get("/users/:id::Int", (req, id) -> Response(200, Pair{String,String}[], ""))
        end
        static_ctx = RequestContext(static_router)
        process(static_ctx, Request(:get, "/", Dict{String,String}(), Pair{String,String}[], ""))
        process(static_ctx, Request(:get, "/users/1", Dict{String,String}(), Pair{String,String}[], ""))

        # --- Response constructors & helpers ---
        Response(Plain, "ok")
        Response(Json, "{}")
        Response(Html, "<p>ok</p>")
        Response(404, Pair{String,String}[], "")
        Response(500, Pair{String,String}[], "")
        mergeheaders(Response(200, Pair{String,String}[], ""), ["x" => "1"])
        json("{\"ok\":true}")
        html("<b>ok</b>")
        text("hello")
        redirect("/")

        # --- Status reason ---
        statusreason(200); statusreason(404); statusreason(500)

        # --- Request + context ---
        req = Request(:get, "/", Dict{String,String}(), Pair{String,String}[], "", nothing)
        context(req)
        header(req, "content-type")
        hasquery(req)
        query(req, "missing", "default")
        mediatype(req)
        ismediatype(req, "application/json")
        form_req = Request(:post, "/", Dict{String,String}(),
            ["content-type" => "application/x-www-form-urlencoded"],
            "a=1&b=hello", nothing)
        parseform(form_req)
        json_req = Request(:post, "/", Dict{String,String}(),
            ["content-type" => "application/json"],
            """{"name":"Ada"}""", nothing)
        parsejson(json_req)
        parsejson(json_req, NamedTuple{(:name,),Tuple{String}})
        validate(json_req, NamedTuple{(:name,),Tuple{String}})
        mp_req = Request(:post, "/", Dict{String,String}(),
            ["content-type" => "multipart/form-data; boundary=B"],
            "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n\r\ndata\r\n--B--\r\n",
            nothing)
        parsemultipart(mp_req)
        parsemultipart_parts(mp_req)
        parsemultipart_each((name, value) -> nothing, mp_req)
        parsemultipart_file(mp_req)

        # --- Remote address (field + handler read) ---
        raddr_req = Request(:get, "/who", Dict{String,String}(), Pair{String,String}[],
            "", nothing, "10.1.2.3")
        route!(router, :get, "/who", req -> req.remote_addr)
        process(RequestContext(router), raddr_req)

        # --- String utilities ---
        Kernel.sanitize_header_value("abc-123")
        Kernel.sanitize_header_value("bad\r\nvalue")
        string(UInt64(12345))

        # --- Middleware construction ---
        cors(); cors(origins="https://example.com")
        logger(); ratelimit(); bearer(t -> true)
        apikey(keys=Set(["k"])); apikey("k"); health(); metrics()
        etag()

        # --- Input normalization ---
        asheaders("x" => "1"); asheaders(Headers())
        asstrings(("/api",)); asmiddlewares((cors(),))

        # --- WebSocket client handle ---
        wsreq = Request(:get, "/ws", Dict{String,String}(), Pair{String,String}[], "")
        WSClient(1, "/ws", NamedTuple(), wsreq, Dict{Symbol,Any}())
        Message("hi")

        # --- App construction ---
        app = App()
        app = use(app, cors())
        route!(app, :get, "/") do r; json(Dict("ok" => true)) end
        route!(app, :post, "/data") do r; text("ok") end
        errorresponse(app, req, 500)

        # --- HTTPError hierarchy + transport fallback ---
        err404 = NotFoundError("user missing")
        errorstatus(err404)
        sprint(showerror, err404)
        ValidationError("bad field", "age")
        thrower = App()
        route!(thrower, :get, "/bad") do r; throw(BadRequestError("bad input")) end
        route!(thrower, :get, "/gone") do r; throw(NotFoundError("user 7")) end
        req_bad = Request(:get, "/bad", Dict{String,String}(), Pair{String,String}[], "")
        req_gone = Request(:get, "/gone", Dict{String,String}(), Pair{String,String}[], "")
        process(thrower.context, req_bad)
        process(thrower.context, req_gone)

        # --- Frozen-router dispatch (compiled table + terminals) ---
        frozen = Router()
        route!(frozen, :get, "/fixed", req -> Response(200, Pair{String,String}[], "f"))
        route!(frozen, :get, "/users/:id::Int", (req, id) -> Response(200, Pair{String,String}[], "u"))
        route!(frozen, :get, "/files/*path", (req, path) -> Response(200, Pair{String,String}[], "w"))
        freeze!(frozen)
        matchroute(frozen, :get, "/fixed")
        matchroute(frozen, :get, "/users/1")
        matchroute(frozen, :get, "/files/a/b")
        invokeendpoint(Endpoint(req -> Response(200, Pair{String,String}[], "e")), req, ())
        frozen_ctx = RequestContext(frozen)
        process(frozen_ctx, req)
        process(frozen_ctx,
            Request(:get, "/users/7", Dict{String,String}(), Pair{String,String}[], ""))

        # --- Event dispatch ---
        is_handled_event(MG_EV_HTTP_MSG)
        is_handled_event(MG_EV_POLL)
    end

end

end # module Mongoose

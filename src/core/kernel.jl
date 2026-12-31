"""
    Kernel — transport-agnostic core of Mongoose.jl.

    Contains everything that does NOT depend on a server or an FFI transport:
    protocol types (Request, Response, Headers, formats, cookies, WS types,
    validation), the pluggable router, the middleware protocol + built-in
    middleware, and the URL/string utilities.

    This module is self-contained and can be loaded and tested without the C
    Mongoose library: `using Mongoose.Kernel`.

    The availability of this layer is what makes the transport replaceable —
    anything in `Kernel` can be exercised with pure Julia (see
    `Kernel.process` for the request→response seam).
"""
module Kernel

import JSON
using LibDeflate
using Base64

include("base.jl")          # AbstractRequest
include("strings.jl")       # URL/query/header utilities
include("formats.jl")       # AbstractFormat + MIME + encode/decode
include("status.jl")        # statusreason
include("request.jl")       # Request, Headers, form/query helpers
include("multipart.jl")     # MultipartFile + strict multipart/form-data parser
include("response.jl")      # Response, StreamResponse, Cookie
include("errors.jl")        # RouteError/ServerError/BindError, HTTPError hierarchy
include("ws_types.jl")      # WSMessage, WSEndpoint (+ internal Intent/Tagged/WSConn)
include("validation.jl")    # validate(), ValidationError

include("pipeline.jl")      # AbstractMiddleware, asmiddleware, runpipeline
include("executor.jl")      # AbstractExecutor, SyncExecutor, submit!/start!/stop!

include("interface.jl")     # AbstractRouter protocol
include("transport.jl")     # AbstractTransport + capability traits
include("router.jl")        # Default Router (method map + ordered patterns)
include("groups.jl")        # RouteGroup + mount!
include("compiled.jl")      # Compiled frozen-route dispatch (freeze! table)
include("process.jl")       # process — the transport-agnostic seam
include("static_router.jl") # StaticRouter + @routes — compile-time typed table
include("streaming.jl")     # SSEWriter/emit/sse — SSE producer over StreamResponse

include("cors.jl")
include("ratelimit.jl")
include("auth.jl")
include("logger.jl")
include("health.jl")
include("metrics.jl")
include("security.jl")
include("compress.jl")
include("etag.jl")

export AbstractRequest, Request, Headers, asheaders, mergeheaders, context, parseform, header, query, hasquery, body,
    mediatype, ismediatype,
    parsemultipart, multipartparts, eachmultipart, multipartfile, MultipartFile,
    Response, StreamResponse, Cookie, setcookie, parsecookies, json, parsejson, html, text, redirect,
    Plain, Html, Css, Js, Json, Xml, Binary, mime, contenttypepair, encode, decode,
    statusreason,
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
    validate, ValidationError,
    WSMessage, WSEndpoint, WSClient,
    AbstractRouter, Router, MethodMap, RouteResult, Matched, NoMatch, MethodMismatch, ParamMismatch, MethodNotImplemented,
    SingleEndpoint, matchroute, hasroute,
    StaticRouter, @routes,
    gethandler, getendpoint, sethandler!, haswsroutes, getwsendpoint, matchws,
    route!, ws!, group, group!, RouteGroup, mount!,
    Endpoint, errorresponse, process, PipelineContext, freeze!, isfrozen, getterminal,
    invokeendpoint, scopedmiddleware,
    AbstractMiddleware, PathFilter, runpipeline, FunctionMiddleware, asmiddleware, asmiddlewares, asmiddlewaretuple, attach!,
    AbstractExecutor, SyncExecutor, FakeExecutor, drain!, submit!, start!, stop!,
    AbstractTransport, supportsws, supportstls, supportsstreaming,
    Cors, Bearer, ApiKey, BasicAuth, RateLimit, Compress, Logger, Health,
    Metrics, SecurityHeaders, Etag,
    cors, ratelimit, bearer, apikey, basicauth, logger, health, metrics, securityheaders, compress, etag,
    parsequery, stripquery, formatheaders, urldecode, asstrings,
    SSEWriter, emit, sse

end # module Kernel

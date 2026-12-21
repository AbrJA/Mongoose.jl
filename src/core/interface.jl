"""
    AbstractRouter — pluggable routing protocol.

    Any type `R <: AbstractRouter` can be supplied to `App(router=R())`.
    The transport and dispatch layers talk to routers exclusively through
    this protocol; they never inspect internal fields.

    Required protocol for HTTP dispatch:
    - `route!(r::R, method, path, handler; middleware=(), metadata=nothing) → r`
      (register an HTTP route; the router stores the handler inside an
      `Endpoint` and never interprets it. The `App` layer normalizes
      `middleware` to an immutable tuple before delegating, so a router may
      assume a `Tuple`)
    - `matchroute(r::R, method, path)`                → a `RouteResult`
      (`Matched` / `NoMatch` / `MethodMismatch{allowed}` — 404/405 and the
      `Allow` set are resolved by the router at match time)
    - `hasroute(r::R, path)`                  → `Bool` (path owned, catch-all excluded)
      (no `"*"` fallback — route ownership check for static serving)
    - `gethandler(match, method)` / `getendpoint(match, method)` — work on
      any `Matched`, including custom routers' matches and `SingleEndpoint`

    Custom routers return a `RouteResult` from `matchroute`. Returning a
    `Matched` directly is enough: wrap the endpoint with
    `SingleEndpoint(ep, method)` as the match's `handlers` value.

    Optional capabilities (safe defaults are provided):
    - `haswsroutes(r::R) → Bool`                   (default: `false`)
    - `ws!(r::R, path; ...)`                         (no default). The endpoint
      callbacks receive `(msg, client)`, `(req, client)`, and `(client)` where
      `client` is a [`WSClient`](@ref)
    - `getwsendpoint(r::R, uri)`                    (default: `nothing`)
    - `matchws(r::R, uri)` → `(endpoint, params)`   (default: exact match with
      empty params; override for parametric WS routes)
    - `length(r::R)`                            (default: `0`)

    The default implementation is `Router` in `router.jl`.

    ## Contract-by-fallback pattern

    The `AbstractRouter` protocol is enforced by *fallback methods*: calling a
    protocol function on an unimplemented router type throws a `MethodError`
    naming the missing method, so a partially-implemented router fails loudly
    instead of silently under-dispatching. Optional capabilities default to
    "not supported" rather than throwing.
"""
abstract type AbstractRouter end

# ── RouteResult — the exhaustive router match (Ciro/Keel-style ADT) ──────────

"""
    RouteResult — outcome of `matchroute`: `Matched`, `NoMatch`,
    `MethodMismatch{allowed}` (carries the route's method bitmask, so 405
    `Allow` needs no secondary lookup), `ParamMismatch` (the path matched a
    typed pattern but a capture failed to parse → 400), or
    `MethodNotImplemented` (an unrecognized method token → 501).
"""
abstract type RouteResult end

"""
    Matched{endpoint,handlers,params} <: RouteResult

A successful route match. `endpoint` is the `Endpoint` for the requested
method, `handlers` carries the route's method information (a `MethodMap`, or
`SingleEndpoint` for routers with one handler), and `params` is the typed
parameter tuple.
"""
struct Matched{E,P,H} <: RouteResult
    endpoint::E
    handlers::H
    params::P
end

"""No route matched the path."""
struct NoMatch <: RouteResult end

"""
    ParamMismatch <: RouteResult

The path structurally matched a parametric route but a typed capture could not
be parsed (`/users/abraham` against `/users/:id::Int`); the dispatch layer
answers 400. Reported only when no other route (including a later pattern or
the `"*"` catch-all) actually serves the path.
"""
struct ParamMismatch <: RouteResult end

"""
    MethodMismatch{allowed::UInt8} <: RouteResult

The path matched but the method isn't registered; `allowed` is a bitmask of
served methods (HEAD is implied by GET). Serialize with
`allow_from_bitmask` for the RFC 9110 §15.5.6 `Allow` header.
"""
struct MethodMismatch <: RouteResult
    allowed::UInt8
end

"""
    MethodNotImplemented <: RouteResult

The request method token is not one this server implements: dispatch answers
`501 Not Implemented` (RFC 9110 §15.6.2) regardless of the path.
"""
struct MethodNotImplemented <: RouteResult end

"""
    SingleEndpoint — minimal "handlers" carrier for custom routers that don't
    track per-method maps. `gethandler`/`getendpoint` answer for exactly the
    one method the endpoint serves.
"""
struct SingleEndpoint{E,S}
    endpoint::E
    method::S
end
getendpoint(se::SingleEndpoint, m::Symbol) = m == se.method ? se.endpoint : nothing
gethandler(se::SingleEndpoint, m::Symbol) =
    m == se.method ? se.endpoint.handler : nothing

# --- Required protocol: throwing fallbacks ---

function route!(router::AbstractRouter, method::Symbol, path::AbstractString,
                handler::Function; kwargs...)
    throw(MethodError(route!, (router, method, path, handler)))
end

function matchroute(router::AbstractRouter, method::Symbol, path::AbstractString)
    throw(MethodError(matchroute, (router, method, path)))
end

# Convenience: methods are lowercase Symbols in the protocol; accept the
# upper/mixed-case String spelling at the (cold) call surface.
matchroute(router::AbstractRouter, method::AbstractString, path::AbstractString) =
    matchroute(router, Symbol(lowercase(String(method))), path)

function hasroute(router::AbstractRouter, path::AbstractString)
    throw(MethodError(hasroute, (router, path)))
end

function gethandler(matched, method::Symbol)
    throw(MethodError(gethandler, (matched, method)))
end

function getendpoint(matched, method::Symbol)
    throw(MethodError(getendpoint, (matched, method)))
end

# Matched exposes the handlers accessors too (introspection + tests).
@inline gethandler(m::Matched, method::Symbol) = gethandler(m.handlers, method)
@inline getendpoint(m::Matched, method::Symbol) = getendpoint(m.handlers, method)

# --- Endpoint invocation protocol (custom-router seam) ---

"""
    invokeendpoint(endpoint, request, params) → Response

Call the matched endpoint's handler with the route parameters. The built-in
`Endpoint` dispatches `handler(req, params...)` (or `handler(req)` when there
are none) — that method lives in `process.jl`, after `Endpoint` is defined.

Custom routers that carry their own endpoint type implement this method (and
[`scopedmiddleware`](@ref)) instead of forcing their endpoints into
`Mongoose.Endpoint`.
"""
function invokeendpoint(ep, ::Request, params)
    throw(MethodError(invokeendpoint, (ep, params)))
end

"""
    scopedmiddleware(endpoint) → Tuple

Scoped middleware owned by a matched endpoint (empty tuple for custom endpoint
types). Paired with [`invokeendpoint`](@ref) for custom routers; the built-in
`Endpoint` stores a captured tuple.
"""
scopedmiddleware(ep) = ()

# --- Optional capabilities: safe defaults ---

"""
    haswsroutes(router) → Bool

Whether the router serves any WebSocket endpoints. Defaults to `false`; the
default `Router` answers `true` once a `ws!` route is registered.
"""
haswsroutes(::AbstractRouter) = false

function ws!(router::AbstractRouter, path::AbstractString; kwargs...)
    throw(MethodError(ws!, (router, path)))
end

# Positional-handler sugar, mirroring the HTTP DSL (`route!(app, :get, path, handler)`).
ws!(router::AbstractRouter, path::AbstractString, handler::Function; kwargs...) =
    ws!(router, path; on_message=handler, kwargs...)

"""
    getwsendpoint(router, uri) → Union{Nothing,WSEndpoint}

Resolve the WebSocket endpoint registered for `uri`, or `nothing` when the
router serves no matching WS route. Defaults to `nothing`.
"""
getwsendpoint(::AbstractRouter, ::AbstractString) = nothing

"""
    matchws(router, uri) → Union{Nothing, Tuple{endpoint, params}}

Optional WebSocket capability: resolve the endpoint serving `uri` together
with its typed route parameters (a `NamedTuple`, empty for exact routes).
Defaults to the exact [`getwsendpoint`](@ref) result; routers with parametric
WebSocket routes override it. `nothing` means "no WebSocket route matches" and
the request falls through to the HTTP pipeline.
"""
function matchws(router::AbstractRouter, uri::AbstractString)
    endpoint = getwsendpoint(router, uri)
    endpoint === nothing && return nothing
    return (endpoint, NamedTuple())
end

Base.length(::AbstractRouter) = 0

# Closed-route profile (AOT/trim): optional; the default is a no-op ("always
# open"), so `start!` can freeze every router without capability checks.
freeze!(router::AbstractRouter) = router
isfrozen(::AbstractRouter) = false

# ── Compiled-dispatch capability (optional) ──────────────────────────────

"""
    getterminal(router, request) → Union{Nothing,Function}

Optional compiled-dispatch capability. A frozen `Router` that compiled its
route table returns a **pre-built terminal** `(req) → Response` for the
request (scoped middleware already fused, handler call statically typed);
`nothing` means "fall back to the generic dispatch path".

This is the contract-by-fallback seam that lets the pipeline skip the
per-request closure/concat allocation when the router is compiled, without
forcing every router implementation to understand compilation.
"""
getterminal(::AbstractRouter, ::Request) = nothing

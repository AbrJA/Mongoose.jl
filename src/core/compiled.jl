"""
    Compiled frozen-route dispatch.

    `freeze!(router)` compiles the closed route table into a
    `CompiledDispatch`. The pipeline then resolves a request through
    `getterminal` (see `interface.jl`) instead of the generic
    `matchroute`/pipeline path, so the hot path:

    - never allocates a per-request closure or `[global; scoped]` concat,
    - never splits the path into a `Vector{String}` (parametric matching walks
      the raw path with byte indices),
    - pre-bakes each route's terminal at freeze time, capturing the handler's
      concrete type so the handler call is statically resolvable,
    - runs parametric matching through a **heterogeneous tuple chain** built by
      folding at freeze time — each route node is a statically-known type, so
      each match/parse step is specialized (bounded-union results, no boxing).

    Semantics are identical to the generic path: exact (fixed) matches win,
    parametric routes resolve in registration order, the `"*"` catch-all is
    the final fallback, missing methods produce 405, and an unparseable typed
    capture produces 400; unrecognized method tokens produce `501 Not
    Implemented`. HEAD prefers an explicit `head!` route and otherwise falls
    back to the GET endpoint (auto-HEAD, RFC 9110 §9.1).
"""

# --- Prebuilt 0-arity terminal: calls a handler with a baked concrete type ---

# Pre-built short-circuit terminals (mirror the generic path's producers).
const TERM_404 = (req) -> Response(Plain, "404 Not Found"; status=404)
const TERM_400 = (req) -> Response(Plain, "400 Bad Request"; status=400)
const TERM_501 = (req) -> Response(Plain, "501 Not Implemented"; status=501)

"""
    Terminal{H} — pre-built terminal for a fixed route / catch-all.

    Captures `handler::H` (the concrete type at freeze time) so
    `t(req)` is a statically-resolvable `handler(req)` call.
"""
struct Terminal{H}
    handler::H
end
(t::Terminal)(req::Request) = t.handler(req)

"""
    ParamCall{H,P} — pre-built parametric handler call.

    `(c)(req, p::P)` splats the statically-typed param tuple, so the handler
    call is statically-resolvable for the route's param signature.
"""
struct ParamCall{H,P}
    handler::H
end
(c::ParamCall{H,P})(req::Request, p::P) where {H,P} = c.handler(req, p...)

"""
    BoundParams{F,P} — request-time binding of params to a baked thunk.

    The parametric action slot holds a `(req, p::P) → Response` thunk (its
    body is static); `BoundParams` binds the concrete match tuple `p` so the
    pipeline can call it as a 0-arity terminal. One small block per request —
    the only per-request allocation on the compiled parametric path.
"""
struct BoundParams{F,P}
    thunk::F
    p::P
end
(b::BoundParams)(req::Request) = b.thunk(req, b.p)

# --- Compile-time action baking ---

# Wrap a terminal in route-scoped middleware at freeze (allocation-free Next).
@inline function _wrap_scoped(inner::F, mws::M)::Function where {F,M<:Tuple}
    isempty(mws) && return inner
    return (req) -> runpipeline(mws, req, inner)
end

# Bake a fixed-route action: concrete handler type captured in `Terminal`.
@inline function _bake_action(ep::Endpoint)::Function
    inner = Terminal{typeof(ep.handler)}(ep.handler)
    return _wrap_scoped((req) -> inner(req), ep.middleware)
end

@inline _bake_slot(::Nothing) = nothing
@inline _bake_slot(ep::Endpoint) = _bake_action(ep)

# HEAD slot: explicit `head!` only. Auto-HEAD falls back to the GET terminal in
# `_compiled_terminal` (two-pass: explicit HEAD wins, else GET serves HEAD).
@inline _bake_head_slot(ep::Endpoint, ::Any) = _bake_action(ep)
@inline _bake_head_slot(::Nothing, ::Any) = nothing

# Bake a parametric action slot at freeze: `PC` is the route's concrete call
# tuple; folding `typeof(handler)` keeps `BoundParams` statically typed.
@inline function _bake_param_slot(ep::Endpoint, ::Type{P})::Function where {P}
    call = ParamCall{typeof(ep.handler), P}(ep.handler)
    plain = (req, p::P) -> call(req, p)
    mws = ep.middleware
    isempty(mws) && return (p::P) -> BoundParams{typeof(plain), P}(plain, p)
    return (p::P) -> BoundParams{ScopedParamCall{P,typeof(plain),typeof(mws)}, P}(
        ScopedParamCall{P,typeof(plain),typeof(mws)}(mws, plain), p)
end
@inline _bake_param_slot(::Nothing, ::Type) = nothing

# Parametric HEAD slot: explicit `head!` only (auto-HEAD uses the GET slot).
@inline _bake_param_head_slot(ep::Endpoint, ::Union{Nothing,Endpoint}, ::Type{P}) where {P} =
    _bake_param_slot(ep, P)
@inline _bake_param_head_slot(::Nothing, ::Union{Nothing,Endpoint}, ::Type) = nothing

# Scoped parametric thunk: runs the route-scoped middleware around the plain
# terminal at request time (middleware list is pre-built per route).
struct ScopedParamCall{P,F,M}
    mws::M
    plain::F
end
(spc::ScopedParamCall{P,F,M})(req::Request, p::P) where {P,F,M} =
    runpipeline(spc.mws, req, BoundParams{typeof(spc.plain), P}(spc.plain, p))

# --- Compiled nodes ---

"""
    CompiledPath — one frozen fixed path: original MethodMap (for
    `matchroute` compatibility) plus 7 pre-baked 0-arity terminals.
"""
struct CompiledPath
    methods::MethodMap
    not_allowed::Function            # (req) -> 405 Response with Allow header
    get::Union{Nothing,Function}
    post::Union{Nothing,Function}
    put::Union{Nothing,Function}
    delete::Union{Nothing,Function}
    patch::Union{Nothing,Function}
    options::Union{Nothing,Function}
    head::Union{Nothing,Function}
end

@inline function _compile_path(fr::FixedRoute)
    mm = fr.handlers
    return CompiledPath(mm, (r) -> _method_not_allowed(method_bitmask(mm)),
        _bake_slot(mm.get), _bake_slot(mm.post), _bake_slot(mm.put),
        _bake_slot(mm.delete), _bake_slot(mm.patch), _bake_slot(mm.options),
        _bake_head_slot(mm.head, mm.get))
end

"""
    CompiledParam{P,N} — one frozen parametric route.

    `route::ParamRoute{P,N}` keeps the pattern + MethodMap (registration-order
    dispatch semantics and `matchroute` compatibility); `ops` is the
    heterogeneous tuple of compiled segment ops (`LitOp`/`CaptureOp`/`WildOp`)
    built at freeze time, making the matcher fully static per route. The 7
    slots hold `(req, p::P) → Response` thunks, bound to request params at
    dispatch time.
"""
struct CompiledParam{P,N}
    route::ParamRoute{P,N}
    ops::Tuple
    not_allowed::Function            # (req) -> 405 Response with Allow header
    get::Union{Nothing,Function}
    post::Union{Nothing,Function}
    put::Union{Nothing,Function}
    delete::Union{Nothing,Function}
    patch::Union{Nothing,Function}
    options::Union{Nothing,Function}
    head::Union{Nothing,Function}
end

# Concrete param tuple at match time: types-as-values; wildcards are String.
@inline _parse_result_type(::Type{String}) = String
@inline _parse_result_type(::Type{T}) where {T} = T
@inline _parse_result_type(::Type{WildcardParam}) = String

@inline function _call_param_type(route::ParamRoute)::Type
    return Tuple{_parse_result_type.(route.param_types)...}
end

@inline function _compile_param(route::ParamRoute{P,N}) where {P,N}
    mm = route.handlers
    PC = _call_param_type(route)
    return CompiledParam{P,N}(route, _build_ops(route.segments),
        (r) -> _method_not_allowed(method_bitmask(mm)),
        _bake_param_slot(mm.get, PC), _bake_param_slot(mm.post, PC),
        _bake_param_slot(mm.put, PC), _bake_param_slot(mm.delete, PC),
        _bake_param_slot(mm.patch, PC), _bake_param_slot(mm.options, PC),
        _bake_param_head_slot(mm.head, mm.get, PC))
end

# Build the heterogeneous route chain by folding (each element keeps its
# concrete type, so `_scan`'s recursion is unrolled and specialized per node).
function _build_chain(routes::Vector{ParamRoute})
    acc = ()
    for route in routes
        acc = (acc..., _compile_param(route))
    end
    return acc
end

"""
    CompiledDispatch <: AbstractCompiledDispatch — frozen route table.

    `fixed` keeps the O(1) exact-match dict (terminals pre-baked);
    `chain` is a statically-typed tuple of `CompiledParam` nodes scanned in
    registration order; `wildcard` is the `"*"` catch-all node.
"""
struct CompiledDispatch <: AbstractCompiledDispatch
    fixed::Dict{String,CompiledPath}
    chain::Tuple
    wildcard::Union{Nothing,CompiledPath}
end

function _compile!(r::Router)
    fixed = Dict{String,CompiledPath}()
    for (path, fr) in r.fixed
        path == "*" && continue
        fixed[path] = _compile_path(fr)
    end
    wild = get(r.fixed, "*", nothing)
    wildcard = wild === nothing ? nothing : _compile_path(wild)
    return CompiledDispatch(fixed, _build_chain(r.param_routes), wildcard)
end

# --- Index-walking path matcher (no Vector{String} split) ---

# Per-segment ops; each CaptureOp parse closure is baked at freeze, so the walk is static.
struct LitOp
    text::String
end
struct CaptureOp{F}
    parse::F
end
struct WildOp end

# Bake a parse closure for param type T (dispatch on Type once, at freeze).
@inline function _make_parser(::Type{String})
    # `s` is an owned String and the span [j0, j1) is char-aligned, so the
    # zero-copy decode fast path applies when the segment is plain.
    return (s, j0, j1) -> decode_path_segment(s, j0, j1 - 1)
end
@inline function _make_parser(::Type{T}) where {T}
    return (s, j0, j1) -> tryparse(T, decode_path_segment(s, j0, j1 - 1))
end

@inline function _seg_op(seg::PatternSegment)
    if seg.T === WildcardParam
        return WildOp()
    elseif seg.is_param
        return CaptureOp(_make_parser(seg.T))
    else
        return LitOp(seg.text)
    end
end

function _build_ops(segs::Vector{PatternSegment})
    ops = ()
    for seg in segs
        ops = (ops..., _seg_op(seg))
    end
    return ops
end

# Next non-empty byte segment as (j0, j1, next_i); no SubString, zero allocation.
@inline function _next_seg(s::AbstractString, i::Int)
    n = ncodeunits(s)
    while i <= n && codeunit(s, i) == UInt8('/')
        i += 1
    end
    i > n && return (0, 0, i)
    j = i
    while j <= n && codeunit(s, j) != UInt8('/')
        j += 1
    end
    return (i, j, j)
end

# Byte-span equality with a literal segment (zero allocation).
@inline function _bytes_eq(s::AbstractString, j0::Int, j1::Int, text::String)::Bool
    (j1 - j0) == ncodeunits(text) || return false
    k = 1
    while j0 < j1
        codeunit(s, j0) == codeunit(text, k) || return false
        j0 += 1
        k += 1
    end
    return true
end

@inline function _only_slashes(s::AbstractString, i::Int)::Bool
    n = ncodeunits(s)
    while i <= n
        codeunit(s, i) == UInt8('/') || return false
        i += 1
    end
    return true
end

# Join the remaining non-empty segments (collapse "//") — matches
# `join(split(..., keepempty=false), "/")` exactly.
@inline function _join_tail(s::AbstractString, i::Int)::String
    n = ncodeunits(s)
    while i <= n && codeunit(s, i) == UInt8('/')
        i += 1
    end
    i > n && return ""
    buf = UInt8[]
    first = true
    while i <= n
        j = i
        while j <= n && codeunit(s, j) != UInt8('/')
            j += 1
        end
        first || push!(buf, UInt8('/'))
        for k in i:(j - 1)
            push!(buf, codeunit(s, k))
        end
        first = false
        i = j
        while i <= n && codeunit(s, i) == UInt8('/')
            i += 1
        end
    end
    return String(buf)
end

# Walk ops building the typed param tuple; `nothing` = no match.
@inline _walk_ops(::Tuple{}, s::AbstractString, i::Int, out) =
    _only_slashes(s, i) ? out : nothing
@inline function _walk_ops(ops::Tuple, s::AbstractString, i::Int, out)
    op = ops[1]
    rest = Base.tail(ops)
    if op isa LitOp
        j0, j1, ni = _next_seg(s, i)
        # j0 == 0 means path exhausted: a literal must not match the end (route aliasing).
        (j0 != 0 && _bytes_eq(s, j0, j1, op.text)) || return nothing
        return _walk_ops(rest, s, ni, out)
    elseif op isa CaptureOp
        j0, j1, ni = _next_seg(s, i)
        j0 == 0 && return nothing
        p = op.parse(s, j0, j1)
        p === nothing && return nothing
        return _walk_ops(rest, s, ni, (out..., p))
    else # WildOp — consumes every remaining segment, marks the path as walked.
        raw = _join_tail(s, i)
        v = decode_path_segment(raw)
        return _walk_ops(rest, s, ncodeunits(s) + 1, (out..., v))
    end
end

@inline function _walk_segs(node::CompiledParam, s::AbstractString)
    return _walk_ops(node.ops, s, 1, ())
end

# (parse_failed, structurally_matched): a failed capture must still walk the
# rest of the pattern (`/users/abraham` vs `/users/:id::Int/posts` → 404).
@inline _walk_ops_parsefail(::Tuple{}, s::AbstractString, i::Int) =
    (false, _only_slashes(s, i))
@inline function _walk_ops_parsefail(ops::Tuple, s::AbstractString, i::Int)
    op = ops[1]
    rest = Base.tail(ops)
    if op isa LitOp
        j0, j1, ni = _next_seg(s, i)
        (j0 != 0 && _bytes_eq(s, j0, j1, op.text)) || return (false, false)
        return _walk_ops_parsefail(rest, s, ni)
    elseif op isa CaptureOp
        j0, j1, ni = _next_seg(s, i)
        j0 == 0 && return (false, false)
        failed = op.parse(s, j0, j1) === nothing
        rest_failed, matched = _walk_ops_parsefail(rest, s, ni)
        return (failed || rest_failed, matched)
    else # WildOp — consumes the remainder, so the path matches structurally
        return _walk_ops_parsefail(rest, s, ncodeunits(s) + 1)
    end
end

# True when the path matches structurally but a capture fails to parse (400).
@inline function _walk_segs_parsefail(node::CompiledParam, s::AbstractString)
    failed, matched = _walk_ops_parsefail(node.ops, s, 1)
    return failed && matched
end

@inline _scan_parsefail(::Tuple{}, clean::AbstractString) = false
@inline function _scan_parsefail(chain::Tuple, clean::AbstractString)
    _walk_segs_parsefail(chain[1], clean) && return true
    return _scan_parsefail(Base.tail(chain), clean)
end

# --- Dispatch through the compiled table ---

# Fixed/catch-all node: method → baked terminal, else 405.
@inline function _action(p::CompiledPath, method::Symbol)::Function
    method === :get     && (t = p.get;     t !== nothing && return t)
    method === :post    && (t = p.post;    t !== nothing && return t)
    method === :put     && (t = p.put;     t !== nothing && return t)
    method === :delete  && (t = p.delete;  t !== nothing && return t)
    method === :patch   && (t = p.patch;   t !== nothing && return t)
    method === :options && (t = p.options; t !== nothing && return t)
    method === :head    && (t = p.head;    t !== nothing && return t)
    return p.not_allowed
end

# Parametric node: bind the matched tuple through the baked terminal factory.
@inline function _param_action(node::CompiledParam, method::Symbol, p)
    method === :get     && (t = node.get;     t !== nothing && return t(p))
    method === :post    && (t = node.post;    t !== nothing && return t(p))
    method === :put     && (t = node.put;     t !== nothing && return t(p))
    method === :delete  && (t = node.delete;  t !== nothing && return t(p))
    method === :patch   && (t = node.patch;   t !== nothing && return t(p))
    method === :options && (t = node.options; t !== nothing && return t(p))
    method === :head    && (t = node.head;    t !== nothing && return t(p))
    return node.not_allowed
end

# Static recursion over the heterogeneous chain (unrolled per node).
@inline _scan(::Tuple{}, method::Symbol, clean::AbstractString) = nothing
@inline function _scan(chain::Tuple, method::Symbol, clean::AbstractString)
    node = chain[1]
    p = _walk_segs(node, clean)
    p === nothing && return _scan(Base.tail(chain), method, clean)
    return _param_action(node, method, p)
end

# Explicit-HEAD scan: first path-matching node that actually carries a `head!`
# slot (skips GET-only matches so an explicit HEAD route later still wins).
@inline _scan_head_explicit(::Tuple{}, clean::AbstractString) = nothing
@inline function _scan_head_explicit(chain::Tuple, clean::AbstractString)
    node = chain[1]
    if node.head !== nothing
        p = _walk_segs(node, clean)
        p === nothing || return node.head(p)
    end
    return _scan_head_explicit(Base.tail(chain), clean)
end

"""
    _compiled_terminal(d, method, clean) → callable

Resolve a frozen request into a pre-built terminal (a `Function` or a
`BoundParams` functor). Fixed paths first, then parametric routes in
registration order, then the `"*"` catch-all; no match yields the pre-built
404 terminal, or 400 when a typed capture failed to parse.
"""
@inline function _compiled_terminal(d::CompiledDispatch, method::Symbol,
                                    clean::AbstractString)
    method === :unknown && return TERM_501
    if method === :head
        # Two-pass auto-HEAD: explicit HEAD endpoint wins; otherwise GET serves
        # HEAD (the response body is suppressed by the core pipeline).
        p = get(d.fixed, clean, nothing)
        if p !== nothing
            p.head !== nothing && return p.head
            return _compiled_terminal(d, :get, clean)
        end
        t = _scan_head_explicit(d.chain, clean)
        t === nothing || return t
        w = d.wildcard
        (w !== nothing && w.head !== nothing) && return w.head
        return _compiled_terminal(d, :get, clean)
    end
    p = get(d.fixed, clean, nothing)
    p !== nothing && return _action(p, method)
    t = _scan(d.chain, method, clean)
    t === nothing || return t
    w = d.wildcard
    w !== nothing && return _action(w, method)
    return _scan_parsefail(d.chain, clean) ? TERM_400 : TERM_404
end

# --- Pipeline entry point ---

function getterminal(r::Router, req::Request)
    c = r.compiled
    c === nothing && return nothing
    return _compiled_terminal(c, _match_method(req.method), stripquery(req.uri))
end

"""
    HTTP Request — transport-agnostic, immutable (except lazy context).

    Constructed from pure Julia types only. The transport adapter layer
    is responsible for converting FFI data into this struct.
"""

"""
    Headers — lightweight wrapper around the parsed header pairs.

    Ownership of the type by Mongoose allows defining `get`/`haskey`
    without committing Base piracy on `Vector{Pair{String,String}}`.
"""
struct Headers
    data::Vector{Pair{String,String}}
    Headers(v::Vector{Pair{String,String}}) = new(v)
    Headers() = new(Pair{String,String}[])
end

# Any of these normalize to `Headers` (see `asheaders`); the plain-vector
# method above stays the zero-copy fast path.
Headers(p::Pair) = asheaders(p)
Headers(kvs::AbstractVector) = asheaders(kvs)
Headers(kvs::Tuple) = asheaders(kvs)

"""
    asheaders(input) → Headers

Normalize accepted header inputs into `Headers`: a `Headers` passes through, a
single `Pair` or a vector/tuple of pairs is converted (string keys/values are
`String`ed; anything else throws `ArgumentError`).
"""
asheaders(h::Headers)::Headers = h
asheaders(::Nothing)::Headers = Headers()
asheaders(kvs::Vector{Pair{String,String}})::Headers = Headers(kvs)
asheaders(p::Pair)::Headers = Headers(Pair{String,String}[_headerpair(p)])

function asheaders(kvs::Union{AbstractVector,Tuple})::Headers
    out = Vector{Pair{String,String}}()
    sizehint!(out, length(kvs))
    for k in kvs
        push!(out, _headerpair(k))
    end
    return Headers(out)
end

_headerpair(p::Pair{<:AbstractString,<:AbstractString}) = String(p.first) => String(p.second)
_headerpair(p) = throw(ArgumentError("headers must be Pairs of strings, got $(typeof(p))"))

@inline Base.:(==)(a::Headers, b::Headers) = a.data == b.data
@inline Base.isempty(h::Headers)   = isempty(h.data)
@inline Base.length(h::Headers)    = length(h.data)
@inline Base.getindex(h::Headers, i::Int) = h.data[i]
@inline Base.getindex(h::Headers, key::String) = get(h, key, nothing)
@inline Base.copy(h::Headers)      = Headers(copy(h.data))
@inline Base.iterate(h::Headers)   = iterate(h.data)
@inline Base.iterate(h::Headers, s) = iterate(h.data, s)

# Ordered lazy views preserving duplicate headers (e.g. Set-Cookie); pairs is uncopied.
@inline Base.keys(h::Headers)   = (kv.first for kv in h.data)
@inline Base.values(h::Headers) = (kv.second for kv in h.data)
@inline Base.pairs(h::Headers)  = h.data

# Mutable helpers (used by middleware and the transport when augmenting
# response headers after construction).
@inline Base.push!(h::Headers, kv::Pair{String,String}) = (push!(h.data, kv); h)
@inline Base.push!(h::Headers, key::AbstractString, value::AbstractString) =
    push!(h, String(key) => String(value))
@inline Base.append!(h::Headers, kvs::AbstractVector{<:Pair{String,String}}) =
    (append!(h.data, kvs); h)

"""
    delete!(headers, key) → Headers

Remove every pair whose name matches `key` case-insensitively.
"""
function Base.delete!(h::Headers, key::AbstractString)
    lkey = lowercase(String(key))
    filter!(p -> lowercase(p.first) != lkey, h.data)
    return h
end

formatheaders(h::Headers)::String = formatheaders(h.data)

# RFC 9110 §5.3: combine repeated field lines with ", " (Cookie uses "; "),
# except Set-Cookie which must stay separate. Fast path: no duplicates → the
# original Headers (no allocation).
function _combine_request_headers(h::Headers)::Headers
    data = h.data
    n = length(data)
    n <= 1 && return h
    has_dup = false
    @inbounds for i in 1:n
        name = data[i].first
        _key_eq(name, "set-cookie") && continue
        for j in 1:(i - 1)
            if _key_eq(data[j].first, name)
                has_dup = true
                break
            end
        end
        has_dup && break
    end
    has_dup || return h
    out = Pair{String,String}[]
    sizehint!(out, n)
    for p in data
        name = p.first
        if _key_eq(name, "set-cookie")
            push!(out, p)
            continue
        end
        joined = false
        for k in eachindex(out)
            if _key_eq(out[k].first, name)
                sep = _key_eq(name, "cookie") ? "; " : ", "
                old = out[k].second
                newval = isempty(old) ? p.second :
                         isempty(p.second) ? old : old * sep * p.second
                out[k] = out[k].first => newval
                joined = true
                break
            end
        end
        joined || push!(out, p)
    end
    return Headers(out)
end

function Base.get(h::Headers, key::AbstractString, default)
    @inbounds for i in eachindex(h.data)
        _key_eq(h.data[i].first, key) && return h.data[i].second
    end
    return default
end

function Base.haskey(h::Headers, key::AbstractString)::Bool
    @inbounds for i in eachindex(h.data)
        _key_eq(h.data[i].first, key) && return true
    end
    return false
end

"""
    Request — Full HTTP request with owned data.

    `query` is parsed lazily: the transport stores the raw query string and
    [`parsequery`](@ref) memoizes the parsed `Dict` on first access, so requests
    that never read the query pay only the raw-string copy (nothing at all when
    there is no query). `context` is allocated on first access the same way.

    `services` is the app's DI registry, attached by `process` before dispatch:
    `S` is `Nothing` when the app registers none, otherwise the concrete
    NamedTuple type — so [`service`](@ref)/[`withservices`](@ref) resolve
    statically (no dict allocation, no dynamic lookup).

    `remote_addr` is the transport-provided peer address (the client's IP as a
    string, or `nothing` when the transport does not supply one — e.g. the
    standalone pipeline or `FakeTransport`-constructed requests).
"""
mutable struct Request{S} <: AbstractRequest
    const method::Symbol
    const uri::String
    const path::String                          # URI without query string (pre-stripped)
    query::Union{Nothing,Dict{String,String}}   # parsed lazily via `parsequery`
    const query_raw::String                     # raw query (no '?'), lazy source
    const headers::Headers
    const body::String
    context::Union{Nothing,Dict{Symbol,Any}}
    services::S                                 # DI, attached by `process`
    const remote_addr::Union{Nothing,String}

    # Primary constructor — all fields explicit
    function Request(method::Symbol, uri::String, path::String,
                     query::Union{Nothing,Dict{String,String}}, query_raw::String,
                     headers::Headers, body::String,
                     context::Union{Nothing,Dict{Symbol,Any}}=nothing,
                     services::S=nothing,
                     remote_addr::Union{Nothing,String}=nothing) where {S<:Union{Nothing,NamedTuple}}
        return new{S}(method, uri, path, query, query_raw, headers, body, context, services, remote_addr)
    end
end

# Rebuild with the concrete registry; the empty case keeps `Request{Nothing}`.
@inline _attach_services(req::Request{Nothing}, ::NamedTuple{(),Tuple{}}) = req
@inline _attach_services(req::Request, services::NamedTuple) =
    Request(req.method, req.uri, req.path, req.query, req.query_raw,
            req.headers, req.body, req.context, services, req.remote_addr)

# Convenience: pre-parsed query (tests, FakeTransport); no raw source needed.
function Request(method::Symbol, uri::String, path::String,
                 query::Union{Nothing,Dict{String,String}}, headers::Headers,
                 body::String, context::Union{Nothing,Dict{Symbol,Any}}=nothing,
                 remote_addr::Union{Nothing,String}=nothing)
    return Request(method, uri, path, query, "", headers, body, context, nothing, remote_addr)
end

# Convenience overload: accept raw pair vectors/tuples and normalize
function Request(method::Symbol, uri::String, path::String,
                 query::Union{Nothing,Dict{String,String}}, headers,
                 body::String, context::Union{Nothing,Dict{Symbol,Any}}=nothing,
                 remote_addr::Union{Nothing,String}=nothing)
    return Request(method, uri, path, query, asheaders(headers), body, context, remote_addr)
end

# Convenience: auto-strip query from uri
function Request(method::Symbol, uri::String,
                 query::Union{Nothing,Dict{String,String}}, headers,
                 body::String, context::Union{Nothing,Dict{Symbol,Any}}=nothing,
                 remote_addr::Union{Nothing,String}=nothing)
    path = _path_of(uri)
    return Request(method, uri, path, query, asheaders(headers), body, context, remote_addr)
end

"""
    parsequery(req) → Dict{String,String}

The request's query parameters, parsed from the raw query on first access and
memoized. Prefer [`query`](@ref) for typed lookups; use this when you need the
whole dict. (The string method [`parsequery(str)`](@ref parsequery) is the
underlying parser.)
"""
@inline function parsequery(req::Request)::Dict{String,String}
    q = req.query
    q !== nothing && return q
    parsed = parsequery(req.query_raw)
    req.query = parsed
    return parsed
end

"""
    Request(; method, uri, query=Dict(), headers=Headers(), body="",
              context=nothing, services=nothing, remote_addr=nothing) → Request

Keyword constructor; `path` is derived from `uri`. Prefer this over the
positional forms for readability.
"""
function Request(; method::Symbol, uri::String,
                 query::Dict{String,String}=Dict{String,String}(),
                 headers=Headers(), body::String="",
                 context::Union{Nothing,Dict{Symbol,Any}}=nothing,
                 services::S=nothing,
                 remote_addr::Union{Nothing,String}=nothing) where {S<:Union{Nothing,NamedTuple}}
    path = _path_of(uri)
    return Request(method, uri, path, query, "", asheaders(headers), body, context, services, remote_addr)
end

function Base.show(io::IO, req::Request)
    n = length(req.headers)
    print(io, "Request(", uppercase(string(req.method)), " ", req.uri,
          ", ", n, n == 1 ? " header" : " headers")
    sizeof(req.body) > 0 && print(io, ", ", sizeof(req.body), "-byte body")
    print(io, ")")
end

"""
    context(req) → Dict{Symbol,Any}

Return the request's per-request context dict, creating it lazily on first access.

# Example
```julia
route!(app, :get, "/") do req
    ctx = context(req)
    ctx[:user_id] = 42
    json(Dict("ok" => true))
end
```
"""
@inline function context(req::Request)
    req.context === nothing && (req.context = Dict{Symbol,Any}())
    return req.context::Dict{Symbol,Any}
end

"""
    parseform(req) → Dict{String,String}

Parse an `application/x-www-form-urlencoded` request body.
"""
function parseform(req::Request)::Dict{String,String}
    ct = get(req.headers, "content-type", "")
    startswith(ct, "application/x-www-form-urlencoded") ||
        throw(UnsupportedMediaTypeError("parseform() requires Content-Type: application/x-www-form-urlencoded, got \"$ct\""))
    return parsequery(req.body)
end

"""
    header(req, name) → Union{String,Nothing}

Look up a request header by name (case-insensitive).
"""
@inline header(req::Request, name::AbstractString) = get(req.headers, name, nothing)

# ── Query parameter helpers ──────────────────────────────────────────────────

"""
    query(req, key) → Union{String, Nothing}
    query(req, key, default) → String
    query(req, key, default::T) → T  (auto-parses to type of default)

Type-safe query parameter access with optional default and auto-parsing.

# Examples
```julia
q = query(req, "q", "")           # String with default
page = query(req, "page", 1)      # Auto-parse to Int
limit = query(req, "limit", 20)   # Auto-parse to Int
flag = query(req, "debug", false) # Auto-parse to Bool
```
"""
@inline function query(req::Request, key::String)::Union{String,Nothing}
    return get(parsequery(req), key, nothing)
end

@inline function query(req::Request, key::String, default::String)::String
    return get(parsequery(req), key, default)
end

@inline function query(req::Request, key::String, default::T)::T where {T<:Integer}
    val = get(parsequery(req), key, nothing)
    val === nothing && return default
    parsed = tryparse(T, val)
    return parsed === nothing ? default : parsed
end

@inline function query(req::Request, key::String, default::T)::T where {T<:AbstractFloat}
    val = get(parsequery(req), key, nothing)
    val === nothing && return default
    parsed = tryparse(T, val)
    return parsed === nothing ? default : parsed
end

@inline function query(req::Request, key::String, default::Bool)::Bool
    val = get(parsequery(req), key, nothing)
    val === nothing && return default
    lv = lowercase(val)
    return lv == "true" || lv == "1" || lv == "yes"
end

# ── Body parsing helpers ─────────────────────────────────────────────────────

"""
    body(req) → String

Return the raw request body.
"""
@inline body(req::Request)::String = req.body

# ── Multipart form data parsing ──────────────────────────────────────────────

"""
    MultipartFile{V<:AbstractVector{UInt8}} — Represents a file uploaded via
    multipart/form-data.

    `data` is typically a zero-copy view (`SubArray`) into the request body
    rather than a copied `Vector{UInt8}`; use `Vector(file.data)` when an owned
    mutable buffer is required.
"""
struct MultipartFile{V<:AbstractVector{UInt8}}
    name::String           # Form field name
    filename::String       # Original filename
    content_type::String   # MIME type
    data::V                # File content (often a view into req.body)
end

Base.show(io::IO, f::MultipartFile) =
    print(io, "MultipartFile(filename=", repr(f.filename), ", ", length(f.data), " bytes)")

"""
    parsemultipart(req) → Dict{String, Union{String, MultipartFile}}

Parse a `multipart/form-data` request body using the strict byte-level parser.
Returns a `Dict` where text fields map to `String` values and uploaded files
map to [`MultipartFile`](@ref) objects. Duplicate field names collapse into the
last part (use [`parsemultipart_parts`](@ref) to preserve order and duplicates).

Parts with an empty `filename=""` (unselected file inputs) are ignored.
Throws `UnsupportedMediaTypeError` (415) when `Content-Type` is missing or not
`multipart/form-data` (checked before parsing), and `BadRequestError` (400) for
a missing/invalid boundary or malformed multipart framing/headers.

# Example
```julia
route!(app, :post, "/upload") do req
    parts = parsemultipart(req)
    file = parts["avatar"]::MultipartFile
    text("Received \$(file.filename) (\$(length(file.data)) bytes)")
end
```
"""
function parsemultipart(req::Request)::Dict{String,Union{String,MultipartFile}}
    result = Dict{String,Union{String,MultipartFile}}()
    for (name, value) in parsemultipart_parts(req)
        result[name] = value
    end
    return result
end

"""
    parsemultipart_parts(req) → Vector{Pair{String, Union{String, MultipartFile}}}

Parse a `multipart/form-data` request body preserving part order and duplicate
field names. Text fields are `String` values; uploaded files (non-empty
`filename`) are [`MultipartFile`](@ref) values. Unselected file inputs
(`filename=""`) are omitted.

The parser is byte-exact (binary data is never stripped or re-encoded), validates
RFC 2046 boundary syntax and delimiters (including the closing boundary), and
requires `Content-Disposition: form-data` with a `name` parameter on every part.
`Content-Type` is checked before parsing: missing/unsupported media types throw
`UnsupportedMediaTypeError` (415); malformed multipart (missing/invalid
boundary, truncated headers/parts, missing closing delimiter) throws
`BadRequestError` (400).

# Example
```julia
route!(app, :post, "/upload") do req
    parts = parsemultipart_parts(req)
    files = [v for (k, v) in parts if k == "file" && v isa MultipartFile]
    length(files) == 1 || throw(BadRequestError("exactly one file required"))
    json((bytes = length(files[1].data),))
end
```
"""
function parsemultipart_parts(req::Request)::Vector{Pair{String,Union{String,MultipartFile}}}
    ct = get(req.headers, "content-type", "")
    _media_type_of(ct) == "multipart/form-data" ||
        throw(UnsupportedMediaTypeError("parsemultipart() requires Content-Type: multipart/form-data, got \"$ct\""))
    _, params = _parse_media_type_header(ct)
    boundary = ""
    has_boundary = false
    for (k, v) in params
        if k == "boundary"
            has_boundary = true
            boundary = v
        end
    end
    (has_boundary && _valid_multipart_boundary(boundary)) ||
        throw(BadRequestError("Missing or invalid multipart boundary in Content-Type header"))
    return _parse_multipart_parts(codeunits(req.body), boundary)
end

# --- Content-Type / Content-Disposition parameter parsing (byte-level) ---

@inline _is_multipart_ows(b::UInt8)::Bool =
    b == UInt8(' ') || b == UInt8('\t')

function _lower_ascii_string(bytes::AbstractVector{UInt8}, lo::Int, hi::Int)::String
    hi < lo && return ""
    out = Vector{UInt8}(undef, hi - lo + 1)
    @inbounds for k in eachindex(out)
        b = bytes[lo + k - 1]
        out[k] = (UInt8('A') <= b <= UInt8('Z')) ? b + 0x20 : b
    end
    return String(out)
end

# Media type (lowercase, OWS-trimmed) before the first ';'. Never throws.
function _media_type_of(ct::AbstractString)::String
    bytes = codeunits(ct)
    n = length(bytes)
    i = 1
    @inbounds while i <= n && _is_multipart_ows(bytes[i])
        i += 1
    end
    j = i
    @inbounds while j <= n && bytes[j] != UInt8(';')
        j += 1
    end
    k = j - 1
    @inbounds while k >= i && _is_multipart_ows(bytes[k])
        k -= 1
    end
    k < i && return ""
    return _lower_ascii_string(bytes, i, k)
end

function _read_param_value(bytes::AbstractVector{UInt8}, i::Int, hi::Int)::Tuple{Vector{UInt8},Int}
    i > hi && throw(BadRequestError("Missing parameter value"))
    val = UInt8[]
    if bytes[i] == UInt8('"')
        i += 1
        closed = false
        while i <= hi
            b = bytes[i]
            if b == UInt8('"')
                closed = true
                i += 1
                break
            elseif b == UInt8('\\')
                i += 1
                i > hi && throw(BadRequestError("Unterminated quoted parameter"))
                b2 = bytes[i]
                (b2 == 0x0d || b2 == 0x0a) &&
                    throw(BadRequestError("Invalid quoted parameter"))
                push!(val, b2)
                i += 1
            else
                (b == 0x0d || b == 0x0a) &&
                    throw(BadRequestError("Invalid quoted parameter"))
                push!(val, b)
                i += 1
            end
        end
        closed || throw(BadRequestError("Unterminated quoted parameter"))
    else
        vstart = i
        while i <= hi && bytes[i] != UInt8(';') && !_is_multipart_ows(bytes[i])
            b = bytes[i]
            (b < 0x21 || b == 0x7f || b == UInt8('"') || b == UInt8('\\')) &&
                throw(BadRequestError("Malformed parameter value"))
            push!(val, b)
            i += 1
        end
        i == vstart && throw(BadRequestError("Missing parameter value"))
    end
    return val, i
end

function _parse_media_type_header(ct::AbstractString)::Tuple{String,Vector{Pair{String,String}}}
    media = _media_type_of(ct)
    bytes = codeunits(ct)
    n = length(bytes)
    i = 1
    while i <= n && bytes[i] != UInt8(';')
        i += 1
    end
    params = Pair{String,String}[]
    while i <= n
        i += 1  # consume ';'
        while i <= n && _is_multipart_ows(bytes[i])
            i += 1
        end
        i > n && break
        pstart = i
        while i <= n && _is_tchar(bytes[i])
            i += 1
        end
        i == pstart && throw(BadRequestError("Malformed Content-Type parameter"))
        pname = _lower_ascii_string(bytes, pstart, i - 1)
        while i <= n && _is_multipart_ows(bytes[i])
            i += 1
        end
        (i <= n && bytes[i] == UInt8('=')) ||
            throw(BadRequestError("Malformed Content-Type parameter"))
        i += 1
        while i <= n && _is_multipart_ows(bytes[i])
            i += 1
        end
        val, i = _read_param_value(bytes, i, n)
        while i <= n && _is_multipart_ows(bytes[i])
            i += 1
        end
        (i > n || bytes[i] == UInt8(';')) ||
            throw(BadRequestError("Malformed Content-Type parameter"))
        push!(params, pname => String(val))
    end
    return media, params
end

# Compatibility/internal helper used by the robustness fuzz test: never throws.
function _extract_boundary(ct::String)::String
    try
        _, params = _parse_media_type_header(ct)
        for (k, v) in params
            k == "boundary" && return v
        end
    catch
    end
    return ""
end

# RFC 2046 §5.1.1 boundary: bchars, 1..70 bytes, not ending in space.
function _valid_multipart_boundary(b::String)::Bool
    n = ncodeunits(b)
    (1 <= n <= 70) || return false
    bytes = codeunits(b)
    bytes[n] == UInt8(' ') && return false
    @inbounds for i in 1:n
        c = bytes[i]
        ok = (UInt8('0') <= c <= UInt8('9')) || (UInt8('A') <= c <= UInt8('Z')) ||
             (UInt8('a') <= c <= UInt8('z')) || c == UInt8('\'') ||
             c == UInt8('(') || c == UInt8(')') || c == UInt8('+') ||
             c == UInt8('_') || c == UInt8(',') || c == UInt8('-') ||
             c == UInt8('.') || c == UInt8('/') || c == UInt8(':') ||
             c == UInt8('=') || c == UInt8('?') || c == UInt8(' ')
        ok || return false
    end
    return true
end

function _parse_content_disposition(bytes::AbstractVector{UInt8}, start::Int, stop::Int)
    lo, hi = start, stop
    while lo <= hi && _is_multipart_ows(bytes[lo])
        lo += 1
    end
    while hi >= lo && _is_multipart_ows(bytes[hi])
        hi -= 1
    end
    lo <= hi || throw(BadRequestError("Malformed multipart Content-Disposition"))
    i = lo
    tstart = i
    while i <= hi && _is_tchar(bytes[i])
        i += 1
    end
    i == tstart && throw(BadRequestError("Malformed multipart Content-Disposition"))
    _lower_ascii_string(bytes, tstart, i - 1) == "form-data" ||
        throw(BadRequestError("Multipart part Content-Disposition must be form-data"))
    has_name = false
    name = ""
    has_filename = false
    filename = ""
    while i <= hi
        while i <= hi && _is_multipart_ows(bytes[i])
            i += 1
        end
        i > hi && break
        bytes[i] == UInt8(';') ||
            throw(BadRequestError("Malformed multipart Content-Disposition"))
        i += 1
        while i <= hi && _is_multipart_ows(bytes[i])
            i += 1
        end
        i > hi && break
        pstart = i
        while i <= hi && _is_tchar(bytes[i])
            i += 1
        end
        i == pstart && throw(BadRequestError("Malformed multipart Content-Disposition"))
        pname = _lower_ascii_string(bytes, pstart, i - 1)
        while i <= hi && _is_multipart_ows(bytes[i])
            i += 1
        end
        (i <= hi && bytes[i] == UInt8('=')) ||
            throw(BadRequestError("Malformed multipart Content-Disposition"))
        i += 1
        while i <= hi && _is_multipart_ows(bytes[i])
            i += 1
        end
        val, i = _read_param_value(bytes, i, hi)
        if pname == "name"
            has_name = true
            name = String(val)
        elseif pname == "filename"
            has_filename = true
            filename = String(val)
        end
    end
    has_name || throw(BadRequestError("Multipart part Content-Disposition missing name"))
    return name, has_filename, filename
end

function _parse_part_headers(bytes::AbstractVector{UInt8}, start::Int, stop::Int)
    cd_seen = false
    name = ""
    has_filename = false
    filename = ""
    content_type = "application/octet-stream"
    i = start
    while i <= stop
        line_end = i
        while line_end <= stop
            if bytes[line_end] == UInt8('\r') && line_end + 1 <= stop &&
               bytes[line_end + 1] == UInt8('\n')
                break
            end
            line_end += 1
        end
        if line_end <= stop
            lstop = line_end - 1
            next_i = line_end + 2
        else
            lstop = stop
            next_i = stop + 1
        end
        i > lstop && throw(BadRequestError("Malformed multipart part header"))
        colon = 0
        k = i
        while k <= lstop
            if bytes[k] == UInt8(':')
                colon = k
                break
            end
            k += 1
        end
        colon == 0 && throw(BadRequestError("Malformed multipart part header"))
        hn_end = colon - 1
        hn_end < i && throw(BadRequestError("Malformed multipart part header"))
        for q in i:hn_end
            _is_tchar(bytes[q]) || throw(BadRequestError("Malformed multipart part header"))
        end
        hname = _lower_ascii_string(bytes, i, hn_end)
        vstart = colon + 1
        vend = lstop
        while vstart <= vend && _is_multipart_ows(bytes[vstart])
            vstart += 1
        end
        while vend >= vstart && _is_multipart_ows(bytes[vend])
            vend -= 1
        end
        for q in vstart:vend
            b = bytes[q]
            (b == 0x0d || b == 0x0a || b == 0x00) &&
                throw(BadRequestError("Malformed multipart part header"))
        end
        if hname == "content-disposition"
            cd_seen && throw(BadRequestError("Duplicate multipart Content-Disposition header"))
            name, has_filename, filename = _parse_content_disposition(bytes, vstart, vend)
            cd_seen = true
        elseif hname == "content-type"
            content_type = vstart <= vend ? String(bytes[vstart:vend]) : ""
        end
        i = next_i
    end
    cd_seen || throw(BadRequestError("Multipart part missing Content-Disposition header"))
    return name, has_filename, filename, content_type
end

# --- Byte-level multipart framing (RFC 2046 §5.1.1 / RFC 7578) ---

@inline function _delimiter_at(bytes::AbstractVector{UInt8}, i::Int,
                               boundary::AbstractVector{UInt8})::Tuple{UInt8,Int}
    n = length(bytes)
    m = length(boundary)
    (i + m + 1 <= n) || return (0, 0)
    (bytes[i] == UInt8('-') && bytes[i + 1] == UInt8('-')) || return (0, 0)
    @inbounds for k in 1:m
        bytes[i + 1 + k] == boundary[k] || return (0, 0)
    end
    j = i + 2 + m
    # closing delimiter: --boundary-- [LWSP] (end | CRLF epilogue)
    if j + 1 <= n && bytes[j] == UInt8('-') && bytes[j + 1] == UInt8('-')
        k = j + 2
        while k <= n && _is_multipart_ows(bytes[k])
            k += 1
        end
        k > n && return (2, n + 1)
        if k + 1 <= n && bytes[k] == UInt8('\r') && bytes[k + 1] == UInt8('\n')
            return (2, n + 1)  # epilogue ignored
        end
        return (0, 0)
    end
    # regular delimiter: --boundary [LWSP] CRLF
    k = j
    while k <= n && _is_multipart_ows(bytes[k])
        k += 1
    end
    if k + 1 <= n && bytes[k] == UInt8('\r') && bytes[k + 1] == UInt8('\n')
        return (1, k + 2)
    end
    return (0, 0)
end

# Find the next delimiter at/after `line_start` (start of current line).
function _find_delimiter(bytes::AbstractVector{UInt8}, line_start::Int,
                         boundary::AbstractVector{UInt8})
    n = length(bytes)
    if line_start <= n
        kind, after = _delimiter_at(bytes, line_start, boundary)
        kind == 0 || return (line_start, kind, after)
    end
    i = findnext(==(UInt8('\r')), bytes, line_start)
    while i !== nothing
        if i + 1 <= n && bytes[i + 1] == UInt8('\n')
            j = i + 2
            if j + 1 <= n && bytes[j] == UInt8('-') && bytes[j + 1] == UInt8('-')
                kind, after = _delimiter_at(bytes, j, boundary)
                kind == 0 || return (j, kind, after)
            end
            i = findnext(==(UInt8('\r')), bytes, i + 2)
        else
            i = findnext(==(UInt8('\r')), bytes, i + 1)
        end
    end
    return nothing
end

function _find_header_end(bytes::AbstractVector{UInt8}, start::Int)
    n = length(bytes)
    i = findnext(==(UInt8('\r')), bytes, start)
    while i !== nothing
        if i + 3 <= n && bytes[i + 1] == UInt8('\n') &&
           bytes[i + 2] == UInt8('\r') && bytes[i + 3] == UInt8('\n')
            return i
        end
        i = findnext(==(UInt8('\r')), bytes, i + 1)
    end
    return nothing
end

function _parse_multipart_parts(data::AbstractVector{UInt8}, boundary::String)::Vector{Pair{String,Union{String,MultipartFile}}}
    bbytes = codeunits(boundary)
    n = length(data)
    n == 0 && throw(BadRequestError("Empty multipart body"))
    first_delim = _find_delimiter(data, 1, bbytes)
    first_delim === nothing && throw(BadRequestError("Multipart boundary not found"))
    _, first_kind, after = first_delim
    parts = Pair{String,Union{String,MultipartFile}}[]
    first_kind == 2 && return parts
    pos = after
    while true
        pos <= n || throw(BadRequestError("Truncated multipart body"))
        hpos = _find_header_end(data, pos)
        hpos === nothing && throw(BadRequestError("Malformed multipart part headers"))
        hpos == pos && throw(BadRequestError("Missing multipart part headers"))
        name, has_filename, filename, content_type =
            _parse_part_headers(data, pos, hpos - 1)
        body_start = hpos + 4
        delim = _find_delimiter(data, body_start, bbytes)
        delim === nothing && throw(BadRequestError("Missing multipart closing boundary"))
        di, dkind, after = delim
        if di == body_start
            body_end = body_start - 1
        else
            di >= body_start + 2 || throw(BadRequestError("Malformed multipart delimiter"))
            body_end = di - 3
        end
        # Unselected file inputs (filename="") are ignored; all other parts are
        # preserved in order (duplicates included).
        if !(has_filename && isempty(filename))
            if has_filename
                file_data = view(data, body_start:body_end)
                push!(parts, Pair{String,Union{String,MultipartFile}}(name,
                    MultipartFile(name, filename, content_type, file_data)))
            else
                value = body_end >= body_start ?
                    String(data[body_start:body_end]) : ""
                push!(parts, Pair{String,Union{String,MultipartFile}}(name, value))
            end
        end
        dkind == 2 && break
        pos = after
    end
    return parts
end

# Compatibility wrapper for internal callers/tests: ordered parser → Dict.
function _parse_multipart(data::AbstractVector{UInt8}, boundary::String)::Dict{String,Union{String,MultipartFile}}
    _valid_multipart_boundary(boundary) ||
        throw(BadRequestError("Invalid multipart boundary"))
    result = Dict{String,Union{String,MultipartFile}}()
    for (name, value) in _parse_multipart_parts(data, boundary)
        result[name] = value
    end
    return result
end

"""
    Transport adapter — converts Mongoose C FFI types into pure-Julia Request objects.

    This is the ONLY place where FFI structs cross into the application layer.
    Everything above this layer works with pure Julia types exclusively.
"""

"""
    adapt_request(msg::MgHttpMessage) → Request

Convert a Mongoose C HTTP message into a transport-agnostic Request.
This is the single point of FFI→Julia boundary crossing for requests.
"""
function adapt_request(msg::MgHttpMessage;
                       remote_addr::Union{Nothing,String}=nothing)::Request
    method = parse_method(msg.method)
    uri = to_string(msg.uri)
    headers = _adapted_headers(msg)
    body = body_of(msg)
    path = Kernel._path_of(uri)
    # Query is parsed lazily from the raw string on first access.
    return Request(method, uri, path, nothing, to_string(msg.query),
                   headers, body, nothing, nothing, remote_addr)
end

"""
    adapt_request(msg::MgHttpMessage, method::Symbol, uri::String; remote_addr=nothing) → Request

Fast-path adapter reusing pre-extracted method and URI (avoids redundant C→Julia conversion).
"""
function adapt_request(msg::MgHttpMessage, method::Symbol, uri::String;
                       remote_addr::Union{Nothing,String}=nothing)::Request
    headers = _adapted_headers(msg)
    body = body_of(msg)
    path = Kernel._path_of(uri)
    return Request(method, uri, path, nothing, to_string(msg.query),
                   headers, body, nothing, nothing, remote_addr)
end

# --- Request header normalization (RFC 9110 §5.3) / absolute-form Host ---

@inline function _adapted_headers(msg::MgHttpMessage)::Headers
    headers = Kernel._combine_request_headers(parse_headers(msg))
    authority = _absolute_authority(msg)
    return authority === nothing ? headers : _with_host(headers, authority)
end

@inline function _prefix_ci(buf::Ptr{UInt8}, len::Int, prefix::String)::Bool
    ncodeunits(prefix) <= len || return false
    @inbounds for k in 1:ncodeunits(prefix)
        b = unsafe_load(buf, k)
        l = (UInt8('A') <= b <= UInt8('Z')) ? b + UInt8(0x20) : b
        l == codeunit(prefix, k) || return false
    end
    return true
end

# RFC 9112 §3.2.2: absolute-form target authority (http/https URI).
@inline function _absolute_authority(msg::MgHttpMessage)::Union{Nothing,String}
    u = msg.uri
    len = Int(u.len)
    (u.buf == C_NULL || len < 8) && return nothing
    buf = u.buf
    off = _prefix_ci(buf, len, "http://") ? 8 :
          _prefix_ci(buf, len, "https://") ? 9 : 0
    off == 0 && return nothing
    i = off
    while i <= len
        b = unsafe_load(buf, i)
        (b == UInt8('/') || b == UInt8('?')) && break
        i += 1
    end
    i > off || return nothing
    return unsafe_string(buf + off - 1, i - off)
end

function _with_host(headers::Headers, authority::String)::Headers
    out = Pair{String,String}[]
    sizehint!(out, length(headers.data) + 1)
    replaced = false
    for p in headers.data
        if Kernel._key_eq(p.first, "host")
            if !replaced
                push!(out, "host" => authority)
                replaced = true
            end
        else
            push!(out, p)
        end
    end
    replaced || push!(out, "host" => authority)
    return Headers(out)
end

# --- Request body extraction ---

# Mongoose de-chunks in place before MG_EV_HTTP_MSG; never decode msg.body
# again (double decode is a parser differential).
@inline body_of(msg::MgHttpMessage)::String = to_string(msg.body)

# --- Remote address (peer IP for per-client rate limiting, logs, …) ---

"""
    remote_addr_of(conn::MgConnection) → Union{Nothing,String}

Resolve the peer's bare IP (host only, port stripped). The port is
deliberately excluded so rate-limit buckets key on the client host, not on the
ephemeral TCP port each connection binds.
"""
@inline remote_addr_of(conn::MgConnection)::Union{Nothing,String} =
    mgjl_conn_get_remote_ip(conn)

"""
    cached_remote_addr(server, conn) → Union{Nothing,String}

Peer IP formatted once per connection (the formatting allocates a String) and
cached until `MG_EV_CLOSE`. Poll-thread only.
"""
@inline function cached_remote_addr(server::AbstractServer, conn::MgConnection)::Union{Nothing,String}
    cached = get(server.runtime.conn_addr, conn, nothing)
    cached !== nothing && return isempty(cached) ? nothing : cached
    addr = remote_addr_of(conn)
    server.runtime.conn_addr[conn] = addr === nothing ? "" : addr
    return addr
end

# --- Internal conversion helpers ---

@inline function to_string(str::MgStr)::String
    (str.buf == C_NULL || str.len == 0) && return ""
    return unsafe_string(str.buf, str.len)
end

# Method tokens are case-sensitive (RFC 9110 §9.1); byte compare, zero allocation.
const _METHODS = (("GET", :get), ("POST", :post), ("PUT", :put),
                  ("DELETE", :delete), ("PATCH", :patch),
                  ("OPTIONS", :options), ("HEAD", :head))

"""
    parse_method(str::MgStr) → Symbol

Convert the C method string to a lowercase `Symbol`; unknown methods return
`:unknown`, which dispatch answers with `405` (served path, with the `Allow`
set) or `404` (unserved path) — never an error status.
"""
@inline function parse_method(str::MgStr)::Symbol
    len = Int(str.len)
    (str.buf == C_NULL || len == 0) && return :unknown
    buf = str.buf
    for (name, sym) in _METHODS
        Kernel.bytesequal(buf, len, name) && return sym
    end
    return :unknown
end

"""
    parse_headers(msg::MgHttpMessage) → Headers

Extract and normalize headers from C struct. Names are lowercased in a single pass.
"""
function parse_headers(msg::MgHttpMessage)::Headers
    # Count first so the vector is allocated exactly (requests typically carry
    # 2–6 headers; the old sizehint(12) over-allocated every request).
    n = 0
    for h in msg.headers
        (h.name.buf == C_NULL || h.name.len == 0) && break
        (h.val.buf != C_NULL && h.val.len > 0) && (n += 1)
    end
    pairs = Vector{Pair{String,String}}(undef, n)
    i = 0
    for h in msg.headers
        (h.name.buf == C_NULL || h.name.len == 0) && break
        if h.val.buf != C_NULL && h.val.len > 0
            i += 1
            @inbounds pairs[i] = lowercase_string(h.name) => to_string(h.val)
        end
    end
    return Headers(pairs)
end

"""
    lowercase_string(str::MgStr) → String

Single-pass lowercase + string allocation from C data. Avoids double allocation
of `lowercase(unsafe_string(...))`.
"""
@inline function lowercase_string(str::MgStr)::String
    len = Int(str.len)
    buf = Vector{UInt8}(undef, len)
    src = str.buf
    @inbounds for i in 1:len
        buf[i] = Kernel.to_lower(unsafe_load(src, i))
    end
    return String(buf)
end

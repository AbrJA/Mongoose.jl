"""
    HTTP event handler — the hot path from C event → Request → Response → send.

    The dispatch pipeline itself (`process`, `dispatch_to_handler`,
    `errorresponse`) lives in `Kernel`; this file binds it to the
    transport/server.
"""

# --- Connection sweeps (poll thread only) ---

"""
    conn_sweep!(server)

Close connections that connected but never delivered a complete request
(slowloris defense). Bounded by `header_timeout_ms`; no-op when disabled.
"""
function conn_sweep!(server::AbstractServer)
    conns = server.runtime.conns
    isempty(conns) && return nothing
    hdr_ms = server.config.header_timeout_ms
    body_ms = server.config.body_timeout_ms
    (hdr_ms <= 0 && body_ms <= 0) && return nothing
    now = time_ns()
    stale = server.runtime.scratch_stale
    if hdr_ms > 0
        timeout = UInt64(hdr_ms) * UInt64(1_000_000)
        empty!(stale)
        for (c, st) in conns
            t = st.headers_ns
            (t != 0 && now > t && (now - t) > timeout) && push!(stale, c)
        end
        for c in stale
            mgjl_conn_error(c, "header timeout")
        end
    end
    if body_ms > 0
        timeout = UInt64(body_ms) * UInt64(1_000_000)
        empty!(stale)
        for (c, st) in conns
            t = st.body_ns
            (t != 0 && now > t && (now - t) > timeout) && push!(stale, c)
        end
        for c in stale
            mgjl_conn_error(c, "body timeout")
        end
    end
    return nothing
end

"""
    on_headers(server, conn, ev_data)

`MG_EV_HTTP_HDRS` fires once the request headers are complete, even if the
body is still arriving. Two jobs:

1. Slowloris bookkeeping: drop the connection from the header-timeout watch,
   so a slow upload longer than `header_timeout_ms` is not killed mid-body.
2. Reject a message carrying BOTH `Content-Length` and `Transfer-Encoding`
   (RFC 9112 §6.1): front-ends may frame it differently than this server, so
   it is a request-smuggling vector. Mongoose still dispatches the message
   after HDRS, so a reply here would race the real handler; the connection is
   dropped instead (`mgjl_conn_error`).
"""
function on_headers(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid})
    st = _conn_state!(server, conn)
    st.headers_ns = UInt64(0)
    # HDRS fires every poll while a body pends; body_ns doubles as processed-marker.
    st.body_ns != 0 && return nothing

    if mg_http_get_header_ptr(ev_data, "Content-Length") != C_NULL &&
       mg_http_get_header_ptr(ev_data, "Transfer-Encoding") != C_NULL
        mgjl_conn_error(conn, "Content-Length with Transfer-Encoding")
        return nothing
    end

    # RFC 9110 §10.1.1: answer `Expect: 100-continue` so clients send the body
    # without waiting for a timeout (mongoose emits no interim response).
    expect_ptr = mg_http_get_header_ptr(ev_data, "Expect")
    if expect_ptr != C_NULL
        expect = _mg_header_value(expect_ptr)
        has_body = mg_http_get_header_ptr(ev_data, "Content-Length") != C_NULL ||
                   mg_http_get_header_ptr(ev_data, "Transfer-Encoding") != C_NULL
        if has_body && Kernel._has_token(expect, "100-continue")
            mg_send(conn, _CONTINUE_100_BYTES)
        end
    end

    st.body_ns = time_ns()
    return nothing
end

const _CONTINUE_100_BYTES = collect(codeunits("HTTP/1.1 100 Continue\r\n\r\n"))

@inline function _mg_header_value(ptr::Ptr{MgStr})::String
    s = unsafe_load(ptr)
    (s.buf == C_NULL || s.len == 0) && return ""
    return unsafe_string(s.buf, Int(s.len))
end

# Copy-on-write: errorresponse may return shared DEFAULT_* responses.
@inline function _add_header_once(res::Response, key::String, value::String)::Response
    get(res.headers, key, nothing) === nothing || return res
    h = copy(res.headers)
    push!(h, key => value)
    return Kernel._unchecked_response(res.status, h, res.body)
end

# --- Request ID resolution ---

# Transport hot path: client-supplied sanitized String or the internal sequence
# number (UInt64). The header block writes digits directly, avoiding a String
# allocation per request.
@inline function _resolve_rid(server::AbstractServer,
                              client_id::Union{Nothing,String})::Union{String,UInt64}
    if client_id !== nothing
        safe = Kernel.sanitize_header_value(client_id)
        !isempty(safe) && return safe
    end
    return Threads.atomic_add!(server.runtime.id_seq, UInt64(1)) + UInt64(1)
end

@inline _resolve_rid(req::Request, server::AbstractServer) =
    _resolve_rid(server, get(req.headers, "x-request-id", nothing))

@inline function resolve_request_id(server::AbstractServer,
                                    client_id::Union{Nothing,String})::String
    rid = _resolve_rid(server, client_id)
    return rid isa String ? rid : string(rid)
end

@inline resolve_request_id(req::Request, server::AbstractServer)::String =
    resolve_request_id(server, get(req.headers, "x-request-id", nothing))

# --- Connection: close echo (RFC 7230 §6.3) ---

# Mongoose closes on request `Connection: close` but does not echo it; echo
# the header so pooling clients do not reuse a dead socket.

@inline conn_close_requested(req::Request)::Bool =
    Kernel._has_token(get(req.headers, "connection", ""), "close")

# True when the response needs `Connection: close` echoed from the request
# (and carries no Connection header of its own). The hot paths write this
# header directly in `_header_block` instead of rebuilding the headers vector.
@inline function _close_echo_flag(res::Response, req::Request)::Bool
    return conn_close_requested(req) && get(res.headers, "connection", nothing) === nothing
end

@inline function _echo_conn_close!(res, req::Request)
    if res isa Response && _close_echo_flag(res, req)
        return _add_header_once(res, "Connection", "close")
    end
    return res
end

# --- Shared preprocessing ---

# Case-insensitive header-name match against a lowercase ASCII token.
@inline function _header_name_is(buf::Ptr{UInt8}, len::Int, lname::String)::Bool
    len == ncodeunits(lname) || return false
    @inbounds for i in 1:len
        Kernel.to_lower(unsafe_load(buf, i)) == codeunit(lname, i) || return false
    end
    return true
end

@inline function _is_http11(msg::MgHttpMessage)::Bool
    p = msg_proto(msg)
    return p.buf != C_NULL && Kernel.bytesequal(p.buf, Int(p.len), "HTTP/1.1")
end

@inline function _is_http10(msg::MgHttpMessage)::Bool
    p = msg_proto(msg)
    return p.buf != C_NULL && Kernel.bytesequal(p.buf, Int(p.len), "HTTP/1.0")
end

# Pointer-backed byte view for Host header validation (zero allocation).
struct _AuthorityBytes
    buf::Ptr{UInt8}
    len::Int
end
@inline Base.length(a::_AuthorityBytes) = a.len
@inline Base.getindex(a::_AuthorityBytes, i::Int) = unsafe_load(a.buf, i)

@inline _is_hex_byte(b::UInt8)::Bool =
    (UInt8('0') <= b <= UInt8('9')) || (UInt8('a') <= b <= UInt8('f')) ||
    (UInt8('A') <= b <= UInt8('F'))

@inline function _is_reg_name_byte(b::UInt8)::Bool
    return (UInt8('0') <= b <= UInt8('9')) || (UInt8('A') <= b <= UInt8('Z')) ||
           (UInt8('a') <= b <= UInt8('z')) ||
           b == UInt8('-') || b == UInt8('.') || b == UInt8('_') || b == UInt8('~') ||
           b == UInt8('!') || b == UInt8('$') || b == UInt8('&') || b == UInt8('\'') ||
           b == UInt8('(') || b == UInt8(')') || b == UInt8('*') || b == UInt8('+') ||
           b == UInt8(',') || b == UInt8(';') || b == UInt8('=')
end

function _valid_reg_name(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    i = lo
    while i <= hi
        b = bytes[i]
        if b == UInt8('%')
            (i + 2 <= hi && _is_hex_byte(bytes[i + 1]) && _is_hex_byte(bytes[i + 2])) ||
                return false
            i += 3
        elseif _is_reg_name_byte(b)
            i += 1
        else
            return false
        end
    end
    return true
end

@inline function _is_unreserved_byte(b::UInt8)::Bool
    return (UInt8('0') <= b <= UInt8('9')) || (UInt8('A') <= b <= UInt8('Z')) ||
           (UInt8('a') <= b <= UInt8('z')) || b == UInt8('-') ||
           b == UInt8('.') || b == UInt8('_') || b == UInt8('~')
end

function _valid_ipv4_tail(bytes, lo::Int, hi::Int)::Bool
    i = lo
    for octet in 1:4
        start = i
        val = 0
        digits = 0
        while i <= hi
            b = bytes[i]
            (UInt8('0') <= b <= UInt8('9')) || break
            digits += 1
            digits > 3 && return false
            val = val * 10 + Int(b - UInt8('0'))
            i += 1
        end
        digits >= 1 || return false
        (digits > 1 && bytes[start] == UInt8('0')) && return false
        val <= 255 || return false
        if octet < 4
            (i <= hi && bytes[i] == UInt8('.')) || return false
            i += 1
        end
    end
    return i > hi
end

# Count 16-bit groups in one side of an IPv6 address, or -1 if malformed.
function _valid_ipv6_side(bytes, lo::Int, hi::Int, allow_v4::Bool)::Int
    lo > hi && return 0
    count = 0
    i = lo
    while i <= hi
        fstart = i
        has_dot = false
        while i <= hi && bytes[i] != UInt8(':')
            bytes[i] == UInt8('.') && (has_dot = true)
            i += 1
        end
        fend = i - 1
        fend >= fstart || return -1
        if has_dot
            (allow_v4 && i > hi) || return -1
            _valid_ipv4_tail(bytes, fstart, fend) || return -1
            count += 2
        else
            (fend - fstart + 1) <= 4 || return -1
            for k in fstart:fend
                _is_hex_byte(bytes[k]) || return -1
            end
            count += 1
        end
        count > 8 && return -1
        if i <= hi
            i += 1  # consume ':'
            i > hi && return -1
        end
    end
    return count
end

# RFC 4291 IPv6 syntax: at most one "::" compressing ≥1 group, or 8 groups;
# IPv4 tail only at the end; zone IDs handled separately.
function _valid_ipv6_address(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    comp = 0
    i = lo
    while i < hi
        if bytes[i] == UInt8(':') && bytes[i + 1] == UInt8(':')
            comp == 0 || return false
            comp = i
            i += 2
        else
            i += 1
        end
    end
    if comp == 0
        return _valid_ipv6_side(bytes, lo, hi, true) == 8
    end
    left = _valid_ipv6_side(bytes, lo, comp - 1, false)
    left >= 0 || return false
    right = _valid_ipv6_side(bytes, comp + 2, hi, true)
    right >= 0 || return false
    return left + right < 8
end

function _valid_zone_id(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    bytes[lo] == UInt8('%') || return false
    i = lo + 1
    i <= hi || return false
    if i + 1 <= hi && bytes[i] == UInt8('2') && bytes[i + 1] == UInt8('5')
        i += 2
    end
    i <= hi || return false
    while i <= hi
        b = bytes[i]
        if b == UInt8('%')
            (i + 2 <= hi && _is_hex_byte(bytes[i + 1]) && _is_hex_byte(bytes[i + 2])) ||
                return false
            i += 3
        elseif _is_unreserved_byte(b)
            i += 1
        else
            return false
        end
    end
    return true
end

function _valid_ipv6_literal(bytes, lo::Int, hi::Int)::Bool
    pct = 0
    i = lo
    while i <= hi
        if bytes[i] == UInt8('%')
            pct = i
            break
        end
        i += 1
    end
    if pct != 0
        _valid_ipv6_address(bytes, lo, pct - 1) || return false
        return _valid_zone_id(bytes, pct, hi)
    end
    return _valid_ipv6_address(bytes, lo, hi)
end

function _valid_ip_literal(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    b0 = bytes[lo]
    if b0 == UInt8('v') || b0 == UInt8('V')
        i = lo + 1
        hstart = i
        while i <= hi && _is_hex_byte(bytes[i])
            i += 1
        end
        i > hstart || return false
        (i <= hi && bytes[i] == UInt8('.')) || return false
        i += 1
        rest = i
        while i <= hi
            b = bytes[i]
            (_is_reg_name_byte(b) || b == UInt8(':')) || return false
            i += 1
        end
        return i > rest
    end
    return _valid_ipv6_literal(bytes, lo, hi)
end

# RFC 9110 §7.2 / RFC 3986 authority: reg-name or IP-literal plus optional port.
function _valid_authority_bytes(bytes, lo::Int, hi::Int)::Bool
    hi < lo && return false
    if bytes[lo] == UInt8('[')
        close = 0
        j = lo + 1
        while j <= hi
            if bytes[j] == UInt8(']')
                close = j
                break
            end
            j += 1
        end
        close == 0 && return false
        _valid_ip_literal(bytes, lo + 1, close - 1) || return false
        i = close + 1
    else
        j = lo
        while j <= hi && bytes[j] != UInt8(':')
            j += 1
        end
        _valid_reg_name(bytes, lo, j - 1) || return false
        i = j
    end
    if i <= hi
        bytes[i] == UInt8(':') || return false
        i += 1
        while i <= hi
            b = bytes[i]
            (UInt8('0') <= b <= UInt8('9')) || return false
            i += 1
        end
    end
    return true
end

# RFC 9112 §3.2: an HTTP/1.1 request needs exactly one valid Host header.
function _valid_host(msg::MgHttpMessage)::Bool
    count = 0
    for i in 1:MG_MAX_HTTP_HEADERS
        h = msg_header_at(msg, i)
        (h.name.buf == C_NULL || h.name.len == 0) && break
        _header_name_is(h.name.buf, Int(h.name.len), "host") || continue
        count += 1
        count > 1 && return false
        v = h.val
        (v.buf == C_NULL || v.len == 0) && return false
        _valid_authority_bytes(_AuthorityBytes(v.buf, Int(v.len)), 1, Int(v.len)) ||
            return false
    end
    return count == 1
end

# RFC 9112 §3.2.2: accept absolute-form request targets (http/https), validating
# the authority and routing on the origin-form path (+ query). Returns nothing
# for malformed authority.
function _origin_target(uri::String)::Union{Nothing,String}
    off = Kernel._starts_ci(uri, "http://") ? 8 :
          Kernel._starts_ci(uri, "https://") ? 9 : 0
    off == 0 && return uri
    n = ncodeunits(uri)
    i = off
    @inbounds while i <= n
        b = codeunit(uri, i)
        (b == UInt8('/') || b == UInt8('?')) && break
        i += 1
    end
    _valid_authority_bytes(codeunits(uri), off, i - 1) || return nothing
    i > n && return "/"
    codeunit(uri, i) == UInt8('/') && return String(SubString(uri, i, n))
    return "/" * String(SubString(uri, i, n))
end

function preprocess_http(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid})::Union{Nothing,Request}
    msg = MgHttpMessage(ev_data)
    st = _conn_state!(server, conn)
    # A complete request arrived: it no longer counts against the timeouts.
    st.headers_ns = UInt64(0)
    st.body_ns = UInt64(0)

    # RFC 9112 §2.3: only HTTP/1.0 and HTTP/1.1 are implemented → 505 otherwise.
    is11 = _is_http11(msg)
    is10 = !is11 && _is_http10(msg)
    if !is11 && !is10
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, Response(Plain, "505 HTTP Version Not Supported"; status=505), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end

    # Track the request protocol for the streaming response path (HTTP/1.0 must
    # not receive Transfer-Encoding: chunked; its streams are close-delimited).
    st.http10 = is10

    # Header-size cap: complete-but-oversized headers get a clean 431 (the
    # incomplete case is dropped by the sweep before more is buffered).
    if server.config.max_header_bytes > 0 && Int(msg_head(msg).len) > server.config.max_header_bytes
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, errorresponse(server, 431), rid)
        return nothing
    end

    method = parse_method(msg_method(msg))
    uri = to_string(msg_uri(msg))

    # RFC 9112 §3.2: malformed Host on HTTP/1.1 → 400 (and close: framing suspect).
    if is11 && !_valid_host(msg)
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, Response(Plain, "400 Bad Request"; status=400), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end
    target = _origin_target(uri)
    if target === nothing
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, Response(Plain, "400 Bad Request"; status=400), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end
    uri = target

    # RFC 9112 §3.2.4: asterisk-form is only for a server-wide OPTIONS.
    if method === :options && uri == "*"
        res = Response(200, Pair{String,String}[
            "Allow" => "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"], "")
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, res, rid)
        return nothing
    end

    # 1. WebSocket upgrade check (the handshake runs through the middleware
    # pipeline, so auth/ratelimit/logging see it exactly like an HTTP request).
    if haswsroutes(server.router) && ws_handle_upgrade(server, conn, ev_data, method, uri, msg)
        return nothing
    end

    # 2. Body size enforcement (mongoose buffers up to its 8 MiB ceiling)
    if msg_body(msg).len > server.config.max_body_bytes
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        _send_http_response!(server, conn, errorresponse(server, 413), rid)
        return nothing
    end

    # 3. Static file serving (before handler dispatch)
    if serve_static!(server, conn, ev_data, method, uri)
        return nothing
    end

    # 4. Build Request from FFI data
    return adapt_request(msg, method, uri; remote_addr=cached_remote_addr(server, conn))
end

# --- Unified HTTP handler (sync and async branching on the executor) ---

function on_http_message(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid})
    req = preprocess_http(server, conn, ev_data)
    req === nothing && return

    if !(server.executor isa AsyncExecutor)
        res = try
            invoke_http(server, req)
        catch e
            @log_error "Handler error uri=$(req.uri)" e catch_backtrace()
            errorresponse(server, req, 500)
        end
        rid = _resolve_rid(req, server)
        if res isa StreamResponse
            send_stream_response!(server, conn, res)
        else
            resp = res::Response
            echoed = _close_echo_flag(resp, req)
            _send_http_response!(server, conn, resp, rid, echoed)
            (_response_wants_close(resp) || echoed) && mgjl_conn_close_after_send(conn)
        end
    else
        # Async: enqueue to workers; _http_job echoes close and drain marks
        # draining. With request_timeout_ms > 0 the poll loop tracks the
        # deadline and answers 504 itself; the worker stays occupied until the
        # handler returns, then its late reply is discarded by monotonic id.
        exec = server.executor
        timeout = server.config.request_timeout_ms

        # Timed-out handlers cannot be killed; once the runaway budget is
        # exhausted, shed new timed requests rather than accumulate more.
        if timeout > 0 && _bg_full(server)
            res = _add_header_once(errorresponse(server, 503), "Retry-After", "1")
            res = _echo_conn_close!(res, req)
            @log_warn "Request shed: runaway timed-out tasks reached $(server.config.max_bg_tasks)"
            _send_http_response!(server, conn, res::Response, resolve_request_id(req, server))
            _response_wants_close(res) && mgjl_conn_close_after_send(conn)
            return nothing
        end

        id = Int(Threads.atomic_add!(server.runtime.conn_seq, UInt64(1)) + UInt64(1))
        server.runtime.connections[id] = conn
        st = _conn_state!(server, conn)
        st.req_id = id

        if !submit!(exec, HTTPJob(server, id, req))
            delete!(server.runtime.connections, id)
            st.req_id == id && (st.req_id = 0)
            res = _add_header_once(errorresponse(server, 503), "Retry-After", "1")
            res = _echo_conn_close!(res, req)
            _send_http_response!(server, conn, res::Response, resolve_request_id(req, server))
            _response_wants_close(res) && mgjl_conn_close_after_send(conn)
        elseif timeout > 0
            _register_timeout!(server, id, conn, req, timeout)
        end
    end
end

# --- Async job builders (worker-pool payloads) ---

"""
    HTTPJob{S,R} — typed worker job for one buffered/streamed HTTP request.

    The server and request types are captured as parameters, so the worker's
    single dynamic dispatch at the queue boundary specializes the call and
    `_http_job` runs statically (no closure allocation, no `invokelatest`).
"""
struct HTTPJob{S,R} <: Kernel.AbstractJob
    server::S
    id::Int
    req::R
end
@inline (j::HTTPJob)() = _http_job(j.server, j.id, j.req)

"""
    _http_job(server, id, request) → HTTPReply | StreamStart

Build the reply for a buffered/streamed HTTP request, adding `X-Request-Id`.
"""
function _http_job(server::AbstractServer, id::Int, req::Request)
    rid = _resolve_rid(req, server)
    try
        res = try
            invoke_http(server, req)
        catch e
            @log_error "Handler error uri=$(req.uri)" e catch_backtrace()
            errorresponse(server, req, 500)
        end
        if res isa StreamResponse
            # Prepare the stream here (worker thread): the producer type is
            # concrete in this frame, so no abstract Function is shipped.
            return _prepare_stream(res, id)
        end
        resp = res::Response
        close = _response_wants_close(resp) || _close_echo_flag(resp, req)
        return Kernel.HTTPReply(id, resp, rid, close)
    catch e
        # Anything outside the handler's own try (post-processing) still gets a
        # reply, so the connection entry is cleaned up and the client answered.
        @log_error "Request job error uri=$(req.uri)" e catch_backtrace()
        resp = errorresponse(server, req, 500)
        close = _response_wants_close(resp) || _close_echo_flag(resp, req)
        return Kernel.HTTPReply(id, resp, rid, close)
    end
end

# --- HTTP dispatch (thin transport wrapper over the core pipeline) ---

function invoke_http(server::AbstractServer, req::Request)
    res = process(server.context, req)
    # HEAD must not carry a body (RFC 9110 §9.3.2); strip, mongoose frames CL:0.
    # Streams become an empty buffered response carrying the content type.
    if req.method === :head
        return Kernel._apply_head_semantics(res)
    end
    if res isa Response && (res.status == 204 || res.status == 304)
        return Kernel._apply_bodyless_semantics(res)
    elseif res isa StreamResponse && (res.status == 204 || res.status == 304)
        return Kernel._apply_bodyless_semantics(res)
    end
    return res
end

# --- Static File Serving ---

@inline function serve_static!(server::AbstractServer, conn::MgConnection, ev_data::Ptr{Cvoid},
                               method::Symbol, uri::String)::Bool
    isempty(server.mounts) && return false
    hasroute(server.router, uri) && return false

    for (dir, prefix) in server.mounts
        static_file_exists(dir, prefix, uri) || continue
        root_dir = prefix == "/" ? dir : "$dir,$prefix=$dir"
        mgjl_http_serve_dir(conn, ev_data, root_dir)
        return true
    end
    return false
end

@inline function static_file_exists(root::String, prefix::String, uri::String)::Bool
    if prefix == "/"
        rel = uri
    elseif startswith(uri, prefix * "/") || uri == prefix
        rel = uri[length(prefix)+1:end]
    else
        return false
    end

    qi = findfirst('?', rel)
    qi !== nothing && (rel = rel[1:prevind(rel, qi)])
    rel = lstrip(rel, '/')

    # Decode percent-escapes so the root guard and the dotfile rule see the
    # same path Mongoose will open. `+` stays literal in paths (RFC 3986).
    rel = urldecode(codeunits(rel), 1, ncodeunits(rel); plus=false)

    candidate = normpath(joinpath(root, rel))
    (candidate == root || startswith(candidate, root * Base.Filesystem.path_separator)) || return false
    _has_hidden_segment(rel) && return false

    isfile(candidate) && return true
    isfile(candidate * ".gz") && return true
    isfile(joinpath(isempty(rel) ? root : candidate, "index.html")) && return true
    return false
end

# Deny dot-segments except .well-known (ACME/security.txt); blocks normalized .. too.
function _has_hidden_segment(rel::String)::Bool
    isempty(rel) && return false
    first_seg = true
    for seg in eachsplit(rel, '/')
        isempty(seg) && continue
        if startswith(seg, '.')
            first_seg && seg == ".well-known" && (first_seg = false; continue)
            return true
        end
        first_seg = false
    end
    return false
end

# --- Routing convenience on server/app ---

# Every router receives an immutable middleware tuple (the same snapshot the
# typed pipeline consumes), so there is no vector round-trip.
function route!(server::AbstractServer, method::Symbol, path::AbstractString, handler::Function;
                middleware=nothing,
                metadata=nothing)
    _ensure_registratable(server, "routes")
    route!(server.router, method, path, handler;
           middleware=asmiddlewaretuple(middleware), metadata=metadata)
    return server
end

function route!(server::AbstractServer, method::AbstractString, path::AbstractString, handler::Function;
                middleware=nothing,
                metadata=nothing)
    route!(server.router, Symbol(lowercase(method)), path, handler;
           middleware=asmiddlewaretuple(middleware), metadata=metadata)
    return server
end

function ws!(server::AbstractServer, path::AbstractString; kwargs...)
    _ensure_registratable(server, "websocket routes")
    ws!(server.router, path; kwargs...)
    return server
end

function ws!(server::AbstractServer, path::AbstractString, handler::Function; kwargs...)
    _ensure_registratable(server, "websocket routes")
    ws!(server.router, path; on_message=handler, kwargs...)
    return server
end

# Do-block convenience: route!(app, :get, "/x") do req … end
function route!(f::Function, server::AbstractServer, method::Symbol, path::AbstractString;
                middleware=nothing, metadata=nothing)
    route!(server, method, path, f; middleware=middleware, metadata=metadata)
    return server
end

function route!(f::Function, server::AbstractServer, method::AbstractString, path::AbstractString;
                middleware=nothing, metadata=nothing)
    route!(server, method, path, f; middleware=middleware, metadata=metadata)
    return server
end

# Do-block convenience: ws!(app, "/chat") do msg … end
ws!(f::Function, server::AbstractServer, path::AbstractString; kwargs...) =
    ws!(server, path, f; kwargs...)

"""
    serve!(server, directory; uri_prefix="/")

Serve static files from `directory` under `uri_prefix` on the URL. The
directory is the positional argument; the URL prefix is always the keyword
(so the two can never be silently swapped).

Dotfiles (`.env`, `.git`, …) are not served; `.well-known` is allowed for
ACME challenges and `security.txt`. Symlinks inside the directory are
followed by the OS, so do not place links that escape the root.
"""
function serve!(server::AbstractServer, directory::AbstractString; uri_prefix::AbstractString="/")
    _ensure_registratable(server, "static mounts")
    dir = rstrip(abspath(directory), '/')
    isdir(dir) || throw(ArgumentError("serve!: directory does not exist: $dir"))
    prefix = "/" * lstrip(rstrip(uri_prefix, '/'), '/')
    push!(server.mounts, (dir, prefix))
    return server
end

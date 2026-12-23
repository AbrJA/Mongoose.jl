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
    now = time()
    _sweep!(server, server.runtime.awaiting_headers,
            server.config.header_timeout_ms, now, "header timeout")
    _sweep!(server, server.runtime.awaiting_body,
            server.config.body_timeout_ms, now, "body timeout")
    return nothing
end

# Close entries older than timeout_ms (0 = disabled); mgjl_conn_error marks,
# the poll loop closes (mg_close_conn leaks the fd/epoll).
function _sweep!(server::AbstractServer, track::Dict{Ptr{Cvoid},Float64},
                 timeout_ms::Int, now::Float64, reason::String)
    timeout_ms <= 0 && return nothing
    timeout = timeout_ms / 1000.0
    stale = Ptr{Cvoid}[]
    for (c, t) in track
        (now - t) > timeout && push!(stale, c)
    end
    for c in stale
        delete!(track, c)
        mgjl_conn_error(c, reason)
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
    delete!(server.runtime.awaiting_headers, conn)
    # HDRS fires every poll while a body pends; awaiting_body doubles as processed-marker.
    haskey(server.runtime.awaiting_body, conn) && return nothing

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

    server.runtime.awaiting_body[conn] = time()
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
    p = msg.proto
    return p.buf != C_NULL && Kernel.bytesequal(p.buf, Int(p.len), "HTTP/1.1")
end

@inline function _is_http10(msg::MgHttpMessage)::Bool
    p = msg.proto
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
    for h in msg.headers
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
    # A complete request arrived: it no longer counts against the timeouts.
    delete!(server.runtime.awaiting_headers, conn)
    delete!(server.runtime.awaiting_body, conn)

    # RFC 9112 §2.3: only HTTP/1.0 and HTTP/1.1 are implemented → 505 otherwise.
    if !_is_http11(msg) && !_is_http10(msg)
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, Response(Plain, "505 HTTP Version Not Supported"; status=505), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end

    # Track the request protocol for the streaming response path (HTTP/1.0 must
    # not receive Transfer-Encoding: chunked; its streams are close-delimited).
    if _is_http10(msg)
        server.runtime.conn_http10[conn] = true
    elseif haskey(server.runtime.conn_http10, conn)
        delete!(server.runtime.conn_http10, conn)
    end

    # Header-size cap: complete-but-oversized headers get a clean 431 (the
    # incomplete case is dropped by the sweep before more is buffered).
    if server.config.max_header_bytes > 0 && Int(msg.head.len) > server.config.max_header_bytes
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, errorresponse(server, 431), rid)
        return nothing
    end

    method = parse_method(msg.method)
    uri = to_string(msg.uri)

    # RFC 9112 §3.2: malformed Host on HTTP/1.1 → 400 (and close: framing suspect).
    if _is_http11(msg) && !_valid_host(msg)
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, Response(Plain, "400 Bad Request"; status=400), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end
    target = _origin_target(uri)
    if target === nothing
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, Response(Plain, "400 Bad Request"; status=400), rid)
        mgjl_conn_close_after_send(conn)
        return nothing
    end
    uri = target

    # RFC 9112 §3.2.4: asterisk-form is only for a server-wide OPTIONS.
    if method === :options && uri == "*"
        res = Response(200, Pair{String,String}[
            "Allow" => "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"], "")
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, res, rid)
        return nothing
    end

    # 1. WebSocket upgrade check (the handshake runs through the middleware
    # pipeline, so auth/ratelimit/logging see it exactly like an HTTP request).
    if haswsroutes(server.router) && ws_handle_upgrade(server, conn, ev_data, method, uri, msg)
        return nothing
    end

    # 2. Body size enforcement (mongoose buffers up to its 8 MiB ceiling)
    if msg.body.len > server.config.max_body_bytes
        rid = resolve_request_id(server, get(parse_headers(msg), "x-request-id", nothing))
        send_http_response!(conn, errorresponse(server, 413), rid)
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
            send_http_response!(conn, resp, rid, echoed)
            (_response_wants_close(resp) || echoed) && mgjl_conn_close_after_send(conn)
        end
    else
        # Async: enqueue to workers; _http_job echoes close and drain marks draining.
        exec = server.executor
        timeout = server.config.request_timeout_ms

        # Timed-out handlers cannot be killed; once the runaway budget is
        # exhausted, shed new timed requests rather than accumulate more.
        if timeout > 0 && _bg_full(server)
            res = _add_header_once(errorresponse(server, 503), "Retry-After", "1")
            res = _echo_conn_close!(res, req)
            @log_warn "Request shed: runaway timed-out tasks reached $(server.config.max_bg_tasks)"
            send_http_response!(conn, res::Response, resolve_request_id(req, server))
            _response_wants_close(res) && mgjl_conn_close_after_send(conn)
            return nothing
        end

        id = Int(Threads.atomic_add!(server.runtime.conn_seq, UInt64(1)) + UInt64(1))
        server.runtime.connections[id] = conn

        job = if timeout > 0
            () -> _http_job_timed(server, id, req, timeout)
        else
            () -> _http_job(server, id, req)
        end
        if !submit!(exec, job)
            delete!(server.runtime.connections, id)
            res = _add_header_once(errorresponse(server, 503), "Retry-After", "1")
            res = _echo_conn_close!(res, req)
            send_http_response!(conn, res::Response, resolve_request_id(req, server))
            _response_wants_close(res) && mgjl_conn_close_after_send(conn)
        end
    end
end

# --- Async job builders (worker-pool payloads) ---

"""
    _http_job(server, id, request) → Kernel.Tagged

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
            return Kernel.Tagged{Kernel.ReplyPayload}(id, _prepare_stream(res))
        end
        resp = res::Response
        close = _response_wants_close(resp) || _close_echo_flag(resp, req)
        return Kernel.Tagged{Kernel.ReplyPayload}(id, Kernel.HTTPReply(resp, rid, close))
    catch e
        # Anything outside the handler's own try (post-processing) still gets a
        # reply, so the connection entry is cleaned up and the client answered.
        @log_error "Request job error uri=$(req.uri)" e catch_backtrace()
        resp = errorresponse(server, req, 500)
        close = _response_wants_close(resp) || _close_echo_flag(resp, req)
        return Kernel.Tagged{Kernel.ReplyPayload}(id, Kernel.HTTPReply(resp, rid, close))
    end
end

"""
    _http_job_timed(server, id, request, timeout) → Kernel.Tagged

Run `_http_job` under a `request_timeout_ms` deadline; on timeout reply 504 and
let the still-running task finish in the background. The task is tracked in
`server.runtime.bg_tasks` so it is not silently dropped (it may still hold
server/request references); its late reply is discarded because the
connection id is gone from `app.connections`.
"""
function _http_job_timed(server::AbstractServer, id::Int, req::Request, timeout::Integer)
    t = Threads.@spawn _http_job(server, id, req)
    r = timedwait(() -> istaskdone(t), timeout / 1000.0; pollint=0.002)
    if r === :ok
        return try
            fetch(t)
        catch e
            # A job that failed outside the handler's own try still gets a reply
            # so the connection entry is cleaned up and the client is answered.
            @log_error "Request job failed uri=$(req.uri)" e catch_backtrace()
            resp = errorresponse(server, req, 500)
            Kernel.Tagged{Kernel.ReplyPayload}(id, _echo_conn_close!(resp, req))
        end
    end
    bg_track!(server, t)
    @log_warn "Request timeout uri=$(req.uri)"
    resp = errorresponse(server, req, 504)
    return Kernel.Tagged{Kernel.ReplyPayload}(id, _echo_conn_close!(resp, req))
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

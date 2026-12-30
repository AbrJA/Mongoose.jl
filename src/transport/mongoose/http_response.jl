# --- HTTP response framing and send path (poll thread) ---

# Poll-thread hot path: format into the server's reusable scratch buffer and
# pass its pointer directly to the C reply helper (no per-response IO/String).
@inline function _send_http_response!(server::AbstractServer, conn::MgConnection, res::Response)
    buf = server.runtime.hdr_buf
    _write_header_block!(buf, res, nothing, false)
    mgjl_http_reply_bin(conn, res.status, buf, res.body)
end

@inline function _send_http_response!(server::AbstractServer, conn::MgConnection,
                                      res::Response, rid::Union{String,UInt64},
                                      echo_close::Bool=false)
    buf = server.runtime.hdr_buf
    _write_header_block!(buf, res, rid, echo_close)
    mgjl_http_reply_bin(conn, res.status, buf, res.body)
end

# Cached Date header value (poll-thread only: all sends happen on the loop).
const _DATE_CACHE = Ref((Int64(-1), ""))

@inline function _date_header_value()::String
    t = floor(Int64, time())
    c = _DATE_CACHE[]
    c[1] == t && return c[2]
    s = Kernel._http_date(t)
    _DATE_CACHE[] = (t, s)
    return s
end

@inline function _append_ascii!(buf::Vector{UInt8}, s::String)::Vector{UInt8}
    append!(buf, codeunits(s))
    return buf
end

@inline function _append_header_pair!(buf::Vector{UInt8}, k::String, v::String)::Vector{UInt8}
    append!(buf, codeunits(k))
    push!(buf, UInt8(':'))
    push!(buf, UInt8(' '))
    append!(buf, codeunits(v))
    push!(buf, UInt8('\r'))
    push!(buf, UInt8('\n'))
    return buf
end

# Minimal-allocation decimal writer into a byte buffer (no intermediate String).
@inline function _append_uint64!(buf::Vector{UInt8}, x::UInt64)::Vector{UInt8}
    if x == UInt64(0)
        push!(buf, UInt8(0x30))
        return buf
    end
    p = UInt64(1)
    @inbounds while p <= x ÷ UInt64(10)
        p *= UInt64(10)
    end
    while p > UInt64(0)
        d = x ÷ p
        x -= d * p
        push!(buf, UInt8(0x30) + UInt8(d))
        p ÷= UInt64(10)
    end
    return buf
end

@inline function _write_request_id!(buf::Vector{UInt8}, rid::String)::Vector{UInt8}
    _append_ascii!(buf, "X-Request-Id: ")
    _append_ascii!(buf, rid)
    _append_ascii!(buf, "\r\n")
    return buf
end

@inline function _write_request_id!(buf::Vector{UInt8}, rid::UInt64)::Vector{UInt8}
    _append_ascii!(buf, "X-Request-Id: ")
    _append_uint64!(buf, rid)
    _append_ascii!(buf, "\r\n")
    return buf
end

# Write one response header block into `buf`, NUL-terminated for the C helper.
@inline function _write_header_block!(buf::Vector{UInt8}, res::Response,
                                      rid::Union{Nothing,String,UInt64},
                                      echo_close::Bool)::Vector{UInt8}
    empty!(buf)
    for (k, v) in res.headers.data
        Kernel._valid_response_header(k, v) || continue
        _append_header_pair!(buf, k, v)
    end
    echo_close && _append_ascii!(buf, "Connection: close\r\n")
    # RFC 9110 §6.6.1: an origin server with a clock MUST send Date.
    if get(res.headers, "date", nothing) === nothing
        _append_ascii!(buf, "Date: ")
        _append_ascii!(buf, _date_header_value())
        _append_ascii!(buf, "\r\n")
    end
    rid === nothing || _write_request_id!(buf, rid)
    push!(buf, 0x00)
    return buf
end

# Compatibility helper (tests/tools): header block as an owned String.
function _header_block(res::Response, rid::Union{Nothing,String,UInt64}=nothing,
                       echo_close::Bool=false)::String
    buf = UInt8[]
    _write_header_block!(buf, res, rid, echo_close)
    pop!(buf)  # drop NUL sentinel
    return String(buf)
end

"""
    _response_wants_close(res::Response) → Bool

True when the response carries a `Connection: close` token. Mongoose only
marks connections draining from the *request* header, so an explicit response
header (or an echoed client close in async mode) must trigger the close
itself.
"""
@inline function _response_wants_close(res::Response)::Bool
    value = get(res.headers, "connection", nothing)
    value === nothing && return false
    return Kernel._has_token(value, "close")
end

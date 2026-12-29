"""
    FFI struct mappings for the Mongoose C library.
    Provides Julia representations of C structs.
"""

const MgConnection = Ptr{Cvoid}

"""
    MgStr — Mirrors the C `struct mg_str { const char *buf; size_t len; }`.
"""
struct MgStr
    buf::Ptr{UInt8}
    len::Csize_t
end



"""
    MgHttpHeader — Mirrors the C `struct mg_http_header`.
"""
struct MgHttpHeader
    name::MgStr
    val::MgStr
end

"""
    MgHttpMessageLayout — Mirror of the C `struct mg_http_message` layout.

    Only used for ABI size verification and offset computation; hot paths use
    the lightweight pointer wrapper `MgHttpMessage` and load individual fields
    instead of copying the ~1 KB struct (including the inline 30-header tuple)
    per event.
"""
struct MgHttpMessageLayout
    method::MgStr
    uri::MgStr
    query::MgStr
    proto::MgStr
    headers::NTuple{MG_MAX_HTTP_HEADERS,MgHttpHeader}
    body::MgStr
    head::MgStr           # Request line + headers span
    message::MgStr
end

"""
    MgHttpMessage — pointer view over the C `mg_http_message` (no full copy).
"""
struct MgHttpMessage
    ptr::Ptr{Cvoid}
    function MgHttpMessage(ev_data::Ptr{Cvoid})
        ev_data == C_NULL && throw(ServerError("ev_data for HTTP message is NULL"))
        return new(ev_data)
    end
end

# Integer field indices (fieldoffset(::DataType, ::Symbol) is Julia 1.12+ only;
# fieldoffset(::DataType, ::Integer) works on Julia 1.10 LTS too).
const _MSG_METHOD_OFF = Int(fieldoffset(MgHttpMessageLayout, 1))
const _MSG_URI_OFF = Int(fieldoffset(MgHttpMessageLayout, 2))
const _MSG_QUERY_OFF = Int(fieldoffset(MgHttpMessageLayout, 3))
const _MSG_PROTO_OFF = Int(fieldoffset(MgHttpMessageLayout, 4))
const _MSG_HEADERS_OFF = Int(fieldoffset(MgHttpMessageLayout, 5))
const _MSG_BODY_OFF = Int(fieldoffset(MgHttpMessageLayout, 6))
const _MSG_HEAD_OFF = Int(fieldoffset(MgHttpMessageLayout, 7))
const _MSG_MESSAGE_OFF = Int(fieldoffset(MgHttpMessageLayout, 8))
const _MSG_HEADER_STRIDE = Int(sizeof(MgHttpHeader))

@inline function _msg_str(msg::MgHttpMessage, off::Int)::MgStr
    return unsafe_load(Ptr{MgStr}(Ptr{UInt8}(msg.ptr) + off))
end

@inline msg_method(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_METHOD_OFF)
@inline msg_uri(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_URI_OFF)
@inline msg_query(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_QUERY_OFF)
@inline msg_proto(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_PROTO_OFF)
@inline msg_body(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_BODY_OFF)
@inline msg_head(msg::MgHttpMessage)::MgStr = _msg_str(msg, _MSG_HEAD_OFF)

@inline function msg_header_at(msg::MgHttpMessage, i::Int)::MgHttpHeader
    return unsafe_load(Ptr{MgHttpHeader}(Ptr{UInt8}(msg.ptr) + _MSG_HEADERS_OFF +
                                         (i - 1) * _MSG_HEADER_STRIDE))
end

"""
    MgWsMessage — Mirrors the C `struct mg_ws_message`.
    Contains WebSocket frame data and flags.
"""
struct MgWsMessage
    data::MgStr
    flags::UInt8
end

function MgWsMessage(ev_data::Ptr{Cvoid})
    ev_data == C_NULL && throw(ServerError("ev_data for WS message is NULL"))
    return unsafe_load(Ptr{MgWsMessage}(ev_data))
end

# --- Pinned mg_connection prefix (read-only id access) ---
# Mongoose 7.23 has no public C accessor for `struct mg_connection.id`, but
# mg_wakeup() targets a connection by that id. The prefix below mirrors
# mongoose.h layout up to `id` (next, mgr, loc, rem, fd, id); Mongoose.jl
# never reads any later field. Validated by the async wakeup latency tests;
# disabled on 32-bit builds where the layout differs.
struct MgAddr
    addr::NTuple{2,UInt64}   # union { uint8_t ip[16]; ... }, 16-byte aligned block
    port::UInt16
    scope_id::UInt8
    is_ip6::Bool
end

struct MgConnectionHead
    next::Ptr{Cvoid}
    mgr::Ptr{Cvoid}
    loc::MgAddr
    rem::MgAddr
    fd::Ptr{Cvoid}
    id::Culong
end

@inline function mg_connection_id(conn::MgConnection)::Culong
    (conn == C_NULL || Sys.WORD_SIZE != 64) && return Culong(0)
    return unsafe_load(Ptr{Culong}(Ptr{UInt8}(conn) + Int(fieldoffset(MgConnectionHead, 6))))
end

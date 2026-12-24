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
    MgHttpMessage — Mirrors the C `struct mg_http_message`.
    Constructed from `ev_data` pointer during HTTP events.
"""
struct MgHttpMessage
    method::MgStr
    uri::MgStr
    query::MgStr
    proto::MgStr
    headers::NTuple{MG_MAX_HTTP_HEADERS,MgHttpHeader}
    body::MgStr
    head::MgStr           # Request line + headers span
    message::MgStr

    function MgHttpMessage(ev_data::Ptr{Cvoid})
        ev_data == C_NULL && throw(ServerError("ev_data for HTTP message is NULL"))
        return unsafe_load(Ptr{MgHttpMessage}(ev_data))
    end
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
    return unsafe_load(Ptr{Culong}(Ptr{UInt8}(conn) + fieldoffset(MgConnectionHead, :id)))
end

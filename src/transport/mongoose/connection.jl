"""
    Connection abstraction — hides raw C pointers behind a safe interface.
    All FFI writes to connections go through these functions.
"""

"""
    send_http_response!(conn, response)

Send a buffered HTTP response through the binary-safe C reply helper. Mongoose
derives `Content-Length` itself, so string and byte bodies are framed
identically and the connection keeps its response state (keep-alive safe).
"""
function send_http_response!(conn::MgConnection, res::Response)
    buf = UInt8[]
    _write_header_block!(buf, res, nothing, false)
    mgjl_http_reply_bin(conn, res.status, buf, res.body)
end

function send_http_response!(conn::MgConnection, res::Response,
                             rid::Union{String,UInt64}, echo_close::Bool=false)
    buf = UInt8[]
    _write_header_block!(buf, res, rid, echo_close)
    mgjl_http_reply_bin(conn, res.status, buf, res.body)
end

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

"""
    send_ws_frame!(conn, data)

Send a WebSocket frame (text or binary, auto-detected).
"""
send_ws_frame!(conn::MgConnection, data::String) = mg_ws_send(conn, data, WS_OP_TEXT)
send_ws_frame!(conn::MgConnection, data::Vector{UInt8}) = mg_ws_send(conn, data, WS_OP_BINARY)
send_ws_frame!(conn::MgConnection, msg::Message) = send_ws_frame!(conn, msg.data)

# --- Streaming support ---

"""
    StreamWriter — streaming body writer fed by a task, drained by the loop.

    `write` enqueues the raw payload onto the stream's channel; the event loop
    drains the channel and frames each chunk with `mg_http_write_chunk`
    (HTTP/1.1) or raw `mg_send` close-delimited bytes (HTTP/1.0) on the poll
    thread. Producers therefore never touch the connection directly, and a
    slow producer only blocks its own task (bounded channel = natural
    backpressure), never the event loop.

    `close`/EOF pushes a `nothing` sentinel; the loop then terminates framing
    (terminal chunk for chunked, close-after-send for HTTP/1.0).
"""
mutable struct StreamWriter <: IO
    channel::Channel{Union{Vector{UInt8},Nothing}}
    open::Bool
end

function Base.write(w::StreamWriter, data::String)
    w.open || error("StreamWriter is closed")
    put!(w.channel, Vector{UInt8}(codeunits(data)))
    return ncodeunits(data)
end

function Base.write(w::StreamWriter, data::Vector{UInt8})
    w.open || error("StreamWriter is closed")
    put!(w.channel, copy(data))
    return length(data)
end

function Base.flush(::StreamWriter)
    # No-op: chunks are drained by the event loop on its next pass.
    nothing
end

function Base.close(w::StreamWriter)
    if w.open
        try
            put!(w.channel, nothing)
        catch e
            e isa InvalidStateException || rethrow(e)
        end
        w.open = false
    end
    return nothing
end

Base.isopen(w::StreamWriter) = w.open

"""
    _prepare_stream(resp) → StreamStart

Prepare a streamed reply in the caller's context: create the bounded chunk
channel and spawn the producer task (concrete producer type). The poll thread
later sends the headers and registers the stream (`send_stream_start!`), so a
worker can prepare a stream without erasing its producer type.
"""
function _prepare_stream(resp::StreamResponse{P}, id::Int=0) where {P}
    chan = Channel{Union{Vector{UInt8},Nothing}}(64)
    # A producer must never run on the poll thread: a CPU-bound generator
    # (@async is sticky) would stall mg_mgr_poll, draining, and timeouts.
    Threads.@spawn _run_stream(chan, resp.producer)
    return Kernel.StreamStart(id, chan, resp.status, resp.content_type, resp.headers)
end

"""
    send_stream_start!(server, conn, start) → nothing

Poll-thread side of a streamed reply: send the headers and register the stream
so `drain_streams!` forwards the producer's chunks.
"""
function send_stream_start!(server::AbstractServer, conn::MgConnection, start::Kernel.StreamStart)
    io = IOBuffer(sizehint=192)
    ct = Kernel._valid_response_value(start.content_type) ? start.content_type : "application/octet-stream"
    print(io, "HTTP/1.1 ", start.status, " ", statusreason(start.status), "\r\n",
        "Content-Type: ", ct, "\r\n")
    formatheaders(io, start.headers.data)
    get(start.headers, "date", nothing) === nothing &&
        print(io, "Date: ", _date_header_value(), "\r\n")
    cst = get(server.runtime.conns, conn, nothing)
    http10 = cst === nothing ? false : cst.http10
    if http10
        # RFC 9112 §6.1: never send Transfer-Encoding to an HTTP/1.0 request.
        # The body is close-delimited raw bytes (`Connection: close`).
        write(io, "Connection: close\r\n\r\n")
    else
        write(io, "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    end
    mg_send(conn, take!(io))
    server.runtime.streams[Int(conn)] = ActiveStream(start.chan, conn, false, !http10)
    return nothing
end

"""
    send_stream_response!(server, conn, resp)

Initiate a chunked streaming response on the poll thread (sync mode): prepare
the stream and send its headers.
"""
function send_stream_response!(server::AbstractServer, conn::MgConnection, resp::StreamResponse{P}) where {P}
    send_stream_start!(server, conn, _prepare_stream(resp, 0))
    return nothing
end

function _run_stream(chan::Channel{Union{Vector{UInt8},Nothing}}, producer::P) where {P}
    writer = StreamWriter(chan, true)
    try
        producer(writer)
    catch e
        e isa InvalidStateException ||
            @log_error "Stream producer error" e catch_backtrace()
    finally
        if writer.open
            try
                put!(chan, nothing)
            catch
            end
        end
    end
    return nothing
end

"""
    drain_streams!(server)

Send any pending chunks for in-flight streams. Called from the event loop;
must run on the poll thread only (C connections are not thread-safe).
"""
# Bytes queued in Mongoose's send buffer for this connection (not yet accepted
# by the socket). Poll-thread only.
@inline _send_buffered(conn::MgConnection)::Int = mgjl_conn_send_len(conn)

# Coalesce small ready chunks up to this size into one C write. Larger chunks
# are sent directly (no copy into the reusable tx buffer).
const _STREAM_COALESCE_BYTES = 16_384

@inline function _flush_tx!(st::ActiveStream, tx::Vector{UInt8})
    isempty(tx) && return nothing
    if st.chunked
        mg_http_write_chunk(st.conn, tx)
    else
        mg_send(st.conn, tx)
    end
    empty!(tx)
    return nothing
end

function drain_streams!(server::AbstractServer)
    streams = server.runtime.streams
    isempty(streams) && return
    cap = server.config.send_buffer_bytes
    done = server.runtime.scratch_done
    empty!(done)
    tx = server.runtime.tx_buf
    for (id, st) in streams
        chan = st.channel
        empty!(tx)
        while isopen(chan) && isready(chan)
            # Backpressure: full send buffer stops feeding; chunks stay in the channel.
            buffered = cap > 0 ? _send_buffered(st.conn) : 0
            (cap > 0 && buffered + length(tx) >= cap) && break
            chunk = take!(chan)
            if chunk === nothing
                _flush_tx!(st, tx)
                if st.chunked
                    # Terminal chunk: also clears mongoose's response state.
                    mg_http_write_chunk(st.conn, UInt8[])
                end
                mgjl_conn_close_after_send(st.conn)
                push!(done, id)
                break
            end
            isempty(chunk) && continue
            if isempty(tx) && length(chunk) >= _STREAM_COALESCE_BYTES
                if st.chunked
                    mg_http_write_chunk(st.conn, chunk)
                else
                    mg_send(st.conn, chunk)
                end
            else
                append!(tx, chunk)
                length(tx) >= _STREAM_COALESCE_BYTES && _flush_tx!(st, tx)
            end
        end
        _flush_tx!(st, tx)
    end
    for id in done
        delete!(streams, id)
    end
    return nothing
end

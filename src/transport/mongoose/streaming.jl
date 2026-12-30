# --- Streaming responses (producer task → bounded channel → poll drain) ---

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

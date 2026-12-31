"""
    Connection abstraction — thin FFI helpers for connections.

    HTTP response framing lives in `http_response.jl`, streaming in
    `streaming.jl`; this file holds shared connection helpers.
"""

"""
    send_ws_frame!(conn, data)

Send a WebSocket frame (text or binary, auto-detected).
"""
send_ws_frame!(conn::MgConnection, data::String) = mg_ws_send(conn, data, WS_OP_TEXT)
send_ws_frame!(conn::MgConnection, data::Vector{UInt8}) = mg_ws_send(conn, data, WS_OP_BINARY)
send_ws_frame!(conn::MgConnection, msg::WSMessage) = send_ws_frame!(conn, msg.data)

# Bytes queued in Mongoose's send buffer for this connection (not yet accepted
# by the socket). Poll-thread only.
@inline _send_buffered(conn::MgConnection)::Int = mgjl_conn_send_len(conn)

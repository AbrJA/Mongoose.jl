"""
    AbstractTransport — replaceable I/O transport.

    The transport is the last FFI boundary: it converts external events into
    `Kernel` objects and responses into bytes/frames, and the runtime
    never sees `Ptr{Cvoid}`.

    Today the transport is a **capability-tagged seam** rather than a callable
    interface: implementations declare what they can do via the ability
    traits (`supportsws`, `supportstls`, `supportsstreaming`), and the server
    drives the one C implementation
    (`transport/mongoose`). A reference fake (`FakeTransport`, in
    `testing.jl`) drives the whole pipeline with no FFI.

    The C transport's concrete lifecycle entry points (used by `start!` /
    `shutdown!`) are `init_server!`, `bind_server!`,
    `spawn_event_loop!`/`stop_event_loop!`, and its send path is
    `send_http_response!`/`send_ws_frame!`/`send_stream_response!` in
    `transport/mongoose`. Extracting a full `init!/listen!/poll!/send!`
    interface behind `AbstractTransport` is deferred: there is a single real
    implementation today, and the trait seam already delivers the
    replaceability guarantee.

    # Capability traits

    Optional features are detected via trait functions and never assumed
    by the runtime: `supportsws`, `supportstls`,
    `supportsstreaming`. A transport that cannot do WebSocket simply reports
    `false`; HTTP-only apps keep working.
"""
abstract type AbstractTransport end

# --- Capability traits (default: not supported) ---

"""
    supportsws(transport) → Bool

Whether the transport supports WebSocket upgrades. Defaults to `false`;
implementations override it for their capability set.
"""
supportsws(::AbstractTransport) = false

"""
    supportstls(transport) → Bool

Whether the transport supports TLS. Defaults to `false`.
"""
supportstls(::AbstractTransport) = false

"""
    supportsstreaming(transport) → Bool

Whether the transport supports streamed (chunked) responses. Defaults to
`false`.
"""
supportsstreaming(::AbstractTransport) = false
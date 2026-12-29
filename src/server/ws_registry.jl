# --- WebSocket registry state (poll-thread owned, cross-task snapshots) ---

"""
    WSRegistry — per-server WebSocket client state.

    Consolidates the open clients (`clients`), the copy-on-write broadcast
    path snapshot (`bcast`), and the per-connection ordered dispatch FIFOs
    (`pending`). `lock` guards `clients` + the `bcast` snapshot swap; `pending`
    is poll-thread only. Recycled/reset on server init.
"""
mutable struct WSRegistry
    clients::Dict{Int,Kernel.WSConn}
    bcast::Dict{String,Vector{Int}}
    pending::Dict{Int,Kernel.WSPending}
    lock::Threads.SpinLock
    WSRegistry() = new(Dict{Int,Kernel.WSConn}(), Dict{String,Vector{Int}}(),
                       Dict{Int,Kernel.WSPending}(), Threads.SpinLock())
end

@inline function _reset_ws!(ws::WSRegistry)
    empty!(ws.clients)
    empty!(ws.bcast)
    empty!(ws.pending)
    return ws
end

# Copy-on-write path→ids snapshot helpers (published vectors never mutate).
function _ws_bcast_add(snap::Dict{String,Vector{Int}}, uri::String, id::Int)
    old = get(snap, uri, nothing)
    if old === nothing
        ids = Int[id]
    else
        ids = Vector{Int}(undef, length(old) + 1)
        copyto!(ids, 1, old, 1, length(old))
        ids[end] = id
    end
    new = copy(snap)
    new[uri] = ids
    return new
end

function _ws_bcast_remove(snap::Dict{String,Vector{Int}}, uri::String, id::Int)
    old = get(snap, uri, nothing)
    old === nothing && return snap
    k = findfirst(==(id), old)
    k === nothing && return snap
    if length(old) == 1
        new = copy(snap)
        delete!(new, uri)
        return new
    end
    ids = Vector{Int}(undef, length(old) - 1)
    w = 0
    @inbounds for x in old
        x == id && continue
        w += 1
        ids[w] = x
    end
    new = copy(snap)
    new[uri] = ids
    return new
end

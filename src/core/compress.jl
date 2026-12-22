mutable struct Compress <: AbstractMiddleware
    min_size_bytes::Int  # Minimum body size to compress (bytes)
    init_lock::ReentrantLock
    compressors::Vector{Union{Nothing,Compressor}}

    function Compress(min_size_bytes::Int)
        compressors = Vector{Union{Nothing,Compressor}}(nothing, Threads.maxthreadid())
        return new(min_size_bytes, ReentrantLock(), compressors)
    end
end

@doc """
    Compress — GZip compression middleware.

    Compresses response bodies when the client supports it
    (Accept-Encoding: gzip). Skips already-compressed, streaming, or small
    responses.
""" Compress

const _COMPRESSIBLE_TYPES = Set([
    "text/plain", "text/html", "text/css", "text/xml",
    "application/json", "application/javascript", "application/xml",
    "application/xhtml+xml", "image/svg+xml"
])

@inline _ae_is_ows(b::UInt8)::Bool = b == UInt8(' ') || b == UInt8('\t')

@inline function _ae_ci_equal(bytes::AbstractVector{UInt8}, lo::Int, hi::Int,
                              low::String)::Bool
    hi - lo + 1 == ncodeunits(low) || return false
    @inbounds for k in 1:ncodeunits(low)
        b = bytes[lo + k - 1]
        l = (UInt8('A') <= b <= UInt8('Z')) ? b + UInt8(0x20) : b
        l == codeunit(low, k) || return false
    end
    return true
end

# RFC 9110 §12.4.2 qvalue → thousandths (0..1000); invalid → 0 (unacceptable).
function _ae_qvalue(bytes::AbstractVector{UInt8}, lo::Int, hi::Int)::Int
    lo > hi && return 0
    b0 = bytes[lo]
    if b0 == UInt8('0')
        i = lo + 1
        i > hi && return 0
        bytes[i] == UInt8('.') || return 0
        i += 1
        val = 0
        digits = 0
        while i <= hi
            d = bytes[i]
            (UInt8('0') <= d <= UInt8('9')) || return 0
            digits += 1
            digits > 3 && return 0
            val = val * 10 + Int(d - UInt8('0'))
            i += 1
        end
        return digits == 0 ? 0 : val * 10^(3 - digits)
    elseif b0 == UInt8('1')
        i = lo + 1
        i > hi && return 1000
        bytes[i] == UInt8('.') || return 0
        i += 1
        while i <= hi
            bytes[i] == UInt8('0') || return 0
            i += 1
        end
        return 1000
    end
    return 0
end

# RFC 9110 §12.5.3: q=0 (including 0.000) means unacceptable; the most
# specific match wins (`*, gzip;q=0` does not compress). Case-insensitive.
function _accepts_gzip(value::AbstractString)::Bool
    bytes = codeunits(value)
    n = length(bytes)
    gzip_q = -1
    star_q = -1
    i = 1
    while i <= n
        while i <= n && (_ae_is_ows(bytes[i]) || bytes[i] == UInt8(','))
            i += 1
        end
        i > n && break
        cstart = i
        while i <= n && bytes[i] != UInt8(';') && bytes[i] != UInt8(',')
            i += 1
        end
        cend = i - 1
        while cend >= cstart && _ae_is_ows(bytes[cend])
            cend -= 1
        end
        q = 1000
        while i <= n && bytes[i] != UInt8(',')
            if bytes[i] == UInt8(';')
                i += 1
                while i <= n && _ae_is_ows(bytes[i])
                    i += 1
                end
                pstart = i
                while i <= n && bytes[i] != UInt8('=') && bytes[i] != UInt8(';') && bytes[i] != UInt8(',')
                    i += 1
                end
                pend = i - 1
                while pend >= pstart && _ae_is_ows(bytes[pend])
                    pend -= 1
                end
                while i <= n && _ae_is_ows(bytes[i])
                    i += 1
                end
                if i <= n && bytes[i] == UInt8('=')
                    i += 1
                    while i <= n && _ae_is_ows(bytes[i])
                        i += 1
                    end
                    vstart = i
                    while i <= n && bytes[i] != UInt8(';') && bytes[i] != UInt8(',')
                        i += 1
                    end
                    vend = i - 1
                    while vend >= vstart && _ae_is_ows(bytes[vend])
                        vend -= 1
                    end
                    if _ae_ci_equal(bytes, pstart, pend, "q")
                        q = _ae_qvalue(bytes, vstart, vend)
                    end
                end
            else
                i += 1
            end
        end
        if _ae_ci_equal(bytes, cstart, cend, "gzip")
            gzip_q = q
        elseif _ae_ci_equal(bytes, cstart, cend, "*")
            star_q = q
        end
    end
    eff = gzip_q >= 0 ? gzip_q : (star_q >= 0 ? star_q : 0)
    return eff > 0
end

function _ensure_vary_accept_encoding(response::Response)::Response
    h = copy(response.headers)
    vary_idx = 0
    for i in eachindex(h.data)
        if _key_eq(h.data[i].first, "vary")
            _has_token(h.data[i].second, "accept-encoding") && return response
            vary_idx == 0 && (vary_idx = i)
        end
    end
    if vary_idx == 0
        return mergeheaders(response, ["Vary" => "Accept-Encoding"])
    end
    old = h.data[vary_idx]
    h.data[vary_idx] = old.first =>
        (isempty(old.second) ? "Accept-Encoding" : old.second * ", Accept-Encoding")
    return _unchecked_response(response.status, h, response.body)
end

function (mw::Compress)(request::Request, next::Function)
    response = next()
    response isa Response || return response

    ct = get(response.headers, "content-type", "")
    compressible = _is_compressible(ct)
    already_encoded = haskey(response.headers, "content-encoding")

    # Cache-correctness: whenever the body could have been compressed, advertise
    # that the representation varies with Accept-Encoding (merging with any
    # existing Vary tokens such as Origin).
    if compressible && !already_encoded
        response = _ensure_vary_accept_encoding(response)
    end

    body_data = response.body
    body_size = body_data isa String ? ncodeunits(body_data) : length(body_data)
    body_size < mw.min_size_bytes && return response

    _accepts_gzip(get(request.headers, "accept-encoding", "")) || return response
    (compressible && !already_encoded) || return response

    compressed = _gzip_compress!(_compressor!(mw),
                                 body_data isa String ? Vector{UInt8}(body_data) : body_data)
    compressed === nothing && return response
    length(compressed) >= body_size && return response

    new_headers = mergeheaders(response.headers, ["Content-Encoding" => "gzip"])
    return Response(response.status, new_headers, compressed)
end

# Worst-case gzip size (deflate bound + wrapper) with headroom; trimmed by the
# resize after compression.
@inline _gzip_bound(n::Int)::Int = n + 5 * max(cld(n, 10_000), 1) + 64

# Per-thread compressors (not thread-safe); slots sized by maxthreadid() so
# @spawn on the interactive pool cannot index out of bounds.
@inline function _compressor!(mw::Compress)::Compressor
    tid = Threads.threadid()
    if tid <= length(mw.compressors)
        c = @inbounds mw.compressors[tid]
        c isa Compressor && return c
    end
    return lock(mw.init_lock) do
        while length(mw.compressors) < tid
            push!(mw.compressors, nothing)
        end
        existing = @inbounds mw.compressors[tid]
        existing isa Compressor && return existing
        created = Compressor(UInt8(6))
        @inbounds mw.compressors[tid] = created
        return created
    end
end

# LibDeflate 0.4 resizes the output in place and returns it; 1.x returns the
# number of bytes written.
@inline function _gzip_compress!(compressor::Compressor,
                                 data::Vector{UInt8})::Union{Vector{UInt8},Nothing}
    out = Vector{UInt8}(undef, _gzip_bound(length(data)))
    result = gzip_compress!(compressor, out, data)
    result isa LibDeflateError && return nothing
    compressed = result isa Vector{UInt8} ? result : resize!(out, result)
    # Zero gzip MTIME (bytes 5-8): LibDeflate 0.4 stamps time() there, which
    # would make wire bytes (and wire-byte ETags) nondeterministic.
    if length(compressed) >= 10
        @inbounds begin
            compressed[5] = 0x00
            compressed[6] = 0x00
            compressed[7] = 0x00
            compressed[8] = 0x00
        end
    end
    return compressed
end

@inline function _is_compressible(ct::String)::Bool
    isempty(ct) && return false
    semi = findfirst(';', ct)
    base = semi === nothing ? ct : ct[1:semi-1]
    base = strip(base)
    return base in _COMPRESSIBLE_TYPES
end

"""
    compress(; min_size_bytes=1024) → Compress

Create a GZip compression middleware. Only compresses responses larger than `min_size_bytes` bytes
when the client sends `Accept-Encoding: gzip`.

# Keyword Arguments
- `min_size_bytes::Int`: Minimum response body size to compress (default: `1024` bytes).

# Example
```julia
app = use(app, compress())
app = use(app, compress(min_size_bytes=256))  # More aggressive compression
```
"""
compress(; min_size_bytes::Int=1024) = Compress(min_size_bytes)

Base.show(io::IO, mw::Compress) =
    print(io, "Compress(min_size_bytes=", mw.min_size_bytes, ")")

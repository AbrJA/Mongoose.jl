"""
    String utilities — URL decoding, query parsing, header formatting.
    All functions are allocation-conscious and designed for the hot path.
"""

# --- URL Decoding ---

"""
    urldecode(bytes, start_i, end_i; plus=true) → String

Decode a URL-encoded byte range. Handles `+` → space (form semantics) and
`%XX` hex escapes. Pass `plus=false` for path segments, where `+` is a
literal character (RFC 3986 §2.3).
"""
function urldecode(bytes::AbstractVector{<:UInt8}, start_i::Int, end_i::Int;
                    plus::Bool=true)
    out = IOBuffer(sizehint=end_i - start_i + 1)
    i = start_i
    @inbounds while i <= end_i
        b = bytes[i]
        if plus && b == UInt8('+')
            write(out, UInt8(' '))
            i += 1
        elseif b == UInt8('%') && i + 2 <= end_i
            c1, c2 = bytes[i+1], bytes[i+2]
            if is_hex(c1) && is_hex(c2)
                write(out, UInt8((hex_val(c1) << 4) | hex_val(c2)))
                i += 3
            else
                write(out, b)
                i += 1
            end
        else
            write(out, b)
            i += 1
        end
    end
    return String(take!(out))
end

@inline is_hex(b::UInt8) = (UInt8('0') <= b <= UInt8('9')) || (UInt8('a') <= b <= UInt8('f')) || (UInt8('A') <= b <= UInt8('F'))
@inline hex_val(b::UInt8) = b <= UInt8('9') ? b - UInt8('0') : (b | 0x20) - UInt8('a') + 0x0a

# --- Query String Parsing ---

"""
    parsequery(query::AbstractString) → Dict{String,String}

Single-pass query string parser. Pre-sized for typical query parameter counts.
"""
function parsequery(query::AbstractString)::Dict{String,String}
    isempty(query) && return Dict{String,String}()
    bytes = codeunits(query)
    len = length(bytes)
    params = Dict{String,String}()
    sizehint!(params, 4)
    i = 1
    @inbounds while i <= len
        amp_idx = findnext(==(UInt8('&')), bytes, i)
        pair_end = isnothing(amp_idx) ? len : amp_idx - 1
        eq_idx = findnext(==(UInt8('=')), bytes, i)

        if isnothing(eq_idx) || eq_idx > pair_end
            k_str = urldecode(bytes, i, pair_end)
            !isempty(k_str) && (params[k_str] = "")
        else
            k_str = urldecode(bytes, i, eq_idx - 1)
            v_str = urldecode(bytes, eq_idx + 1, pair_end)
            !isempty(k_str) && (params[k_str] = v_str)
        end
        isnothing(amp_idx) && break
        i = amp_idx + 1
    end
    return params
end

# --- URI Path Stripping ---

"""
    stripquery(uri) → SubString

Return the URI path without the query string. Zero-allocation (returns a view).
"""
@inline function stripquery(uri::AbstractString)::SubString{String}
    len = ncodeunits(uri)
    @inbounds for i in 1:len
        codeunit(uri, i) == UInt8('?') && return SubString(uri, 1, i - 1)
    end
    return SubString(uri, 1, len)
end

# --- Header Formatting ---

"""
    formatheaders(headers) → String

Serialize headers into Mongoose C library format: `"Key: Value\\r\\n"`.
"""
function formatheaders(headers::Vector{Pair{String,String}})::String
    isempty(headers) && return ""
    io = IOBuffer(sizehint=length(headers) * 40)
    formatheaders(io, headers)
    return String(take!(io))
end

"""
    formatheaders(io, headers)

Write the Mongoose header framing for `headers` into `io` — used to assemble a
response header block in one buffer (no intermediate String).
"""
@inline function formatheaders(io::IO, headers::Vector{Pair{String,String}})
    for (k, v) in headers
        print(io, k, ": ", v, "\r\n")
    end
    return io
end

# --- Path-segment decoding (RFC 3986) ---

# Is there a percent-escape anywhere in the span? Cheap pre-check so the hot
# capture path pays nothing when segments are plain.
@inline function _has_pct(bytes::AbstractVector{<:UInt8}, s::Int, e::Int)::Bool
    for i in s:e
        bytes[i] == UInt8('%') && return true
    end
    return false
end

# Decode a path segment span; returns the ORIGINAL string when no escaping is
# present (zero-copy hot path). `+` is never turned into a space in paths.
@inline function decode_path_segment(s::AbstractString, j0::Int, j1::Int)::String
    return decode_path_segment(String(SubString(s, j0, j1)))
end

@inline function decode_path_segment(bytes::AbstractVector{<:UInt8}, s::Int, e::Int)::String
    _has_pct(bytes, s, e) || return String(view(bytes, s:e))
    return urldecode(bytes, s, e; plus=false)
end

@inline decode_path_segment(s::String) = decode_path_segment(codeunits(s), 1, ncodeunits(s))

# --- Byte-level utilities ---

@inline to_lower(b::UInt8) = (UInt8('A') <= b <= UInt8('Z')) ? (b | 0x20) : b

# --- Allocation-free ASCII case-insensitive matching (header names/tokens) ---
# Field names/tokens are ASCII (RFC 9110 §5.1); folding A-Z per byte never allocates.

# Case-insensitive equality; either side may be mixed case.
@inline function _ci_eq(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    @inbounds for i in 1:ncodeunits(a)
        to_lower(codeunit(a, i)) == to_lower(codeunit(b, i)) || return false
    end
    return true
end

# Header-name equality (probe may be any case); zero allocation.
@inline function _key_eq(k::AbstractString, probe::AbstractString)::Bool
    ncodeunits(k) == ncodeunits(probe) || return false
    @inbounds for i in 1:ncodeunits(k)
        b = codeunit(k, i)
        p = codeunit(probe, i)
        (b == p || to_lower(b) == p || b == to_lower(p)) || return false
    end
    return true
end

# Does `s` start with `prefix` (which must be ASCII-lowercase)?
@inline function _starts_ci(s::AbstractString, prefix::String)::Bool
    ncodeunits(s) >= ncodeunits(prefix) || return false
    @inbounds for i in 1:ncodeunits(prefix)
        b = codeunit(s, i)
        (b == codeunit(prefix, i) || to_lower(b) == codeunit(prefix, i)) || return false
    end
    return true
end

# Case-insensitive equality of the byte span [i0, i1] (inclusive) with `token`
# (`token` must be ASCII-lowercase).
@inline function _span_ci_eq(s::AbstractString, i0::Int, i1::Int, token::String)::Bool
    (i1 - i0 + 1) == ncodeunits(token) || return false
    @inbounds for k in 1:ncodeunits(token)
        b = codeunit(s, i0 + k - 1)
        (b == codeunit(token, k) || to_lower(b) == codeunit(token, k)) || return false
    end
    return true
end

# Comma-separated token lookup (case-insensitive, OWS/empty-tolerant);
# allocation-free replacement for `any(t -> lowercase(strip(t)) == token, …)`.
function _has_token(value::AbstractString, token::String)::Bool
    n = ncodeunits(value)
    i = 1
    @inbounds while i <= n
        b = codeunit(value, i)
        if b == UInt8(',') || b == UInt8(' ') || b == UInt8('\t')
            i += 1
            continue
        end
        j = i
        while j <= n
            bb = codeunit(value, j)
            (bb == UInt8(',') || bb == UInt8(' ') || bb == UInt8('\t')) && break
            j += 1
        end
        _span_ci_eq(value, i, j - 1, token) && return true
        i = j
    end
    return false
end

"""
    sanitize_header_value(s) → String

Validate a header value for injection safety. Returns empty string if invalid.
Prevents CRLF injection, control characters, and excessive length.
"""
@inline function sanitize_header_value(s::String)::String
    length(s) > 128 && return ""
    @inbounds for i in 1:ncodeunits(s)
        b = codeunit(s, i)
        (b == 0x0d || b == 0x0a || b < 0x20) && return ""
    end
    return s
end

"""
    asstrings(input) → Vector{String}

Normalize string-ish input into a `Vector{String}`: `nothing` → empty, a single
`AbstractString` → one-element vector, a vector/tuple → `String`ed entries.
Used for `paths=`, `allowed_origins=`, and similar collection kwargs.
"""
asstrings(::Nothing) = String[]
asstrings(s::AbstractString) = String[String(s)]
asstrings(v::AbstractVector) = String[String(s) for s in v]
asstrings(t::Tuple) = String[String(s) for s in t]

# --- Allocation-free token comparison ---

"""
    bytesequal(buf, len, token) → Bool

Compare a C byte slice against an ASCII token without allocating. `memcmp` is
the C standard comparison (stable across platforms and Julia versions); the
length check rejects most candidates before the call. Case-sensitive — HTTP
method tokens are case-sensitive (RFC 9110 §9.1).
"""
@inline function bytesequal(buf::Ptr{UInt8}, len::Int, token::String)::Bool
    ncodeunits(token) == len || return false
    GC.@preserve token begin
        return ccall(:memcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}, Csize_t),
                     buf, pointer(token), len) == 0
    end
end

# --- HTTP-date (RFC 9110 §5.6.7 IMF-fixdate), pure Julia (trim-safe) ---

const _WD_NAMES = ("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")
const _MO_NAMES = ("Jan", "Feb", "Mar", "Apr", "May", "Jun",
                   "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")

@inline function _wr_digits(io::IO, n::Int, width::Int)
    for shift in (width - 1):-1:0
        write(io, UInt8('0') + UInt8((n ÷ 10^shift) % 10))
    end
    return nothing
end

# e.g. "Sun, 06 Nov 1994 08:49:37 GMT"
function _http_date(t::Int64=floor(Int64, time()))::String
    days = fld(t, 86400)
    rem = Int(t - days * 86400)
    z = days + 719468
    era = fld(z >= 0 ? z : z - 146096, 146097)
    doe = z - era * 146097
    yoe = (doe - doe ÷ 1460 + doe ÷ 36524 - doe ÷ 146096) ÷ 365
    y = Int(yoe + era * 400)
    doy = doe - (365 * yoe + yoe ÷ 4 - yoe ÷ 100)
    mp = (5 * doy + 2) ÷ 153
    d = Int(doy - (153 * mp + 2) ÷ 5 + 1)
    m = Int(mp < 10 ? mp + 3 : mp - 9)
    y += m <= 2
    dow = Int(mod(days + 4, 7)) + 1        # 1970-01-01 was a Thursday
    io = IOBuffer(sizehint=32)
    print(io, _WD_NAMES[dow], ", ")
    _wr_digits(io, d, 2); write(io, ' ')
    print(io, _MO_NAMES[m], ' ')
    _wr_digits(io, y, 4); write(io, ' ')
    _wr_digits(io, rem ÷ 3600, 2); write(io, ':')
    _wr_digits(io, (rem % 3600) ÷ 60, 2); write(io, ':')
    _wr_digits(io, rem % 60, 2)
    write(io, " GMT")
    return String(take!(io))
end

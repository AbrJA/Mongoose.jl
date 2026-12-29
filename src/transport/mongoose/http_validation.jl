# --- HTTP request validation helpers (stateless, hot-path safe) ---

# Case-insensitive header-name match against a lowercase ASCII token.
@inline function _header_name_is(buf::Ptr{UInt8}, len::Int, lname::String)::Bool
    len == ncodeunits(lname) || return false
    @inbounds for i in 1:len
        Kernel.to_lower(unsafe_load(buf, i)) == codeunit(lname, i) || return false
    end
    return true
end

@inline function _is_http11(msg::MgHttpMessage)::Bool
    p = msg_proto(msg)
    return p.buf != C_NULL && Kernel.bytesequal(p.buf, Int(p.len), "HTTP/1.1")
end

@inline function _is_http10(msg::MgHttpMessage)::Bool
    p = msg_proto(msg)
    return p.buf != C_NULL && Kernel.bytesequal(p.buf, Int(p.len), "HTTP/1.0")
end

# Pointer-backed byte view for Host header validation (zero allocation).
struct _AuthorityBytes
    buf::Ptr{UInt8}
    len::Int
end
@inline Base.length(a::_AuthorityBytes) = a.len
@inline Base.getindex(a::_AuthorityBytes, i::Int) = unsafe_load(a.buf, i)

@inline _is_hex_byte(b::UInt8)::Bool =
    (UInt8('0') <= b <= UInt8('9')) || (UInt8('a') <= b <= UInt8('f')) ||
    (UInt8('A') <= b <= UInt8('F'))

@inline function _is_reg_name_byte(b::UInt8)::Bool
    return (UInt8('0') <= b <= UInt8('9')) || (UInt8('A') <= b <= UInt8('Z')) ||
           (UInt8('a') <= b <= UInt8('z')) ||
           b == UInt8('-') || b == UInt8('.') || b == UInt8('_') || b == UInt8('~') ||
           b == UInt8('!') || b == UInt8('$') || b == UInt8('&') || b == UInt8('\'') ||
           b == UInt8('(') || b == UInt8(')') || b == UInt8('*') || b == UInt8('+') ||
           b == UInt8(',') || b == UInt8(';') || b == UInt8('=')
end

function _valid_reg_name(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    i = lo
    while i <= hi
        b = bytes[i]
        if b == UInt8('%')
            (i + 2 <= hi && _is_hex_byte(bytes[i + 1]) && _is_hex_byte(bytes[i + 2])) ||
                return false
            i += 3
        elseif _is_reg_name_byte(b)
            i += 1
        else
            return false
        end
    end
    return true
end

@inline function _is_unreserved_byte(b::UInt8)::Bool
    return (UInt8('0') <= b <= UInt8('9')) || (UInt8('A') <= b <= UInt8('Z')) ||
           (UInt8('a') <= b <= UInt8('z')) || b == UInt8('-') ||
           b == UInt8('.') || b == UInt8('_') || b == UInt8('~')
end

function _valid_ipv4_tail(bytes, lo::Int, hi::Int)::Bool
    i = lo
    for octet in 1:4
        start = i
        val = 0
        digits = 0
        while i <= hi
            b = bytes[i]
            (UInt8('0') <= b <= UInt8('9')) || break
            digits += 1
            digits > 3 && return false
            val = val * 10 + Int(b - UInt8('0'))
            i += 1
        end
        digits >= 1 || return false
        (digits > 1 && bytes[start] == UInt8('0')) && return false
        val <= 255 || return false
        if octet < 4
            (i <= hi && bytes[i] == UInt8('.')) || return false
            i += 1
        end
    end
    return i > hi
end

# Count 16-bit groups in one side of an IPv6 address, or -1 if malformed.
function _valid_ipv6_side(bytes, lo::Int, hi::Int, allow_v4::Bool)::Int
    lo > hi && return 0
    count = 0
    i = lo
    while i <= hi
        fstart = i
        has_dot = false
        while i <= hi && bytes[i] != UInt8(':')
            bytes[i] == UInt8('.') && (has_dot = true)
            i += 1
        end
        fend = i - 1
        fend >= fstart || return -1
        if has_dot
            (allow_v4 && i > hi) || return -1
            _valid_ipv4_tail(bytes, fstart, fend) || return -1
            count += 2
        else
            (fend - fstart + 1) <= 4 || return -1
            for k in fstart:fend
                _is_hex_byte(bytes[k]) || return -1
            end
            count += 1
        end
        count > 8 && return -1
        if i <= hi
            i += 1  # consume ':'
            i > hi && return -1
        end
    end
    return count
end

# RFC 4291 IPv6 syntax: at most one "::" compressing ≥1 group, or 8 groups;
# IPv4 tail only at the end; zone IDs handled separately.
function _valid_ipv6_address(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    comp = 0
    i = lo
    while i < hi
        if bytes[i] == UInt8(':') && bytes[i + 1] == UInt8(':')
            comp == 0 || return false
            comp = i
            i += 2
        else
            i += 1
        end
    end
    if comp == 0
        return _valid_ipv6_side(bytes, lo, hi, true) == 8
    end
    left = _valid_ipv6_side(bytes, lo, comp - 1, false)
    left >= 0 || return false
    right = _valid_ipv6_side(bytes, comp + 2, hi, true)
    right >= 0 || return false
    return left + right < 8
end

function _valid_zone_id(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    bytes[lo] == UInt8('%') || return false
    i = lo + 1
    i <= hi || return false
    if i + 1 <= hi && bytes[i] == UInt8('2') && bytes[i + 1] == UInt8('5')
        i += 2
    end
    i <= hi || return false
    while i <= hi
        b = bytes[i]
        if b == UInt8('%')
            (i + 2 <= hi && _is_hex_byte(bytes[i + 1]) && _is_hex_byte(bytes[i + 2])) ||
                return false
            i += 3
        elseif _is_unreserved_byte(b)
            i += 1
        else
            return false
        end
    end
    return true
end

function _valid_ipv6_literal(bytes, lo::Int, hi::Int)::Bool
    pct = 0
    i = lo
    while i <= hi
        if bytes[i] == UInt8('%')
            pct = i
            break
        end
        i += 1
    end
    if pct != 0
        _valid_ipv6_address(bytes, lo, pct - 1) || return false
        return _valid_zone_id(bytes, pct, hi)
    end
    return _valid_ipv6_address(bytes, lo, hi)
end

function _valid_ip_literal(bytes, lo::Int, hi::Int)::Bool
    lo <= hi || return false
    b0 = bytes[lo]
    if b0 == UInt8('v') || b0 == UInt8('V')
        i = lo + 1
        hstart = i
        while i <= hi && _is_hex_byte(bytes[i])
            i += 1
        end
        i > hstart || return false
        (i <= hi && bytes[i] == UInt8('.')) || return false
        i += 1
        rest = i
        while i <= hi
            b = bytes[i]
            (_is_reg_name_byte(b) || b == UInt8(':')) || return false
            i += 1
        end
        return i > rest
    end
    return _valid_ipv6_literal(bytes, lo, hi)
end

# RFC 9110 §7.2 / RFC 3986 authority: reg-name or IP-literal plus optional port.
function _valid_authority_bytes(bytes, lo::Int, hi::Int)::Bool
    hi < lo && return false
    if bytes[lo] == UInt8('[')
        close = 0
        j = lo + 1
        while j <= hi
            if bytes[j] == UInt8(']')
                close = j
                break
            end
            j += 1
        end
        close == 0 && return false
        _valid_ip_literal(bytes, lo + 1, close - 1) || return false
        i = close + 1
    else
        j = lo
        while j <= hi && bytes[j] != UInt8(':')
            j += 1
        end
        _valid_reg_name(bytes, lo, j - 1) || return false
        i = j
    end
    if i <= hi
        bytes[i] == UInt8(':') || return false
        i += 1
        while i <= hi
            b = bytes[i]
            (UInt8('0') <= b <= UInt8('9')) || return false
            i += 1
        end
    end
    return true
end

# RFC 9112 §3.2: an HTTP/1.1 request needs exactly one valid Host header.
function _valid_host(msg::MgHttpMessage)::Bool
    count = 0
    for i in 1:MG_MAX_HTTP_HEADERS
        h = msg_header_at(msg, i)
        (h.name.buf == C_NULL || h.name.len == 0) && break
        _header_name_is(h.name.buf, Int(h.name.len), "host") || continue
        count += 1
        count > 1 && return false
        v = h.val
        (v.buf == C_NULL || v.len == 0) && return false
        _valid_authority_bytes(_AuthorityBytes(v.buf, Int(v.len)), 1, Int(v.len)) ||
            return false
    end
    return count == 1
end

# RFC 9112 §3.2.2: accept absolute-form request targets (http/https), validating
# the authority and routing on the origin-form path (+ query). Returns nothing
# for malformed authority.
function _origin_target(uri::String)::Union{Nothing,String}
    off = Kernel._starts_ci(uri, "http://") ? 8 :
          Kernel._starts_ci(uri, "https://") ? 9 : 0
    off == 0 && return uri
    n = ncodeunits(uri)
    i = off
    @inbounds while i <= n
        b = codeunit(uri, i)
        (b == UInt8('/') || b == UInt8('?')) && break
        i += 1
    end
    _valid_authority_bytes(codeunits(uri), off, i - 1) || return nothing
    i > n && return "/"
    codeunit(uri, i) == UInt8('/') && return String(SubString(uri, i, n))
    return "/" * String(SubString(uri, i, n))
end


"""
    Authentication middleware — Bearer token, API key, and HTTP Basic.
"""

# Constant-time string comparison to prevent timing attacks
@noinline function _constant_time_eq(a::AbstractString, b::AbstractString)::Bool
    a_bytes = codeunits(a)
    b_bytes = codeunits(b)
    length(a_bytes) == length(b_bytes) || return false
    result = UInt8(0)
    @inbounds for i in eachindex(a_bytes)
        result |= a_bytes[i] ⊻ b_bytes[i]
    end
    return result == 0
end

"""
    Bearer — Bearer token authentication middleware.
    Checks the `Authorization: Bearer <token>` header and delegates validation to a user-supplied function.
"""
struct Bearer{F} <: AbstractMiddleware
    validator::F
end

function (mw::Bearer)(request::Request, next::Function)
    auth_header = get(request.headers, "authorization", nothing)

    if auth_header === nothing
        return Response(Plain, "401 Unauthorized"; status=401, headers=["WWW-Authenticate" => "Bearer"])
    end

    if length(auth_header) < 8 || !_starts_ci(auth_header, "bearer ")
        return Response(Plain, "401 Unauthorized: Invalid scheme"; status=401, headers=["WWW-Authenticate" => "Bearer"])
    end

    token = auth_header[8:end]

    if !mw.validator(token)
        # RFC 6750 §3.1: invalid_token is a 401 challenge (not 403).
        return Response(Plain, "401 Unauthorized: Invalid token"; status=401,
                        headers=["WWW-Authenticate" => "Bearer"])
    end

    return next()
end

"""
    bearer(validator)
    bearer(secret::String)

Create a Bearer token authentication middleware.
When called with a function, `validator(token)` must return `true` if valid.
When called with a string, uses constant-time comparison to prevent timing attacks.

# Example
```julia
server = use(server, bearer("my-secret-token"))
server = use(server, bearer(token -> token in valid_tokens))
```
"""
bearer(validator::Function) = Bearer(validator)
bearer(secret::String) = Bearer(token -> _constant_time_eq(token, secret))

"""
    ApiKey — API key authentication middleware.
    Reads a header by name and checks it against a set of valid keys.
"""
struct ApiKey <: AbstractMiddleware
    header_name::String
    keys::Set{String}
end

function (mw::ApiKey)(request::Request, next::Function)
    apikey = get(request.headers, mw.header_name, nothing)

    if apikey === nothing || !any(k -> _constant_time_eq(apikey, k), mw.keys)
        return Response(Plain, "401 Unauthorized: Invalid API key"; status=401,
                        headers=["WWW-Authenticate" => "ApiKey realm=\"restricted\""])
    end

    return next()
end

"""
    apikey(keys; header_name="X-API-Key")
    apikey(; header_name="X-API-Key", keys)

Create an API key authentication middleware. `keys` may be a single key
string or a collection of keys (`Set`/`Vector`); it is normalized to a
`Set{String}` at construction. The positional and keyword forms are
equivalent.

# Example
```julia
server = use(server, apikey("key-123"))
server = use(server, apikey(Set(["key-123", "key-456"])))
server = use(server, apikey(["key-123"]); header_name="x-api-key")
```
"""
apikey(keys::Union{AbstractString,AbstractSet{<:AbstractString},AbstractVector{<:AbstractString}};
       header_name::String="X-API-Key") = ApiKey(lowercase(header_name), _apikeyset(keys))

apikey(; header_name::String="X-API-Key",
       keys::Union{AbstractString,AbstractSet{<:AbstractString},AbstractVector{<:AbstractString}}) =
    apikey(keys; header_name=header_name)

_apikeyset(key::AbstractString) = Set{String}((String(key),))
_apikeyset(keys) = Set{String}(String(k) for k in keys)

"""
    BasicAuth — HTTP Basic authentication middleware.
    Validates `Authorization: Basic <base64(user:password)>` with
    constant-time comparison.
"""
struct BasicAuth <: AbstractMiddleware
    user::String
    password::String
    realm::String
    expected::String   # precomputed "Basic <base64(user:password)>"
    function BasicAuth(user::String, password::String, realm::String)
        _has_ctl(realm) && throw(ArgumentError("BasicAuth realm contains control characters"))
        return new(user, password, realm, "Basic " * base64encode(user * ":" * password))
    end
end

function (mw::BasicAuth)(request::Request, next::Function)
    auth_header = get(request.headers, "authorization", nothing)
    if auth_header !== nothing && _constant_time_eq(auth_header, mw.expected)
        return next()
    end
    return Response(Plain, "401 Unauthorized"; status=401,
                    headers=["WWW-Authenticate" => "Basic realm=\"$(mw.realm)\""])
end

"""
    basicauth(user, password; realm="restricted")

Create an HTTP Basic authentication middleware with constant-time credential
comparison.

# Example
```julia
server = use(server, basicauth("admin", ENV["ADMIN_PASSWORD"]))
```
"""
basicauth(user::String, password::String; realm::String="restricted") =
    BasicAuth(user, password, realm)

Base.show(io::IO, ::Bearer) = print(io, "Bearer()")
Base.show(io::IO, mw::ApiKey) =
    print(io, "ApiKey(header_name=", repr(mw.header_name), ", ", length(mw.keys), " keys)")
Base.show(io::IO, mw::BasicAuth) =
    print(io, "BasicAuth(user=", repr(mw.user), ", realm=", repr(mw.realm), ")")

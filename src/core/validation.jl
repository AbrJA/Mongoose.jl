"""
    Request validation — automatic parsing and validation of request bodies.

    Provides `validate` for type-safe request parsing.
    Works with any struct that has a constructor accepting keyword arguments or a Dict.

    # Usage Patterns

    ## 1. Manual validation in handler:
    ```julia
    route!(app, :post, "/users") do req
        data = validate(req, CreateUser)
        # data is a validated CreateUser instance
        json((id=1, name=data.name))
    end
    ```

    ## 2. Validation with custom error responses:
    ```julia
    route!(app, :post, "/users") do req
        data = validate(req, CreateUser) do err
            json((error=err.message, field=err.field); status=422)
        end
        json((id=1, name=data.name))
    end
    ```
"""

"""
    ValidationError — Thrown when request body fails validation.

An unhandled `ValidationError` maps to a `422 Unprocessable Entity` response by
default at the transport boundary (override with
`trap(app, ValidationError) do req, e … end`).
"""
struct ValidationError <: Exception
    message::String
    field::Union{Nothing,String}
end

ValidationError(msg::String) = ValidationError(msg, nothing)

function Base.showerror(io::IO, e::ValidationError)
    if e.field !== nothing
        print(io, "ValidationError: field '$(e.field)' — $(e.message)")
    else
        print(io, "ValidationError: $(e.message)")
    end
end

"""
    validate(req, ::Type{T}; on_error=nothing) → T | Response

Parse and validate the JSON request body into type `T` using JSON.jl v1 typed
decoding. Supports nested structs, defaults, and optional fields; unknown JSON
keys are ignored.

Returns the parsed struct, or throws `ValidationError` if parsing fails. With
`on_error`, a callback `(e::ValidationError) → Response` is called with the
error instead of throwing; the do-block form `validate(req, T) do e … end` is
sugar for `on_error=e`.

# Example
```julia
struct CreateUser
    name::String
    email::String
    age::Int
end

route!(app, :post, "/users") do req
    user = validate(req, CreateUser) do e
        json((error=e.message, field=e.field); status=422)
    end
    json((id=1, name=user.name))
end
```
"""
function validate(req::Request, ::Type{T}; on_error::Union{Nothing,Function}=nothing) where {T}
    try
        return _validate_body(req, T)
    catch e
        e isa ValidationError || rethrow(e)
        on_error === nothing && rethrow(e)
        return on_error(e)
    end
end

# do-block sugar: validate(req, T) do e … end → validate(e -> …, req, T)
validate(f::Function, req::Request, ::Type{T}) where {T} =
    validate(req, T; on_error=f)

function _validate_body(req::Request, ::Type{T})::T where {T}
    body_str = req.body
    isempty(body_str) && throw(ValidationError("Request body is empty"))
    try
        return decode(Json, body_str, T)
    catch e
        msg = sprint(showerror, e)
        if occursin("invalid JSON", msg)
            throw(ValidationError("Invalid JSON: $msg"))
        end
        if occursin("has no default and is absent from the source", msg)
            m = match(r"field `([^`]+)` has no default", msg)
            if m !== nothing
                field = String(m.captures[1])
                throw(ValidationError("Missing required field: '$field'", field))
            end
        end
        throw(ValidationError(msg))
    end
end

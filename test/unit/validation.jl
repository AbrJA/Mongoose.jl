@testset "Request Validation" begin
    struct TestUser
        name::String
        email::String
        age::Int
    end

    @testset "validate parses valid JSON body" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(),
            Headers(["content-type" => "application/json"]),
            """{"name":"Alice","email":"alice@example.com","age":30}""")
        user = validate(req, TestUser)
        @test user.name == "Alice"
        @test user.email == "alice@example.com"
        @test user.age == 30
    end

    @testset "validate throws on empty body" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(), "")
        @test_throws ValidationError validate(req, TestUser)
    end

    @testset "validate throws on invalid JSON" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(), "not json{")
        @test_throws ValidationError validate(req, TestUser)
    end

    @testset "validate throws on missing field" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(),
            """{"name":"Alice","email":"alice@example.com"}""")
        @test_throws ValidationError validate(req, TestUser)
    end

    @testset "validate throws on wrong type" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(),
            """{"name":"Alice","email":"alice@example.com","age":"not a number"}""")
        @test_throws ValidationError validate(req, TestUser)
    end

    @testset "validate with error handler returns Response" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(), "")
        result = validate(req, TestUser) do err
            @test err isa ValidationError
            json(Dict("error" => err.message); status=422)
        end
        @test result isa Response
        @test result.status == 422
    end

    @testset "validate on_error receives the ValidationError" begin
        req = Request(:post, "/users", "/users",
            Dict{String,String}(), Headers(),
            """{"name":"Alice","email":"alice@example.com"}""")  # missing age
        seen = Ref{Any}(nothing)
        result = validate(req, TestUser; on_error = e -> (seen[] = e; json(Dict("f" => e.field); status=422)))
        @test result.status == 422
        @test seen[] isa ValidationError
        @test seen[].field == "age"
    end

    @testset "validate coerces Float to Int" begin
        struct IntHolder
            value::Int
        end
        req = Request(:post, "/", "/",
            Dict{String,String}(), Headers(),
            """{"value":42.0}""")
        h = validate(req, IntHolder)
        @test h.value == 42
    end

    @testset "validate nested structs and ignores unknown fields" begin
        struct ValidationInner
            id::Int
            name::String
        end
        struct ValidationOuter
            inner::ValidationInner
            tags::Vector{String}
        end
        req = Request(:post, "/", "/", Dict{String,String}(), Headers(),
            """{"inner":{"id":1,"name":"a","extra":true},"tags":["x","y"],"unknown":0}""")
        out = validate(req, ValidationOuter)
        @test out.inner.id == 1
        @test out.inner.name == "a"
        @test out.tags == ["x", "y"]
    end
end


@testset "optional fields and constructor failures" begin
    struct OptUser
        name::String
        age::Union{Nothing,Int}
    end
    req = Request(:post, "/", "/", Dict{String,String}(), Headers(), """{"name":"Ada"}""")
    u = validate(req, OptUser)
    @test u.name == "Ada"
    @test u.age === nothing
    req2 = Request(:post, "/", "/", Dict{String,String}(), Headers(), """{"name":"Ada","age":null}""")
    @test validate(req2, OptUser).age === nothing

    struct PosOnly
        n::Int
        PosOnly(n::Int) = n > 0 ? new(n) : error("must be positive")
    end
    req3 = Request(:post, "/", "/", Dict{String,String}(), Headers(), """{"n":-1}""")
    @test_throws ValidationError validate(req3, PosOnly)
end

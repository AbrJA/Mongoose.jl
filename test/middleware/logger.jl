@testset "Logger middleware" begin
    @testset "Logs to buffer" begin
        io = IOBuffer()
        s = App()
        route!(s, :get, "/logged") do req; text("ok") end
        s = use(s, logger(output=io))

        with_server(s) do port
            HTTP.get("http://127.0.0.1:$port/logged"; status_exception=false)
        end
        output = String(take!(io))
        @test contains(output, "GET")
        @test contains(output, "/logged")
        @test contains(output, "200")
    end

    @testset "Structured JSON logging" begin
        io = IOBuffer()
        s = App()
        route!(s, :get, "/json-log") do req; text("ok") end
        s = use(s, logger(output=io, structured=true))

        with_server(s) do port
            HTTP.get("http://127.0.0.1:$port/json-log"; status_exception=false)
        end
        output = String(take!(io))
        lines = filter(!isempty, split(output, '\n'))
        parsed = JSON.parse(lines[end])
        @test parsed["method"] == "GET"
        @test parsed["status"] == 200
        @test haskey(parsed, "duration")
    end

    @testset "Threshold filtering" begin
        io = IOBuffer()
        s = App()
        route!(s, :get, "/fast") do req; text("ok") end
        s = use(s, logger(output=io, threshold_ms=10000))  # 10 seconds — nothing logged

        with_server(s) do port
            HTTP.get("http://127.0.0.1:$port/fast"; status_exception=false)
        end
        @test isempty(take!(io))
    end

    @testset "Throwing handler is logged as 500" begin
        io = IOBuffer()
        s = App()
        route!(s, :get, "/boom") do req; error("boom") end
        s = use(s, logger(output=io))

        with_server(s) do port
            HTTP.get("http://127.0.0.1:$port/boom"; status_exception=false)
        end
        output = String(take!(io))
        @test contains(output, "/boom")
        @test contains(output, "500")
    end
end


@testset "Control characters are sanitized (log injection)" begin
    io = IOBuffer()
    s = App()
    route!(s, :get, "/x") do req; text("ok") end
    s = use(s, logger(output=io))
    FakeTransport(s)(:get, "/x\x1b[31mHACK\x0aINJECTED")
    out = String(take!(io))
    @test !occursin('\x1b', out)
    @test count(==('\n'), out) == 1          # no forged extra line

    io2 = IOBuffer()
    s2 = App()
    route!(s2, :get, "/x") do req; text("ok") end
    s2 = use(s2, logger(output=io2, structured=true))
    FakeTransport(s2)(:get, "/x\x1b[31m")
    for line in filter(!isempty, split(String(take!(io2)), '\n'))
        JSON.parse(line)                     # must remain valid JSON
    end
end

@testset "structured log escaping" begin
    E = Mongoose.Kernel._escape
    @test E("plain") == "plain"
    @test E("a\"b") == "a\\\"b"
    @test E("a\\b") == "a\\\\b"
    @test E("a\nb") == "a\\nb"
    @test E("a\tb") == "a\\tb"
    @test E("a\rb") == "a\\rb"
    @test occursin("\\u0001", E("a\1b"))
end

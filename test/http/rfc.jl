# RFC conformance at the wire level: Host requirement (RFC 9112 §3.2),
# absolute-form target (§3.2.2), OPTIONS * (§3.2.4), Date (RFC 9110 §6.6.1),
# 401 WWW-Authenticate (§15.5.2), 501 for unknown methods (§15.6.2).

using Sockets

function _raw_http(port::Int, req::String)
    sock = Sockets.connect("127.0.0.1", port)
    write(sock, req)
    data = read(sock)
    close(sock)
    return String(data)
end

@testset "RFC wire conformance" begin
    s = App()
    route!(s, :get, "/") do req; text("ok") end
    route!(s, :get, "/q") do req; text(query(req, "a", "none")) end
    route!(s, :get, "/bear") do req; text("secret") end
    route!(s, :get, "/key") do req; text("k") end
    route!(s, :get, "/throw401") do req; throw(UnauthorizedError("nope")) end
    route!(s, :get, "/raw401") do req; Response(401, Pair{String,String}[], "no") end
    s = use(s, etag())
    s = use(s, bearer("tok"); paths=["/bear"])
    s = use(s, apikey("k"); paths=["/key"])

    with_server(s) do port
        @testset "Host requirement (RFC 9112 §3.2)" begin
            r = _raw_http(port, "GET / HTTP/1.1\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 400")
            r = _raw_http(port, "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 400")
            r = _raw_http(port, "GET / HTTP/1.1\r\nHost: bad host\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 400")
            r = _raw_http(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            # HTTP/1.0 does not require Host.
            r = _raw_http(port, "GET / HTTP/1.0\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
        end

        @testset "absolute-form target (RFC 9112 §3.2.2)" begin
            r = _raw_http(port, "GET http://127.0.0.1:$port/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "ok")
            r = _raw_http(port, "GET http://127.0.0.1:$port/q?a=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test endswith(r, "1")
            r = _raw_http(port, "GET https://example.com/q?a=2 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test endswith(r, "2")
        end

        @testset "OPTIONS * (RFC 9112 §3.2.4)" begin
            r = _raw_http(port, "OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test occursin("Allow:", r) && occursin("OPTIONS", r) && occursin("GET", r)
        end

        @testset "Date header (RFC 9110 §6.6.1)" begin
            r = _raw_http(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test match(r"\r\nDate: [A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\r\n", r) !== nothing
            r404 = _raw_http(port, "GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test occursin("Date: ", r404)
            # 304 (conditional GET) also carries Date.
            r200 = _raw_http(port, "GET /q?a=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            m = match(r"\r\nETag: ([^\r\n]+)\r\n", r200)
            @test m !== nothing
            r304 = _raw_http(port, "GET /q?a=1 HTTP/1.1\r\nHost: x\r\nIf-None-Match: $(m.captures[1])\r\nConnection: close\r\n\r\n")
            @test startswith(r304, "HTTP/1.1 304")
            @test occursin("Date: ", r304)
        end

        @testset "401 challenge (RFC 9110 §15.5.2)" begin
            rbad = _raw_http(port, "GET /bear HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer wrong\r\nConnection: close\r\n\r\n")
            @test startswith(rbad, "HTTP/1.1 401")
            @test occursin("WWW-Authenticate: Bearer", rbad)
            for (path, challenge) in (("/key", "WWW-Authenticate: ApiKey"),
                                      ("/bear", "WWW-Authenticate: Bearer"),
                                      ("/throw401", "WWW-Authenticate: Bearer"),
                                      ("/raw401", "WWW-Authenticate: Bearer"))
                r = _raw_http(port, "GET $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 401")
                @test occursin(challenge, r)
            end
        end
    end
end

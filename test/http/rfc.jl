# RFC conformance at the wire level: Host requirement (RFC 9112 §3.2),
# absolute-form target (§3.2.2), OPTIONS * (§3.2.4), Date (RFC 9110 §6.6.1),
# 401 WWW-Authenticate (§15.5.2), 501 for unknown methods (§15.6.2),
# Expect: 100-continue (§10.1.1), auto-HEAD (§9.1), strict Host/authority,
# repeated-field combining (§5.3), 505 versions (§2.3), bodyless 204/304.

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
    route!(s, :post, "/echo") do req; text("got:$(req.body)") end
    route!(s, :get, "/onlyget") do req; text("head me") end
    route!(s, :get, "/host") do req; text(get(req.headers, "host", "")) end
    route!(s, :get, "/hdr") do req; text(get(req.headers, "accept-encoding", "")) end
    route!(s, :get, "/xhdr") do req; text(get(req.headers, "x-test", "")) end
    route!(s, :get, "/nocontent") do req; Response(204, Pair{String,String}[], "should-vanish") end
    route!(s, :get, "/notmodified") do req
        Response(304, ["ETag" => "\"x\""], "should-vanish")
    end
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

            # Strict authority syntax (RFC 3986 / RFC 9110 §7.2).
            for bad in ("a/b", "a?b", "a#b", "a@b", "a:xyz", "a:1:2", "[bad]", "[]", "%ZZ",
                        "[::::]", "[1::2::3]", "[1:2:3:4:5:6:7]", "[1:2:3:4:5:6:7:8:9]",
                        "[1:2:3:4:5:6:7:8::]", "[::1.2.3.999]", "[::1.2.3]", "[1]", "[:]",
                        "[12345::]", "[fe80::1%25]", "[::1.2.3.4.5]")
                r = _raw_http(port, "GET / HTTP/1.1\r\nHost: $bad\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 400")
            end
            for good in ("example.com:8080", "[::1]:8080", "[2001:db8::1]", "EXAMPLE.com.",
                         "[::]", "[::ffff:192.0.2.1]", "[fe80::1%25eth0]", "[v1.fe80]")
                r = _raw_http(port, "GET / HTTP/1.1\r\nHost: $good\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 200")
            end
        end

        @testset "HTTP version unsupported → 505 (RFC 9112 §2.3)" begin
            for ver in ("HTTP/2.0", "HTTP/9.9", "HTTP/0.9", "HTTP/1.2")
                r = _raw_http(port, "GET / $ver\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 505")
            end
            r = _raw_http(port, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
            @test startswith(r, "HTTP/1.1 505")
        end

        @testset "absolute-form target (RFC 9112 §3.2.2)" begin
            r = _raw_http(port, "GET http://127.0.0.1:$port/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "ok")
            r = _raw_http(port, "GET http://127.0.0.1:$port/q?a=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test endswith(r, "1")
            r = _raw_http(port, "GET https://example.com/q?a=2 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test endswith(r, "2")

            # The target authority replaces the client Host (RFC 9112 §3.2.2).
            r = _raw_http(port, "GET http://target.example:8080/host HTTP/1.1\r\nHost: wrong.example\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "target.example:8080")

            # Malformed authority in an absolute-form target → 400.
            r = _raw_http(port, "GET http://bad:xyz/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 400")
        end

        @testset "Repeated request field lines combine (RFC 9110 §5.3)" begin
            r = _raw_http(port, "GET /hdr HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n" *
                                 "Accept-Encoding: br;q=0.5\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "gzip, br;q=0.5")

            r = _raw_http(port, "GET /xhdr HTTP/1.1\r\nHost: x\r\nX-Test: one\r\n" *
                                 "X-Test: two\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "one, two")
        end

        @testset "204/304 responses carry no body (RFC 9110 §15.4.5/§15.5.5)" begin
            r204 = _raw_http(port, "GET /nocontent HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r204, "HTTP/1.1 204")
            @test !occursin("should-vanish", r204)
            r304 = _raw_http(port, "GET /notmodified HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r304, "HTTP/1.1 304")
            @test !occursin("should-vanish", r304)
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

        @testset "Expect: 100-continue (RFC 9110 §10.1.1)" begin
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n" *
                        "Expect: 100-continue\r\nConnection: close\r\n\r\n")
            interim = String(readuntil(sock, "\r\n\r\n"))
            @test startswith(interim, "HTTP/1.1 100 Continue")
            write(sock, "hello")
            resp = String(read(sock))
            close(sock)
            @test startswith(resp, "HTTP/1.1 200")
            @test endswith(resp, "got:hello")
            # Unknown expectations are ignored (allowed; no 417 required).
            r = _raw_http(port, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n" *
                                 "Expect: bogus\r\nConnection: close\r\n\r\nhello")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "got:hello")
        end

        @testset "auto-HEAD and 405 Allow (RFC 9110 §9.1, §15.5.6)" begin
            r = _raw_http(port, "HEAD /onlyget HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test endswith(r, "\r\n\r\n")          # no body on the wire
            r405 = _raw_http(port, "POST /onlyget HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r405, "HTTP/1.1 405")
            @test occursin("Allow: GET, HEAD", r405)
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

    @testset "Response header injection guard (RFC 9110 §5.5)" begin
        app = App()
        route!(app, :get, "/inject") do req; text("ok") end
        app = use(app, (req, next) -> begin
            r = next()
            if r isa Response
                push!(r.headers, "X-Bad" => "v\r\nX-Pwned: yes")
                push!(r.headers, "Content-Length" => "999")
            end
            return r
        end)
        with_server(app) do port
            r = _raw_http(port, "GET /inject HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(r, "HTTP/1.1 200")
            @test !occursin("X-Pwned", r)
            @test !occursin("X-Bad:", r)
            @test !occursin("Content-Length: 999", r)
            @test endswith(r, "ok")
        end
    end
end

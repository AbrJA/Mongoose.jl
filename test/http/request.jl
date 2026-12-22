@testset "Request features" begin
    @testset "Headers are case-insensitive" begin
        s = App()
        route!(s, :get, "/headers") do req
            val = header(req, "x-custom-header")
            text(isnothing(val) ? "missing" : val)
        end
        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/headers";
                status_exception=false,
                headers=["X-Custom-Header" => "hello"])
            @test String(resp.body) == "hello"
        end
    end

    @testset "Context per request" begin
        s = App()
        route!(s, :get, "/ctx") do req
            c = context(req)
            c[:user_id] = 42
            uid = c[:user_id]
            text("uid=$uid")
        end
        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/ctx"; status_exception=false)
            @test String(resp.body) == "uid=42"
        end
    end

    @testset "Query parameters parsed" begin
        s = App()
        route!(s, :get, "/q") do req
            a = get(parsequery(req), "a", "")
            b = get(parsequery(req), "b", "")
            text("$a,$b")
        end
        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/q?a=1&b=hello"; status_exception=false)
            @test String(resp.body) == "1,hello"
        end
    end

    @testset "Remote address from the C connection" begin
        s = App()
        route!(s, :get, "/remote") do req
            addr = req.remote_addr
            text(isnothing(addr) ? "none" : addr)
        end
        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/remote"; status_exception=false)
            # Loopback client: the peer IP is the machine's own loopback.
            @test occursin("127.0.0.1", String(resp.body))
        end
    end

    @testset "Chunked request body (RFC 9112 §7.1)" begin
        # Regression: the adapter used to re-decode Mongoose's already-decoded
        # body via an unbound name, so every chunked request hung.
        s = App()
        route!(s, :post, "/chunked") do req
            text("len=$(length(req.body)):$(req.body)")
        end
        with_server(s) do port
            # An IO body with no Content-Length makes HTTP.jl use chunked TE.
            resp = HTTP.request("POST", "http://127.0.0.1:$port/chunked";
                body=IOBuffer("hello chunked"), status_exception=false)
            @test resp.status == 200
            @test String(resp.body) == "len=13:hello chunked"
        end
    end

    @testset "Chunked payload that looks chunked is not double-decoded" begin
        s = App()
        route!(s, :post, "/chunked2") do req
            text(req.body)
        end
        with_server(s) do port
            payload = "5\r\nhello\r\n0\r\n\r\n"
            resp = HTTP.request("POST", "http://127.0.0.1:$port/chunked2";
                body=IOBuffer(payload), status_exception=false)
            @test resp.status == 200
            @test String(resp.body) == payload
        end
    end
end


@testset "Multipart chunked request (strict parser)" begin
    s = App()
    route!(s, :post, "/mp") do req
        parts = parsemultipart_parts(req)
        files = [v for (k, v) in parts if k == "file" && v isa MultipartFile]
        json((parts = length(parts), files = length(files), data = String(files[1].data)))
    end
    with_server(s) do port
        b = "ChunkBoundary"
        raw = "--$b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"f.bin\"\r\n\r\n" *
              "payload-bytes\r\n--$b--\r\n"
        resp = HTTP.request("POST", "http://127.0.0.1:$port/mp";
            headers=["Content-Type" => "multipart/form-data; boundary=$b"],
            body=IOBuffer(raw), status_exception=false, retry=false)
        @test resp.status == 200
        j = JSON.parse(String(resp.body))
        @test j["parts"] == 1
        @test j["files"] == 1
        @test j["data"] == "payload-bytes"
    end
end

@testset "Async Connection: close is echoed and drained" begin
    # _http_job echoes close; the drain loop marks draining (RFC 7230 §6.3).
    s = App(2)
    route!(s, :get, "/close") do req; text("bye") end
    with_server(s) do port
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /close HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        head = readuntil(sock, "\r\n\r\n")
        @test contains(head, "200 OK")
        @test contains(lowercase(head), "connection: close")
        len = parse(Int, match(r"content-length: (\d+)"i, head).captures[1])
        @test String(read(sock, len)) == "bye"
        @test eof(sock)   # server closed its side after draining
        close(sock)
    end
end

@testset "Oversized body rejected (413) after buffering" begin
    s = App(max_body_bytes=1024)
    route!(s, :post, "/echo") do req; text("got") end
    with_server(s) do port
        # Early rejection is gone: mongoose buffers the body (bounded by its
        # 8 MiB ceiling) and the message-complete path answers 413.
        r = HTTP.post("http://127.0.0.1:$port/echo"; body=repeat("x", 4096),
                      status_exception=false, retry=false)
        @test r.status == 413
        @test HTTP.get("http://127.0.0.1:$port/echo"; status_exception=false,
                       retry=false).status == 405     # server healthy
    end
end

@testset "Unknown HTTP method answers 501, never 500" begin
    s = App()
    route!(s, :get, "/known") do req; text("ok") end
    with_server(s) do port
        # Wire method token outside the supported seven: parse_method → :unknown.
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "BREW /known HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        resp = String(read(sock))
        @test startswith(resp, "HTTP/1.1 501")
        close(sock)

        sock2 = Sockets.connect("127.0.0.1", port)
        write(sock2, "BREW /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        resp2 = String(read(sock2))
        @test startswith(resp2, "HTTP/1.1 501")
        close(sock2)
    end
end

@testset "CL+TE request smuggling is dropped" begin
    s = App()
    route!(s, :post, "/echo") do req; text("len=$(sizeof(body(req)))") end
    with_server(s) do port
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n" *
                    "Transfer-Encoding: chunked\r\n\r\n6\r\nhello!\r\n0\r\n\r\n")
        drained = @async read(sock)
        @test timedwait(() -> istaskdone(drained), 3.0; pollint=0.05) == :ok
        @test istaskdone(drained) && isempty(fetch(drained))
        close(sock)

        # Plain chunked still works.
        sock2 = Sockets.connect("127.0.0.1", port)
        write(sock2, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n" *
                     "Connection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
        resp = String(read(sock2))
        @test contains(resp, "200 OK")
        @test contains(resp, "len=5")
        close(sock2)
    end
end

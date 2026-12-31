@testset "Request constructors" begin
    @testset "Full constructor" begin
        req = Request(:get, "/test?q=1", "/test",
            Dict("q" => "1"),
            Headers(["content-type" => "text/plain"]),
            "")
        @test req.method == :get
        @test req.uri == "/test?q=1"
        @test req.path == "/test"
        @test parsequery(req)["q"] == "1"
        @test req.body == ""
    end

    @testset "Vector headers convenience" begin
        req = Request(:post, "/data", "/data",
            Dict{String,String}(),
            ["content-type" => "application/json"],
            """{"key":"val"}""")
        @test req.headers isa Headers
        @test get(req.headers, "content-type", "") == "application/json"
    end

    @testset "Auto-strip query" begin
        req = Request(:get, "/search?q=hello",
            Dict("q" => "hello"),
            Headers(),
            "")
        @test req.path == "/search"
    end

    @testset "remote_addr field" begin
        req = Request(:get, "/", "/", Dict{String,String}(), Headers(), "")
        @test req.remote_addr === nothing          # default: transport-less
        req2 = Request(:get, "/", "/", Dict{String,String}(), Headers(), "",
            nothing, "10.0.0.9")
        @test req2.remote_addr == "10.0.0.9"
    end
end

@testset "Headers" begin
    @testset "Empty headers" begin
        h = Headers()
        @test isempty(h)
        @test length(h) == 0
    end

    @testset "Get with case insensitivity" begin
        h = Headers(["content-type" => "text/html", "x-custom" => "value"])
        @test get(h, "content-type", "") == "text/html"
        @test get(h, "Content-Type", "") == "text/html"
        @test get(h, "CONTENT-TYPE", "") == "text/html"
    end

    @testset "haskey" begin
        h = Headers(["authorization" => "Bearer token"])
        @test haskey(h, "authorization")
        @test haskey(h, "Authorization")
        @test !haskey(h, "x-missing")
    end

    @testset "Case-insensitive matching is allocation-free" begin
        # Mixed-case stored keys are the response-header norm (mergeheaders et
        # al.); lookups must fold case per byte instead of allocating lowercase.
        mixed = Headers(["Content-Type" => "text/plain", "X-Custom" => "1"])
        lower = Headers(["content-type" => "text/plain"])
        @test get(mixed, "content-type", "") == "text/plain"
        @test get(mixed, "Content-Type", "") == "text/plain"
        @test get(mixed, "X-CUSTOM", "") == "1"
        @test haskey(mixed, "x-custom")
        @test !haskey(mixed, "x-missing")
        @test @allocated(get(mixed, "connection", nothing)) == 0
        @test @allocated(get(mixed, "Content-Type", nothing)) == 0
        @test @allocated(haskey(mixed, "x-custom")) == 0
        @test @allocated(get(lower, "Content-Type", nothing)) == 0
    end

    @testset "Comma-separated token matching (_has_token)" begin
        H = Mongoose.Kernel._has_token
        @test H("close", "close")
        @test H("Close", "close")
        @test H("keep-alive, close", "close")
        @test H("KEEP-ALIVE,\tCLOSE", "close")
        @test H(" x , close ", "close")
        @test !H("closed", "close")
        @test !H("close-x", "close")
        @test !H("keep-alive", "close")
        @test !H(",", "close")
        @test !H("", "close")
        @test @allocated(H("keep-alive", "close")) == 0
        @test @allocated(H("keep-alive, close", "close")) == 0
    end

    @testset "Default value for missing key" begin
        h = Headers(["a" => "1"])
        @test get(h, "b", "default") == "default"
    end

    @testset "Iteration" begin
        pairs = ["a" => "1", "b" => "2"]
        h = Headers(pairs)
        collected = collect(h)
        @test length(collected) == 2
    end
end

@testset "Headers mutation helpers" begin
    h = Headers(["A" => "1", "b" => "2"])
    push!(h, "C", "3")
    @test h.data == ["A" => "1", "b" => "2", "C" => "3"]
    delete!(h, "a")                       # case-insensitive
    @test h.data == ["b" => "2", "C" => "3"]
    delete!(h, "missing")                 # no-op
    @test length(h) == 2
end

@testset "Request keyword constructor" begin
    req = Request(; method=:get, uri="/x?q=1", headers=("x-a" => "1",), body="b")
    @test req.path == "/x"
    @test req.uri == "/x?q=1"
    @test get(req.headers, "x-a", "") == "1"
    @test req.body == "b"
    @test Request(; method=:post, uri="/p").path == "/p"
end

@testset "Header normalization (asheaders + Headers constructors)" begin
    h = Headers(["a" => "1"])
    @test Mongoose.asheaders(h) === h
    @test Mongoose.asheaders("a" => "1").data == ["a" => "1"]
    @test Mongoose.asheaders(("a" => "1", "b" => "2")).data == ["a" => "1", "b" => "2"]
    @test Mongoose.asheaders([("a" => "1")]).data == ["a" => "1"]
    @test isempty(Mongoose.asheaders(String[]).data)
    @test isempty(Mongoose.asheaders(nothing).data)

    # String-ish pair entries are converted, not rejected.
    ss = SubString("abc", 1, 1)
    @test Mongoose.asheaders([ss => ss]).data == ["a" => "a"]
    @test_throws ArgumentError Mongoose.asheaders(["not a pair"])

    # Constructors: pair / tuple / empty-untyped vector.
    @test Headers("a" => "1").data == ["a" => "1"]
    @test Headers(("a" => "1", "b" => "2")).data == ["a" => "1", "b" => "2"]
    @test isempty(Headers([]))
end

@testset "Request header inputs" begin
    req = Request(:get, "/", "/", Dict{String,String}(), ("x-a" => "1",), "")
    @test get(req.headers, "x-a", "") == "1"
    req2 = Request(:get, "/", Dict{String,String}(), Headers(["x-b" => "2"]), "")
    @test get(req2.headers, "x-b", "") == "2"
end

@testset "Context" begin
    @testset "context() creates dict lazily" begin
        req = Request(:get, "/", "/", Dict{String,String}(), Headers(), "")
        @test req.context === nothing
        c = context(req)
        @test c isa Dict{Symbol,Any}
        @test req.context !== nothing
    end

    @testset "context() returns same dict" begin
        req = Request(:get, "/", "/", Dict{String,String}(), Headers(), "")
        c1 = context(req)
        c1[:key] = "value"
        c2 = context(req)
        @test c1 === c2
        @test c2[:key] == "value"
    end
end

@testset "Query parameter helpers" begin
    @testset "String query param" begin
        req = Request(:get, "/search?q=hello&page=2", "/search",
            Dict("q" => "hello", "page" => "2"), Headers(), "")
        @test query(req, "q") == "hello"
        @test query(req, "missing") === nothing
        @test query(req, "q", "") == "hello"
        @test query(req, "missing", "default") == "default"
    end

    @testset "Integer query param" begin
        req = Request(:get, "/list?page=3&limit=50", "/list",
            Dict("page" => "3", "limit" => "50"), Headers(), "")
        @test query(req, "page", 1) == 3
        @test query(req, "limit", 20) == 50
        @test query(req, "offset", 0) == 0
    end

    @testset "Invalid integer returns default" begin
        req = Request(:get, "/list?page=abc", "/list",
            Dict("page" => "abc"), Headers(), "")
        @test query(req, "page", 1) == 1
    end

    @testset "Float query param" begin
        req = Request(:get, "/calc?rate=3.14", "/calc",
            Dict("rate" => "3.14"), Headers(), "")
        @test query(req, "rate", 0.0) ≈ 3.14
        @test query(req, "missing", 1.0) == 1.0
    end

    @testset "Bool query param" begin
        req = Request(:get, "/flags?debug=true&verbose=1&off=false", "/flags",
            Dict("debug" => "true", "verbose" => "1", "off" => "false"), Headers(), "")
        @test query(req, "debug", false) == true
        @test query(req, "verbose", false) == true
        @test query(req, "off", true) == false
        @test query(req, "missing", false) == false
    end
end

@testset "lazy query parsing" begin
    # Pre-parsed (tests/FakeTransport): returned as-is.
    r1 = Request(:get, "/q?a=1", Dict("a" => "1"), Pair{String,String}[], "")
    @test hasquery(r1)
    @test parsequery(r1) === r1.query

    # Transport-shaped: raw query string, parsed on first access and memoized.
    r2 = Request(:get, "/q?a=1&b=2", "/q", nothing, "a=1&b=2", Headers(), "")
    @test r2.query === nothing
    @test hasquery(r2)
    @test parsequery(r2) == Dict("a" => "1", "b" => "2")
    @test parsequery(r2) === r2.query
    @test query(r2, "a") == "1"
    @test query(r2, "page", 2) == 2

    # No query: no parsing/allocation in query helpers; empty dict if parsed.
    r3 = Request(:get, "/q", "/q", nothing, "", Headers(), "")
    @test !hasquery(r3)
    @test query(r3, "missing") === nothing
    @test query(r3, "missing", "none") == "none"
    @test query(r3, "missing", 0) == 0
    @test query(r3, "missing", false) === false
    @test r3.query === nothing
    @test isempty(parsequery(r3))

    # Empty pre-parsed query is still "no query".
    r4 = Request(:get, "/q", Dict{String,String}(), Pair{String,String}[], "")
    @test !hasquery(r4)
end

@testset "Media type helpers" begin
    @test mediatype("application/json") == "application/json"
    @test mediatype("  Application/JSON ; charset=utf-8") == "application/json"
    @test mediatype("multipart/form-data; boundary=\"a;b\"") == "multipart/form-data"
    @test mediatype("") == ""
    @test mediatype("; charset=utf-8") == ""
    @test ismediatype("application/json; charset=utf-8", "application/json")
    @test ismediatype("APPLICATION/JSON", "application/json")
    @test ismediatype("  application/json  ", "APPLICATION/JSON")
    @test ismediatype("multipart/form-data; boundary=\"a;b\"", "multipart/form-data")
    @test !ismediatype("application/jsonx", "application/json")
    @test !ismediatype("", "application/json")

    req = Request(:post, "/", "/", Dict{String,String}(), Headers(), "")
    @test mediatype(req) === nothing
    @test !ismediatype(req, "application/json")
    json_req = Request(:post, "/", "/", Dict{String,String}(),
        Headers(["Content-Type" => "Application/JSON; charset=utf-8"]), "{}")
    @test mediatype(json_req) == "application/json"
    @test ismediatype(json_req, "application/json")
    @test ismediatype(json_req, "APPLICATION/JSON")
    @test !ismediatype(json_req, "text/plain")
end

@testset "Body parsing helpers" begin
    @testset "body(req) returns raw body" begin
        req = Request(:post, "/data", "/data",
            Dict{String,String}(), Headers(), "raw body content")
        @test body(req) == "raw body content"
    end

    @testset "parseform() media type" begin
        headers = ["content-type" => "Application/X-WWW-Form-Urlencoded; charset=UTF-8"]
        req = Request(:post, "/data", "/data", Dict{String,String}(), headers, "a=1&b=2")
        @test parseform(req) == Dict("a" => "1", "b" => "2")
        req_ows = Request(:post, "/data", "/data", Dict{String,String}(),
            ["content-type" => "  application/x-www-form-urlencoded"], "a=1")
        @test parseform(req_ows) == Dict("a" => "1")
        req_bad = Request(:post, "/data", "/data", Dict{String,String}(),
            ["content-type" => "application/x-www-form-urlencodedx"], "a=1")
        @test_throws UnsupportedMediaTypeError parseform(req_bad)
    end
end

@testset "JSON integration" begin
    @testset "json() with Dict" begin
        resp = json(Dict("key" => "value"))
        @test resp.status == 200
        @test contains(resp.body, "\"key\"")
        @test contains(resp.body, "\"value\"")
        @test any(p -> contains(p.second, "application/json"), resp.headers)
    end

    @testset "json() with NamedTuple" begin
        resp = json((id=1, name="test"))
        @test resp.status == 200
        @test contains(resp.body, "\"id\"")
        @test contains(resp.body, "\"name\"")
    end

    @testset "json() with custom status" begin
        resp = json(Dict("error" => "not found"); status=404)
        @test resp.status == 404
    end

    @testset "parsejson(req) parses body" begin
        req = Request(:post, "/", "/",
            Dict{String,String}(),
            Headers(["content-type" => "application/json"]),
            """{"hello":"world"}""")
        data = parsejson(req)
        @test data isa AbstractDict
        @test data["hello"] == "world"
    end

    @testset "json(req) fails loudly (moved to parsejson)" begin
        req = Request(:post, "/", "/", Dict{String,String}(), Headers(), "{}")
        @test_throws ArgumentError json(req)
    end

    @testset "parsejson(req, T) typed" begin
        struct TypedJSONPayload
            id::Int
            name::String
        end
        req = Request(:post, "/", "/", Dict{String,String}(), Headers(),
            """{"id":7,"name":"Ada"}""")
        p = parsejson(req, TypedJSONPayload)
        @test p isa TypedJSONPayload
        @test p.id == 7
        @test p.name == "Ada"

        req_extra = Request(:post, "/", "/", Dict{String,String}(), Headers(),
            """{"id":7,"name":"Ada","extra":1}""")
        @test parsejson(req_extra, TypedJSONPayload).id == 7
        @test_throws BadRequestError parsejson(req_extra, TypedJSONPayload; unknown_fields=:error)

        req_bad = Request(:post, "/", "/", Dict{String,String}(), Headers(),
            """{"id":"bad","name":"Ada"}""")
        @test_throws BadRequestError parsejson(req_bad, TypedJSONPayload)
    end
end

@testset "Multipart parsing" begin
    @testset "Parse simple multipart" begin
        boundary = "----WebKitFormBoundary7MA4YWxkTrZu0gW"
        body_content = "------WebKitFormBoundary7MA4YWxkTrZu0gW\r\n" *
            "Content-Disposition: form-data; name=\"field1\"\r\n\r\n" *
            "value1\r\n" *
            "------WebKitFormBoundary7MA4YWxkTrZu0gW\r\n" *
            "Content-Disposition: form-data; name=\"file\"; filename=\"test.txt\"\r\n" *
            "Content-Type: text/plain\r\n\r\n" *
            "file content here\r\n" *
            "------WebKitFormBoundary7MA4YWxkTrZu0gW--"
        req = Request(:post, "/upload", "/upload",
            Dict{String,String}(),
            Headers(["content-type" => "multipart/form-data; boundary=----WebKitFormBoundary7MA4YWxkTrZu0gW"]),
            body_content)
        parts = parsemultipart(req)
        @test parts["field1"] == "value1"
        @test parts["file"] isa MultipartFile
        @test parts["file"].filename == "test.txt"
        @test parts["file"].content_type == "text/plain"
        @test String(parts["file"].data) == "file content here"
    end

    @testset "Wrong content type throws" begin
        req = Request(:post, "/upload", "/upload",
            Dict{String,String}(),
            Headers(["content-type" => "application/json"]),
            "{}")
        @test_throws UnsupportedMediaTypeError parsemultipart(req)
    end
end


@testset "parser robustness (fuzz-ish, never throws)" begin
    import Mongoose.Kernel: urldecode, parsequery
    # Deterministic LCG over arbitrary bytes; the untrusted-input parsers must
    # never throw regardless of the payload.
    x = UInt64(0x12345678)
    for _ in 1:400
        x = x * 6364136223846793005 + 1442695040888963407
        n = Int(x % 65)
        bytes = UInt8[]
        for _ in 1:n
            x = x * 6364136223846793005 + 1442695040888963407
            push!(bytes, UInt8((x >> 24) & 0xff))
        end
        s = String(copy(bytes))
        @test parsequery(s) isa Dict{String,String}
        @test urldecode(bytes, 1, length(bytes)) isa String
        @test Mongoose.Kernel._extract_boundary(s) isa String
        req = Request(:get, "/", "/", Dict{String,String}(), Headers(["cookie" => s]), "")
        @test Mongoose.parsecookies(req) isa Dict{String,String}
        mreq = Request(:post, "/", "/", Dict{String,String}(),
            Headers(["content-type" => "multipart/form-data; boundary=$s"]), s)
        # Empty/unparseable boundaries are a typed 400, never a raw exception.
        mresult = try
            Mongoose.parsemultipart(mreq) isa Dict
        catch e
            e isa Mongoose.HTTPError
        end
        @test mresult
    end
end

@testset "Headers dict views + Request display" begin
    h = Headers(["Content-Type" => "text/plain", "Set-Cookie" => "a=1", "Set-Cookie" => "b=2"])
    @test collect(keys(h)) == ["Content-Type", "Set-Cookie", "Set-Cookie"]
    @test collect(values(h)) == ["text/plain", "a=1", "b=2"]
    @test pairs(h) === h.data
    @test Dict(pairs(h))["Content-Type"] == "text/plain"
    @test Dict(h)["Set-Cookie"] == "b=2"   # last wins, like Dict iteration

    req = Request(; method=:post, uri="/x?a=1", headers=h, body="hello")
    s = sprint(show, req)
    @test contains(s, "POST /x?a=1")
    @test contains(s, "3 headers")
    @test contains(s, "5-byte body")
    @test !contains(sprint(show, Request(; method=:get, uri="/y")), "body")
    @test contains(sprint(show, Request(; method=:get, uri="/y", headers=["A" => "b"])), "1 header")
end

@testset "quoted multipart boundary" begin
    body = "--BOUND\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--BOUND--\r\n"
    req = Request(:post, "/", "/", Dict{String,String}(),
        Headers(["content-type" => "multipart/form-data; boundary=\"BOUND\""]), body)
    parts = parsemultipart(req)
    @test parts["a"] == "1"
end

_mp_test_req(body::String, ct::String="multipart/form-data; boundary=B") =
    Request(:post, "/upload", "/upload", Dict{String,String}(),
            Headers(["content-type" => ct]), body)

@testset "Strict multipart parser (RFC 2046/7578 + ordered parts)" begin
    @testset "Binary data, text fields, order and duplicates" begin
        allbytes = UInt8.(0:255)
        body = String(vcat(
            codeunits("--B\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhello\r\n"),
            codeunits("--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\n" *
                      "Content-Type: application/octet-stream\r\n\r\n"),
            allbytes,
            codeunits("\r\n--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"b.bin\"\r\n\r\n" *
                      "second\r\n--B--\r\n")))
        req = _mp_test_req(body)
        parts = parsemultipart_parts(req)
        @test length(parts) == 3
        @test parts[1] == ("note" => "hello")
        @test parts[2].first == "file" && parts[2].second isa MultipartFile
        f = parts[2].second::MultipartFile
        @test f.name == "file"
        @test f.filename == "a.bin"
        @test f.content_type == "application/octet-stream"
        @test f.data == allbytes
        f2 = parts[3].second::MultipartFile
        @test f2.filename == "b.bin"
        @test f2.data == Vector{UInt8}("second")

        d = parsemultipart(req)
        @test d["note"] == "hello"
        @test (d["file"]::MultipartFile).filename == "b.bin"  # Dict wrapper: last wins
    end

    @testset "Empty file, unselected inputs, defaults, boundary-like data" begin
        body = String(vcat(
            # zero-byte uploaded file (3 CRLF: header terminator + empty body CRLF)
            codeunits("--x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"empty.bin\"\r\n\r\n\r\n--x\r\n"),
            # unselected inputs before/after are ignored
            codeunits("Content-Disposition: form-data; name=\"file\"; filename=\"\"\r\n\r\nignore\r\n--x\r\n"),
            codeunits("Content-Disposition: form-data; name=\"file\"; filename=\"\"\r\n\r\nignore2\r\n--x\r\n"),
            # no part Content-Type -> default; content contains boundary-like lines
            codeunits("Content-Disposition: FORM-DATA; filename=\"b.bin\"; name=\"file\"; extra=\"v\"\r\n\r\n" *
                      " --x-not-a-delimiter\r\nline\r\n--x--\r\n")))
        parts = parsemultipart_parts(_mp_test_req(body, "multipart/form-data; boundary=x"))
        @test length(parts) == 2
        empty = parts[1].second::MultipartFile
        @test empty.filename == "empty.bin"
        @test isempty(empty.data)
        f = parts[2].second::MultipartFile
        @test f.filename == "b.bin"
        @test f.content_type == "application/octet-stream"
        @test f.data == Vector{UInt8}(" --x-not-a-delimiter\r\nline")

        # zero-byte body encoded with delimiter directly after header terminator
        b2 = String(vcat(
            codeunits("--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"e\"\r\n\r\n"),
            codeunits("--B--")))
        p2 = parsemultipart_parts(_mp_test_req(b2))
        @test length(p2) == 1
        @test isempty((p2[1].second::MultipartFile).data)

        # only unselected inputs -> no parts
        b3 = "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\"\r\n\r\nx\r\n--B--\r\n"
        @test isempty(parsemultipart_parts(_mp_test_req(b3)))
    end

    @testset "Quoted boundaries, parameters, preamble and epilogue" begin
        for (bname, ct) in (("quoted:boundary", "multipart/form-data; boundary=\"quoted:boundary\""),
                            ("BOUND", "multipart/form-data; boundary=\"BOUND\""),
                            ("a/b?c=d", "multipart/form-data; boundary=\"a/b?c=d\""))
            body = "--$bname\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--$bname--"
            parts = parsemultipart_parts(_mp_test_req(body, ct))
            @test parts == ["a" => "1"]
        end
        # media type and parameter names are case-insensitive
        body_ci = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n"
        @test parsemultipart_parts(_mp_test_req(body_ci,
            "Multipart/Form-Data; charset=utf-8; BOUNDARY=B")) == ["a" => "1"]
        # preamble before first delimiter and epilogue after close are ignored
        body = "preamble\r\n--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B--\r\nepilogue"
        @test parsemultipart_parts(_mp_test_req(body)) == ["a" => "v"]
        # transport padding after boundary line
        body = "--B  \t\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B--  \r\n"
        @test parsemultipart_parts(_mp_test_req(body)) == ["a" => "v"]
        # only closing delimiter -> syntactically valid, zero parts
        @test isempty(parsemultipart_parts(_mp_test_req("--B--\r\n")))
        # escaped quote in filename
        body = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a\\\"b.txt\"\r\n\r\nx\r\n--B--\r\n"
        f = first(parsemultipart_parts(_mp_test_req(body))).second::MultipartFile
        @test f.filename == "a\"b.txt"
    end

    @testset "Unsupported media types and invalid boundaries" begin
        for ct in ("", "application/json", "text/plain", "multipart/mixed",
                   "multipart/form-datax", "application/x-www-form-urlencoded")
            @test_throws UnsupportedMediaTypeError parsemultipart_parts(_mp_test_req("--B--\r\n", ct))
        end
        for ct in ("multipart/form-data",
                   "multipart/form-data; boundary",
                   "multipart/form-data; boundary=",
                   "multipart/form-data; boundary=\"\"",
                   "multipart/form-data; boundary=a@b",
                   "multipart/form-data; boundary=\"a@b\"",
                   "multipart/form-data; boundary=\"bad;done\"",
                   "multipart/form-data; boundary=\"unterminated",
                   "multipart/form-data; boundary=" * repeat("a", 71),
                   "multipart/form-data; boundary=\"ends \"")
            @test_throws BadRequestError parsemultipart_parts(_mp_test_req("--B--\r\n", ct))
        end
    end

    @testset "Malformed framing and headers -> 400" begin
        ct = "multipart/form-data; boundary=B"
        bad = String[
            "",
            "--B",
            "--B--x",
            "--B\r\n",
            "--B--garbage",
            "--C\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--C--",
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n",       # no closing
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B",   # incomplete delimiter
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B-",
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv",          # truncated part
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--C--", # mismatched
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B--garbage",
            "--B\r\nNoColonHeader\r\n\r\nv\r\n--B--",
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B\r\nNoColon\r\n--B--",
            "--B\r\n\r\nv\r\n--B--",                                               # missing headers
            "--B\r\nContent-Disposition: attachment; name=\"a\"\r\n\r\nv\r\n--B--",
            "--B\r\nContent-Disposition: form-data\r\n\r\nv\r\n--B--",             # missing name
            "--B\r\nContent-Disposition: form-data; name=\"unterminated\r\n\r\nv\r\n--B--",
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\nv\r\n--B--",
            "--B\nContent-Disposition: form-data; name=\"a\"\n\nv\n--B--",        # LF-only framing
            "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B--",
        ]
        # last entry is actually valid (sanity for the helper); remove it
        pop!(bad)
        for body in bad
            @test_throws BadRequestError parsemultipart_parts(_mp_test_req(body, ct))
        end
        @test parsemultipart_parts(_mp_test_req("--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--B--", ct)) == ["a" => "v"]
    end

    @testset "_extract_boundary compatibility" begin
        @test Mongoose.Kernel._extract_boundary("multipart/form-data; boundary=\"BOUND\"") == "BOUND"
        @test Mongoose.Kernel._extract_boundary("multipart/form-data; boundary=B") == "B"
        @test Mongoose.Kernel._extract_boundary("not a content type") == ""
    end

    @testset "parsemultipart_each and parsemultipart_file" begin
        allbytes = UInt8[1, 2, 3, 4]
        body = String(vcat(
            codeunits("--B\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhello\r\n"),
            codeunits("--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\n" *
                      "Content-Type: application/octet-stream\r\n\r\n"),
            allbytes,
            codeunits("\r\n--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"b.bin\"\r\n\r\n" *
                      "second\r\n--B--\r\n")))
        req = _mp_test_req(body)

        names = String[]
        values = Any[]
        parsemultipart_each(req) do name, value
            push!(names, name)
            push!(values, value)
        end
        @test names == ["note", "file", "file"]
        @test values[1] == "hello"
        @test (values[2]::MultipartFile).filename == "a.bin"
        @test (values[3]::MultipartFile).filename == "b.bin"

        explicit_names = String[]
        parsemultipart_each(req, (name, value) -> push!(explicit_names, name))
        @test explicit_names == ["note", "file", "file"]

        f = parsemultipart_file(req)
        @test f isa MultipartFile
        @test f.filename == "a.bin"
        @test f.content_type == "application/octet-stream"
        @test f.data isa SubArray
        @test f.data == allbytes
        @test parsemultipart_file(_mp_test_req(
            "--B\r\nContent-Disposition: form-data; name=\"custom\"; filename=\"c.txt\"\r\n\r\nx\r\n--B--\r\n"),
            "custom") isa MultipartFile
        @test parsemultipart_file(req, "missing") === nothing
        @test parsemultipart_file(req, "note") === nothing
        @test parsemultipart_file(_mp_test_req(
            "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\"\r\n\r\na\r\n--B--\r\n")) === nothing

        called = Ref(0)
        bad = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n"
        @test_throws BadRequestError parsemultipart_each(_mp_test_req(bad)) do name, value
            called[] += 1
        end
        @test called[] == 0
        @test_throws BadRequestError parsemultipart_file(_mp_test_req(
            "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n\r\ndata\r\n--B\r\n" *
            "Malformed"))
    end
end

@testset "request header combining (RFC 9110 §5.3)" begin
    C = Mongoose.Kernel._combine_request_headers
    h = Headers([
        "Accept-Encoding" => "gzip",
        "accept-encoding" => "br;q=0.5",
        "Connection" => "keep-alive",
        "Connection" => "close",
        "Cookie" => "a=1",
        "Cookie" => "b=2",
        "Set-Cookie" => "x=1",
        "Set-Cookie" => "x=2",
        "X-Empty" => "",
        "x-empty" => "v",
    ])
    c = C(h)
    @test get(c, "accept-encoding", "") == "gzip, br;q=0.5"
    @test get(c, "connection", "") == "keep-alive, close"
    @test get(c, "cookie", "") == "a=1; b=2"
    @test [p.second for p in c if lowercase(p.first) == "set-cookie"] == ["x=1", "x=2"]
    @test get(c, "x-empty", "") == "v"
    @test count(p -> lowercase(p.first) == "accept-encoding", c) == 1

    unique = Headers(["A" => "1", "B" => "2"])
    @test C(unique) === unique
end

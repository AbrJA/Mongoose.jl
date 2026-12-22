@testset "Compress middleware (Accept-Encoding/Vary)" begin
    function gz_app()
        app = App()
        route!(app, :get, "/big") do req
            text(repeat("compressible payload ", 40))
        end
        route!(app, :get, "/big-vary") do req
            Response(200, ["Content-Type" => "text/plain", "Vary" => "Origin"],
                     repeat("compressible payload ", 40))
        end
        route!(app, :get, "/big-already-vary") do req
            Response(200, ["Content-Type" => "text/plain", "Vary" => "Accept-Encoding"],
                     repeat("compressible payload ", 40))
        end
        route!(app, :get, "/small") do req; text("tiny") end
        return use(app, compress(min_size_bytes=32))
    end
    client = Mongoose.FakeTransport(gz_app())
    base = String(client(:get, "/big").body)
    @test ncodeunits(base) > 32
    gzip_ok = ("gzip", "gzip;q=0.5", "GZIP; Q=0.5", "br, gzip", "gzip;q=0.001", "*", "*, gzip")
    gzip_no = ("gzip;q=0", "gzip;q=0.000", "*, gzip;q=0", "gzip;q=0, *", "gzip;q=0.0",
               "identity", "br", "")
    for ae in gzip_ok
        r = client(:get, "/big"; headers=["Accept-Encoding" => ae])
        @test get(r.headers, "content-encoding", "") == "gzip"
        @test occursin("accept-encoding", lowercase(get(r.headers, "vary", "")))
        @test String(CodecZlib.transcode(CodecZlib.GzipDecompressor, Vector{UInt8}(r.body))) == base
    end
    for ae in gzip_no
        r = client(:get, "/big"; headers=["Accept-Encoding" => ae])
        @test get(r.headers, "content-encoding", "") == ""
        @test String(r.body) == base
    end
    # Missing header behaves like no gzip support.
    r = client(:get, "/big")
    @test get(r.headers, "content-encoding", "") == ""

    # Existing Vary tokens are merged with Accept-Encoding; no duplicate line.
    r = client(:get, "/big-vary"; headers=["Accept-Encoding" => "gzip"])
    @test get(r.headers, "content-encoding", "") == "gzip"
    @test get(r.headers, "vary", "") == "Origin, Accept-Encoding"
    @test count(p -> lowercase(p.first) == "vary", r.headers) == 1
    r = client(:get, "/big-already-vary"; headers=["Accept-Encoding" => "gzip"])
    @test get(r.headers, "vary", "") == "Accept-Encoding"
    @test count(p -> lowercase(p.first) == "vary", r.headers) == 1

    # Below min_size_bytes is not compressed even with gzip.
    r = client(:get, "/small"; headers=["Accept-Encoding" => "gzip"])
    @test get(r.headers, "content-encoding", "") == ""
end

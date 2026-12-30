@testset "ServerConfig" begin
    @testset "config stores tuning parameters" begin
        app = App(2; max_body_bytes=1024, poll_timeout_ms=5)
        @test app.executor.workers == 2
        @test app.config.max_body_bytes == 1024
        @test app.config.poll_timeout_ms == 5
        @test app.config isa Mongoose.ServerConfig
    end

    @testset "config validates parameters" begin
        @test_throws Mongoose.ServerError App(max_body_bytes=0)
        @test_throws Mongoose.ServerError App(-1)
        @test_throws Mongoose.ServerError App(poll_timeout_ms=-1)
    end

    @testset "executor injection" begin
        app = App(executor=AsyncExecutor(2, 256))
        @test app.executor isa AsyncExecutor
        @test app.executor.workers == 2
        @test app.executor.queue_size == 256

        sync = App(executor=SyncExecutor())
        @test sync.executor isa SyncExecutor

        # Async sugar: positional workers, queue_size kwarg.
        @test App(2).executor isa AsyncExecutor
        @test App(2; queue_size=512).executor.queue_size == 512
        @test_throws Mongoose.ServerError App(0)
        @test_throws Mongoose.ServerError App(-1)
    end

    @testset "server_stats" begin
        sync = App()
        s = Mongoose.server_stats(sync)
        @test s.connections == 0 && s.ws_clients == 0 && s.streams == 0
        @test s.inflight == 0 && s.queue_depth == 0 && s.bg_tasks == 0 && s.ws_dropped == 0
        async = App(2; queue_size=16)
        a = Mongoose.server_stats(async)
        @test a.connections == 0 && a.inflight == 0 && a.queue_depth == 0
    end

    @testset "dev_world flag lives on the executor" begin
        exec = AsyncExecutor(1, 4; dev_world=true)
        @test exec.dev_world
        app = App(executor=exec)
        @test app.executor.dev_world
        app2 = App(1; dev_world=true)
        @test app2.executor.dev_world
        sync = App(dev_world=true)              # sync has no worker loop; no-op
        @test sync.executor isa SyncExecutor
    end
end


@testset "receive-buffer ceiling" begin
    # 8 MiB round-trips, 10 MiB resets: larger limits are refused at construction.
    @test_throws Mongoose.ServerError App(max_body_bytes=9 * 1024 * 1024)
    @test_throws Mongoose.ServerError App(ws_max_frame_bytes=9 * 1024 * 1024)
    @test App(max_body_bytes=8 * 1024 * 1024).config.max_body_bytes == 8 * 1024 * 1024
end

@testset "new limit config" begin
    app = App(header_timeout_ms=500, max_connections=10)
    @test app.config.header_timeout_ms == 500
    @test app.config.max_connections == 10
    @test_throws Mongoose.ServerError App(header_timeout_ms=-1)
    @test_throws Mongoose.ServerError App(max_connections=-1)

    limits = App(body_timeout_ms=500, max_header_bytes=2048)
    @test limits.config.body_timeout_ms == 500
    @test limits.config.max_header_bytes == 2048
    @test App(2).config.max_bg_tasks == 8          # auto: 4×workers
    @test App(3; max_bg_tasks=5).config.max_bg_tasks == 5
    @test_throws Mongoose.ServerError App(max_bg_tasks=-1)
    @test_throws Mongoose.ServerError App(2; request_timeout_ms=-1)
    @test App().config.max_header_bytes == Mongoose.DEFAULT_MAX_HEADER_BYTES
    @test_throws Mongoose.ServerError App(body_timeout_ms=-1)
    @test_throws Mongoose.ServerError App(max_header_bytes=-1)
    @test_throws Mongoose.ServerError App(max_header_bytes=Mongoose.C_RECV_CEILING_BYTES + 1)
end

@testset "TLS material loading + error-code validation" begin
    bytes = UInt8[0x2d, 0x2d]
    @test Mongoose.load_tls_material(bytes; field="tls") === bytes
    pem = "-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----"
    @test Mongoose.load_tls_material(pem; field="cert") == pem
    @test Mongoose.load_tls_material(""; field="cert") == ""
    @test_throws Mongoose.ServerError Mongoose.load_tls_material("/nonexistent/cert.pem"; field="cert")
    @test_throws Mongoose.ServerError Mongoose.load_tls_material("not a pem"; field="cert")
    @test_throws Mongoose.ServerError App(errors=Dict(99 => Response(200, "")))
end

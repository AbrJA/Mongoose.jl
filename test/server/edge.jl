using Sockets

@testset "App lifecycle edge cases" begin
    @testset "Double start is no-op" begin
        s = App()
        route!(s, :get, "/") do req; text("ok") end
        port = fresh_port()
        start!(s; host="127.0.0.1", port=port, blocking=false)
        try
            wait_for_server("http://127.0.0.1:$port/")
            start!(s; host="127.0.0.1", port=port+1, blocking=false)  # no-op
            resp = HTTP.get("http://127.0.0.1:$port/"; status_exception=false)
            @test resp.status == 200
        finally
            shutdown!(s)
            sleep(0.05)
        end
    end

    @testset "Double shutdown is safe" begin
        s = App()
        route!(s, :get, "/") do req; text("ok") end
        port = fresh_port()
        start!(s; host="127.0.0.1", port=port, blocking=false)
        try
            wait_for_server("http://127.0.0.1:$port/")
        finally
            shutdown!(s)
            sleep(0.05)
            shutdown!(s)  # second shutdown should not throw
        end
    end

    @testset "BindError on port in use" begin
        s1 = App()
        s2 = App()
        route!(s1, :get, "/") do req; text("ok") end
        route!(s2, :get, "/") do req; text("ok") end
        port = fresh_port()
        start!(s1; host="127.0.0.1", port=port, blocking=false)
        try
            wait_for_server("http://127.0.0.1:$port/")
            @test_throws BindError start!(s2; host="127.0.0.1", port=port, blocking=false)
        finally
            shutdown!(s1)
            sleep(0.05)
        end
    end

    @testset "App validation" begin
        @test_throws ServerError App(max_body_bytes=0)
        @test_throws ServerError App(max_body_bytes=-1)
        @test_throws ServerError App(poll_timeout_ms=-1)
        @test_throws ServerError App(-1)
    end

    @testset "Async App basic request" begin
        s = App(2)
        route!(s, :get, "/") do req; text("async-ok") end
        with_server(s) do port
            resp = HTTP.get("http://127.0.0.1:$port/"; status_exception=false)
            @test resp.status == 200
            @test String(resp.body) == "async-ok"
        end
    end

    @testset "Async poll wakeup (mg_wakeup)" begin
        s = App(1)
        route!(s, :get, "/") do req; text("ok") end
        with_server(s) do port
            @test s.runtime.wake_id != 0
            before = s.runtime.wakeups[]
            # Two calls before the loop drains: the atomic pending flag coalesces
            # them into a single datagram (one MG_EV_WAKEUP event).
            Mongoose._signal_wakeup!(s.executor)
            Mongoose._signal_wakeup!(s.executor)
            @test wait_until(timeout=5.0) do
                s.runtime.wakeups[] > before
            end
            @test s.runtime.wakeups[] == before + 1
        end
    end

    @testset "Async App concurrent requests" begin
        s = App(4)
        route!(s, :get, "/slow") do req
            sleep(0.05)
            text("done")
        end
        with_server(s) do port
            tasks = [@async HTTP.get("http://127.0.0.1:$port/slow"; status_exception=false) for _ in 1:4]
            results = [fetch(t) for t in tasks]
            @test all(r -> r.status == 200, results)
            @test all(r -> String(r.body) == "done", results)
        end
    end
end


@testset "Registration is rejected after start!" begin
    s = App()
    route!(s, :get, "/before", req -> text("ok"))
    with_server(s) do port
        @test_throws Mongoose.ServerError route!(s, :get, "/late", req -> text("x"))
        @test_throws Mongoose.ServerError route!(s, :get, "/late2", req -> text("x"))
        @test_throws Mongoose.ServerError s = use(s, cors())
        @test_throws Mongoose.ServerError trap(s, 404, req -> text("x"))
        @test_throws Mongoose.ServerError ws!(s, "/ws"; on_message = (req, client) -> nothing)
        # pre-start registration still fine
        @test HTTP.get("http://127.0.0.1:$port/before"; status_exception=false).status == 200
    end
end

@testset "max_connections refuses extra connections" begin
    gate = Channel{Nothing}(2)
    app = App(2; max_connections=2)
    route!(app, :get, "/hold") do req
        sse(req) do w
            emit(w; data="open")
            take!(gate)
        end
    end
    route!(app, :get, "/ping") do req; text("pong") end

    with_server(app) do port
        t1 = @async HTTP.get("http://127.0.0.1:$port/hold"; status_exception=false,
                             retry=false, read_idle_timeout=30)
        t2 = @async HTTP.get("http://127.0.0.1:$port/hold"; status_exception=false,
                             retry=false, read_idle_timeout=30)
        held = wait_until(timeout=5.0) do
            length(app.runtime.conns) >= 2
        end
        @test held

        refused = try
            HTTP.get("http://127.0.0.1:$port/hold"; status_exception=false,
                     retry=false, read_idle_timeout=3)
            false
        catch
            true
        end
        @test refused

        put!(gate, nothing)
        put!(gate, nothing)
        for t in (t1, t2)
            timedwait(() -> istaskdone(t), 10.0; pollint=0.05)
        end
        # Regression: refused connections must not leak fds or epoll entries
        # (mg_error path); the server keeps serving afterwards.
        r = HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false,
                     retry=false, read_idle_timeout=3)
        @test r.status == 200
    end
end

@testset "header_timeout closes idle connections" begin
    app = App(header_timeout_ms=200)
    route!(app, :get, "/") do req; text("ok") end

    with_server(app) do port
        sock = Sockets.connect("127.0.0.1", port)
        opened = wait_until(timeout=3.0) do
            any(st -> st.headers_ns != 0, values(app.runtime.conns))
        end
        @test opened
        closed = wait_until(timeout=6.0) do
            !any(st -> st.headers_ns != 0, values(app.runtime.conns))
        end
        @test closed
        # Regression: the sweep must close the TCP socket (old path leaked fd/epoll).
        eof_task = @async eof(sock)
        @test timedwait(() -> istaskdone(eof_task), 3.0; pollint=0.05) == :ok
        @test istaskdone(eof_task) && fetch(eof_task) === true
        close(sock)
        r = HTTP.get("http://127.0.0.1:$port/"; status_exception=false, retry=false)
        @test r.status == 200
    end
end

@testset "header_timeout does not kill slow request bodies" begin
    app = App(header_timeout_ms=200)
    route!(app, :post, "/echo") do req; text("len=$(sizeof(body(req)))") end

    with_server(app) do port
        sock = Sockets.connect("127.0.0.1", port)
        body = "x"^100
        write(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\nConnection: close\r\n\r\n")
        sleep(0.6)                    # longer than header_timeout_ms, headers done
        write(sock, body)
        task = @async String(read(sock))
        @test timedwait(() -> istaskdone(task), 5.0; pollint=0.05) == :ok
        resp = istaskdone(task) ? fetch(task) : ""
        istaskdone(task) || close(sock)
        @test contains(resp, "200 OK")
        @test contains(resp, "len=100")
        close(sock)
    end
end

@testset "body_timeout closes stalled uploads" begin
    app = App(2; body_timeout_ms=300)
    route!(app, :get, "/ping") do req; text("pong") end
    route!(app, :post, "/echo") do req; text("len=$(sizeof(body(req)))") end

    with_server(app) do port
        # A body that never completes is reclaimed after the timeout.
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\nx")
        eof_task = @async eof(sock)
        @test timedwait(() -> istaskdone(eof_task), 6.0; pollint=0.05) == :ok
        @test istaskdone(eof_task) && fetch(eof_task) === true
        close(sock)

        # A body that completes within the timeout is served.
        sock2 = Sockets.connect("127.0.0.1", port)
        write(sock2, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n")
        sleep(0.15)                      # below body_timeout_ms
        write(sock2, "hello")
        head = readuntil(sock2, "\r\n\r\n")
        @test contains(head, "200 OK")
        len = parse(Int, match(r"content-length: (\d+)"i, head).captures[1])
        @test String(read(sock2, len)) == "len=5"
        close(sock2)

        @test HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false,
                       retry=false).status == 200
    end
end

@testset "max_header_bytes caps request headers" begin
    # header_timeout_ms reclaims incomplete headers; the byte cap 431s complete blocks.
    app = App(max_header_bytes=1024, header_timeout_ms=200)
    route!(app, :get, "/ping") do req; text("pong") end

    with_server(app) do port
        @test HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false,
                       retry=false).status == 200

        # Complete-but-oversized headers → clean 431.
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /ping HTTP/1.1\r\nHost: x\r\nX-Big: " * "A"^2000 * "\r\n\r\n")
        task = @async readline(sock)
        @test timedwait(() -> istaskdone(task), 5.0; pollint=0.05) == :ok
        line = istaskdone(task) ? fetch(task) : ""
        istaskdone(task) || close(sock)
        @test contains(line, "431")
        close(sock)

        # Incomplete oversized headers → reclaimed by the header timeout.
        sock2 = Sockets.connect("127.0.0.1", port)
        write(sock2, "GET /ping HTTP/1.1\r\nHost: x\r\nX-Big: " * "A"^2000)
        eof_task = @async eof(sock2)
        @test timedwait(() -> istaskdone(eof_task), 6.0; pollint=0.05) == :ok
        @test istaskdone(eof_task) && fetch(eof_task) === true
        close(sock2)

        @test HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false,
                       retry=false).status == 200
    end
end

@testset "runaway timed-out tasks are capped and shed" begin
    gate = Channel{Nothing}(2)
    app = App(2; request_timeout_ms=100, max_bg_tasks=2, drain_timeout_ms=100)
    route!(app, :get, "/hang") do req
        take!(gate)          # blocks until the test releases it
        text("late")
    end
    route!(app, :get, "/ping") do req; text("pong") end

    with_server(app) do port
        # Two handlers time out (504) and keep their workers occupied.
        for _ in 1:2
            r = HTTP.get("http://127.0.0.1:$port/hang"; status_exception=false,
                         retry=false, read_idle_timeout=5)
            @test r.status == 504
        end
        @test wait_until(timeout=5.0) do
            app.runtime.timeouts.runaways[] >= 2
        end
        @test app.executor.inflight[] == 2
        @test isempty(app.runtime.bg_tasks)

        # Budget exhausted: further timed requests are shed with 503.
        r = HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false, retry=false)
        @test r.status == 503
        @test HTTP.header(r, "Retry-After") == "1"

        # Release the runaways; their late replies are discarded and service resumes.
        put!(gate, nothing)
        put!(gate, nothing)
        @test wait_until(timeout=6.0) do
            app.runtime.timeouts.runaways[] == 0 && app.executor.inflight[] == 0
        end
        r2 = HTTP.get("http://127.0.0.1:$port/ping"; status_exception=false, retry=false)
        @test r2.status == 200
    end
end

@testset "timed-out late replies are discarded on a reused connection" begin
    app = App(2; request_timeout_ms=100)
    route!(app, :get, "/slow") do req
        sleep(0.3)
        text("late")
    end
    route!(app, :get, "/fast") do req; text("fast") end

    with_server(app) do port
        read_response = function(sock)
            head = readuntil(sock, "\r\n\r\n")
            m = match(r"content-length: (\d+)"i, head)
            len = m === nothing ? 0 : parse(Int, m.captures[1])
            body = len > 0 ? String(read(sock, len)) : ""
            return String(head), body
        end
        sock = Sockets.connect("127.0.0.1", port)
        try
            write(sock, "GET /slow HTTP/1.1\r\nHost: x\r\n\r\n")
            head1, body1 = read_response(sock)
            @test contains(head1, " 504 ")
            @test contains(body1, "504")

            # Same keep-alive connection is served by the second worker while
            # the timed-out handler is still sleeping.
            write(sock, "GET /fast HTTP/1.1\r\nHost: x\r\n\r\n")
            head2, body2 = read_response(sock)
            @test contains(head2, " 200 ")
            @test body2 == "fast"

            @test wait_until(timeout=5.0) do
                app.runtime.timeouts.runaways[] == 0 && app.executor.inflight[] == 0
            end
            sleep(0.05)
            write(sock, "GET /fast HTTP/1.1\r\nHost: x\r\n\r\n")
            head3, body3 = read_response(sock)
            @test contains(head3, " 200 ")
            @test body3 == "fast"        # no stray late-reply bytes on the wire
        finally
            close(sock)
        end
    end
end

@testset "timeout deadline bounds the poll wait" begin
    app = App(1; request_timeout_ms=100, poll_timeout_ms=5000)
    route!(app, :get, "/") do req; text("ok") end
    req = Request(:get, "/", Dict{String,String}(), Pair{String,String}[], "")
    Mongoose._register_timeout!(app, 1, C_NULL, req, 40)
    @test 0 <= Mongoose._async_poll_timeout_ms(app) <= 40
    # Completed requests leave stale order entries; they must not pin the wait.
    Mongoose._register_timeout!(app, 2, C_NULL, req, 40)
    delete!(app.runtime.timeouts.requests, 1)
    t = Mongoose._async_poll_timeout_ms(app)
    @test 0 <= t <= 40
    empty!(app.runtime.timeouts.requests)
    empty!(app.runtime.timeouts.order)
    app.runtime.timeouts.head = 1
    @test Mongoose._async_poll_timeout_ms(app) == 5000
end

@testset "IPv6 host binding" begin
    v6 = try
        l = Sockets.listen(Sockets.IPv6("::1"), 0)
        close(l)
        true
    catch
        false
    end
    if !v6
        @test_skip true
    else
        app = App(2)
        route!(app, :get, "/v6") do req
            json(Dict("remote" => something(req.remote_addr, "none")))
        end
        port = fresh_port()
        start!(app; host="::1", port=port, blocking=false)
        try
            r = HTTP.get("http://[::1]:$port/v6"; status_exception=false, retry=false)
            @test r.status == 200
            @test occursin("0000:0000:0000:0000:0000:0000:0000:0001", String(r.body))
        finally
            shutdown!(app)
        end
    end
end

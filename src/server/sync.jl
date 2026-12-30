"""
    Unified event loop for App — dispatched on the concrete executor type.
"""

event_loop(app::App) = _event_loop(app, app.executor)
@inline _event_loop(app::App, ::AbstractExecutor) = _event_loop_sync(app)
@inline _event_loop(app::App, exec::AsyncExecutor) = _event_loop_async(app, exec)

function _event_loop_sync(app::App)
    mgr = app.runtime.manager.ptr
    timeout = app.config.poll_timeout_ms
    last_sweep = time()
    while app.runtime.running[]
        mg_mgr_poll(mgr, timeout)
        isempty(app.runtime.ws.clients) || mg_mgr_poll(mgr, 0)
        drain_streams!(app)
        now = time()
        if (now - last_sweep) >= 1.0
            app.config.ws_idle_timeout_ms > 0 && !isempty(app.runtime.ws.clients) &&
                ws_idle_sweep!(app)
            conn_sweep!(app)
            last_sweep = now
        end
        yield()
    end
end

function _event_loop_async(app::App, exec::AsyncExecutor)
    last_sweep = time()
    last_health = time()
    while app.runtime.running[]
        mg_mgr_poll(app.runtime.manager.ptr, _async_poll_timeout_ms(app))
        # Clear before draining so a producer that enqueues a reply after the
        # drain starts is allowed to send a fresh wakeup datagram (no lost wake).
        Threads.atomic_xchg!(exec.wake_pending, false)
        did_send = dispatch_replies!(app)
        expire_timeouts!(app) && (did_send = true)
        did_send && mg_mgr_poll(app.runtime.manager.ptr, 0)
        drain_streams!(app)

        now = time()

        if (now - last_health) >= 2.0
            supervise_workers!(exec)
            bg_prune!(app)
            last_health = now
        end

        if (now - last_sweep) >= 1.0
            app.config.ws_idle_timeout_ms > 0 && !isempty(app.runtime.ws.clients) &&
                ws_idle_sweep!(app)
            conn_sweep!(app)
            last_sweep = now
        end
        yield()
    end
end

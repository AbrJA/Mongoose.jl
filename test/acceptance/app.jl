# Kitchen-sink app builder (acceptance suite + dashboard server).

using Mongoose
using Base64

# ── Deterministic test asset: a valid 1x1 transparent PNG ────────────────────
const PNG_1X1 = base64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")

# ── Validation model (typed request validation demo) ─────────────────────────
struct NewUser
    name::String
    age::Int
end

# ── Error types used by the app ──────────────────────────────────────────────
struct ApiNotFound <: Exception
    resource::String
end

# ── The app ──────────────────────────────────────────────────────────────────
function buildapp(; token::String="test-token", workers::Integer=2)
    # Router is fully populated, then frozen: the compiled-dispatch profile.
    router = Router()

    # --- REST CRUD (typed path params) ---
    route!(router, :get, "/api/users") do req
        json(Dict("users" => [Dict("id" => 1, "name" => "Alice"),
                              Dict("id" => 2, "name" => "Bob")]))
    end
    route!(router, :get, "/api/users/:id::Int") do req, id
        1 <= id <= 999 || throw(ApiNotFound("user $id"))
        json(Dict("id" => id, "name" => "User $id"))
    end
    route!(router, :post, "/api/users") do req
        data = parsejson(req)
        json(Dict("created" => data["name"]); status=201)
    end
    route!(router, :delete, "/api/users/:id::Int") do req, id
        text("deleted $id")
    end

    # --- Request features ---
    route!(router, :get, "/api/search") do req
        json(Dict("q" => query(req, "q", ""),
                  "page" => query(req, "page", 1),
                  "limit" => query(req, "limit", 20)))
    end
    route!(router, :post, "/api/form") do req
        form_dict = parseform(req)
        json(Dict("received" => form_dict))
    end
    route!(router, :post, "/api/upload") do req
        parts = parsemultipart(req)
        file = get(parts, "file", nothing)::Union{MultipartFile,Nothing}
        file === nothing && return json(Dict("error" => "no file"); status=400)
        json(Dict("name" => file.field, "filename" => file.filename,
                  "content_type" => file.content_type,
                  "bytes" => length(file.data),
                  "head" => String(file.data[1:min(8, end)])))
    end
    route!(router, :post, "/api/echo") do req
        body(req)                 # raw return: auto-serialized to text
    end

    # --- Binary responses ---
    route!(router, :get, "/api/binary") do req
        payload = UInt8[0x00, 0x01, 0x02, 0xff, 0x00, 0x80, 0x7f]
        Response(200, ["Content-Type" => "application/octet-stream"], payload)
    end
    route!(router, :get, "/api/png") do req
        Response(200, ["Content-Type" => "image/png"], PNG_1X1)
    end

    # --- Cookies ---
    route!(router, :get, "/api/cookie") do req
        current = get(Mongoose.parsecookies(req), "session", "none")
        c = Mongoose.Cookie("session", "abc123"; httponly=true, samesite=:lax, max_age=3600)
        text("cookie=$current"; headers=["Set-Cookie" => Mongoose.setcookie(c)])
    end

    # --- Typed validation ---
    route!(router, :post, "/api/validate") do req
        user = validate(req, NewUser)
        json(Dict("name" => user.name, "age" => user.age))
    end

    # --- GZip target (text/plain, ~1.1KB, clearly compressible) ---
    route!(router, :get, "/api/quote") do req
        text(repeat("All partial functions are structured transformations. ", 20))
    end

    # --- Typed exception handler ---
    route!(router, :get, "/api/boom") do req
        throw(ApiNotFound("everything"))
    end

    # --- Built-in HTTPError (status-carrying exception, automatic mapping) ---
    route!(router, :get, "/api/http-error") do req
        throw(ImATeapotError("short and stout"))
    end

    # --- DI: typed service access ---
    route!(router, :get, "/api/meta") do req
        json(Dict("version" => service(req, Val(:version)),
                  "db" => service(req, Val(:db))))
    end

    # --- SSE ---
    route!(router, :get, "/api/events") do req
        sse(req) do writer
            for i in 1:3
                emit(writer; data="tick $i", event="heartbeat", id=string(i))
            end
        end
    end

    # --- WebSocket echo (text + binary) ---
    ws!(router, "/ws";
        on_message = (msg, client) -> WSMessage(msg.data),
        allowed_origins=["http://127.0.0.1", "http://localhost"])

    # --- Compose the app ---
    app = App(workers; router=freeze!(router), services=(version="0.5.0-acceptance", db="memory"))

    # Middleware stack (global).
    app = use(app, securityheaders())
    app = use(app, health())
    app = use(app, metrics())
    app = use(app, cors(origins="*"))
    app = use(app, etag())                       # before compress: validates what is sent
    app = use(app, compress(min_size_bytes=64))
    app = use(app, logger())
    app = use(app, ratelimit(max_requests=100_000, window_seconds=60))
    app = use(app, bearer(t -> t == token); paths=["/api"])

    # Custom error pages + typed exceptions.
    app = trap(app, 400) do req
        json(Dict("error" => "Bad request", "path" => req.uri); status=400)
    end
    app = trap(app, 404) do req
        json(Dict("error" => "Not found", "path" => req.uri); status=404)
    end
    app = trap(app, ApiNotFound) do req, e
        json(Dict("error" => "API: $(e.resource)"); status=404)
    end

    # Static dashboard (HTML/JS) — routes take precedence over static files.
    assets!(app, joinpath(@__DIR__, "dashboard"); prefix="/")

    return app
end

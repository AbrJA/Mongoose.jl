# Changelog

All notable changes to Mongoose.jl are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

> **Versioning policy.** During the `0.x` series, minor releases may contain
> breaking changes (no deprecation aliases) — the API is being normalized ahead
> of 1.0. Patch releases are bug fixes only. Every release ships with the
> gates: main suite, wire-level acceptance suite, Aqua + JET baseline, and a
> green docs build.

## [0.7.0] - 2026-12-31

### Added
- `hasquery(req)` predicate; `query`/`parsequery` skip query parsing when the
  request has no query string, and boolean query parsing is allocation-free.
- `mediatype(req|value)` and `ismediatype(req|value, expected)`: case-insensitive,
  OWS-tolerant, allocation-free Content-Type media type helpers. `parseform`
  now matches the exact media type (also accepting parameters/OWS) instead of
  prefix matching.
- `multipartparts(req)`, `multipartfile(req, field="file")`, and `eachmultipart(req)`
  (an iterator over `(name, value)` pairs) selective multipart APIs. Parsing
  validates the full body before returning/iterating and avoids materializing
  unneeded text fields; `parsemultipart` fills its `Dict` directly.
- `assets!(app, directory; prefix="/static")` replaces `serve!` for static
  directory mounts; `securityheaders()` / `SecurityHeaders` replace
  `security()` / `Security` to make the middleware's purpose explicit.
- Typed JSON decoding via JSON.jl v1: `parsejson(req, T;
  unknown_fields=:ignore)` and `decode(Json, body, T)` materialize directly
  into structs (nested structs, defaults, `Union{Nothing,T}` fields). `validate`
  now uses typed decode, removing the legacy dynamic dict construction and
  coercion pass (small-object validation ~10× faster with ~6× fewer
  allocations; nested structs now validate correctly). `[compat] JSON` floor
  is `1.10`.

### Changed
- **Breaking API normalization**: `Message` → `WSMessage`, `RequestContext` →
  `PipelineContext`, `run!` → `drain!` (FakeExecutor), `supportsstream` →
  `supportsstreaming`, `serve!` → `assets!` with `uri_prefix` → `prefix`,
  `security`/`Security` → `securityheaders`/`SecurityHeaders`,
  `parsemultipart_parts` → `multipartparts`, `parsemultipart_each` →
  `eachmultipart` (iterator), `parsemultipart_file` → `multipartfile`, and
  `MultipartFile.name` → `MultipartFile.field`.
- Facade exports trimmed: extension protocols (`AbstractServer`,
  `AbstractRouter`, `AbstractExecutor`, `AbstractTransport`,
  `AbstractMiddleware`, `PipelineContext`, `process`, `drain!`, `submit!`,
  `stop!`, `haspending`, `close!`, `supportsws`, `supportstls`,
  `supportsstreaming`) are imported explicitly from `Mongoose.Kernel`; concrete
  executors/transports remain exported.

## [0.6.0] - 2026-12-29

### Added
- **Async executor performance/production pass**: lock-free bounded ring queues
  (`RingBuffer`, Vyukov sequence slots; SPMC calls / MPSC replies), typed job
  and reply structs (`HTTPJob`, `WSJob`, `WSOrderedJob`; `HTTPReply`,
  `StreamStart`, `WSOrderedReply`, `WSMessageReply`), `_deliver_reply!`/
  `_drop_reply!` dispatch, padded per-worker inflight counters, and the
  `dev_world` executor option for `Base.invokelatest` hot-reload workers.
- **Zero-copy multipart**: `MultipartFile{V<:AbstractVector{UInt8}}` stores a
  `SubArray` view into `req.body`; multipart delimiter/header scans use
  `findnext` on CR bytes. `Vector(f.data)` remains available when an owned copy
  is required.
- **HTTP hot-path cuts**: reusable `RunState.hdr_buf` response-header buffer
  with a byte-buffer `mgjl_http_reply_bin` binding; pointer-view
  `MgHttpMessage` (no whole-struct `unsafe_load`); combined single-pass request
  header parsing; cached HTTP/1.0/1.1 flags; empty-error-registry fast path;
  shared terminal functors for generic/compiled/static error dispatch.
- **State cohesion**: `RequestSlot`/`RequestTracker` (deadlines + runaways) and
  `WSRegistry` (clients, COW broadcast snapshot, ordered queues) encapsulated;
  `ConnState` freelist and O(1) reverse-index close; reusable scratch buffers;
  stream chunk coalescing.
- `bench/async.jl` allocation/latency ceilings; `server_stats(server)` hook
  decouples Metrics from runtime internals.

### Changed
- **Breaking**: `submit!(executor, job)` returns `Bool` for every executor
  (`SyncExecutor`, `FakeExecutor`, `AsyncExecutor`); the job value is delivered
  by the executor/reply mechanism, not `submit!`. `FakeExecutor` accepts any
  callable/`AbstractJob`.
- **Breaking**: `workers`, `queue_size` and `dev_world` live only on the
  executor (`AsyncExecutor`); `ServerConfig` no longer mirrors them. `App(workers;
  queue_size=…)` and `App(dev_world=true)` remain as construction sugar.
  `AsyncExecutor` validates its own worker/queue sizing.
- **Breaking**: `MultipartFile` is now parametric and `.data` is a view
  (`SubArray`) rather than a copied `Vector{UInt8}`; use `Vector(file.data)`
  when an owned mutable buffer is required.
- **Breaking**: extracted internal modules/files (`server/ring.jl`,
  `server/timeouts.jl`, `server/ws_registry.jl`, `core/multipart.jl`,
  `transport/mongoose/http_validation.jl`, `http_response.jl`, `streaming.jl`);
  `RunState.requests/timed_order/timed_head/runaways` moved into
  `RunState.timeouts` and `RunState.ws_*` into `RunState.ws`.
- Async replies wake the event loop immediately via `mg_wakeup` (one coalesced
  datagram per batch) and flush with a zero-timeout poll; per-request timeouts
  run on poll-loop deadlines (`request_timeout_ms`), with `max_bg_tasks`
  counting timed-out workers + background tasks before shedding with `503`.
- JSON parsing uses JSON.jl's default `JSON.Object` (`AbstractDict`) in
  `parsejson`/`decode(Json, …)`.

### Fixed
- Julia 1.10 LTS precompilation: `fieldoffset` uses integer field indices (both
  in `MgHttpMessageLayout` and `MgConnectionHead`).

## [0.5.0] - 2026-12-21

### Added
- **Strict multipart parser + `parsemultipart_parts(req)`** — byte-exact,
  RFC 2046/7578-compliant `multipart/form-data` parsing: validates boundary
  syntax (including quoted and invalid-character rejection), delimiter framing
  and closing boundary, binary file data (no whitespace/CRLF stripping),
  `Content-Disposition: form-data` with `name`, and ignores unselected
  `filename=""` inputs. The new ordered API preserves duplicate field names
  and part order; `parsemultipart(req)` remains a `Dict` wrapper. Missing or
  unsupported media types throw `415` before parsing; missing/invalid boundary
  and malformed bodies throw `400`.
- **Ordered WebSocket dispatch (default)** — messages from one connection run
  sequentially in arrival order (`ws_ordered=true`, one in-flight handler per
  connection; queued frames bounded by `queue_size`, drops counted in
  `ws_dropped`). `App(N; ws_ordered=false)` restores concurrent pool dispatch.
- **Auto-HEAD** — GET routes answer HEAD through a two-pass dispatch (explicit
  `head!` routes win), with the body suppressed on the wire (streams map to an
  empty buffered response) and HEAD listed in `Allow` whenever GET exists.
- **`Expect: 100-continue`** — the HDRS stage emits `100 Continue` when a body
  is expected (RFC 9110 §10.1.1); unknown expectations are ignored.
- **`StaticRouter` + `@routes`** — compile-time typed route table: fixed paths,
  typed params (`:id::Int`), wildcards, and route-scoped middleware, all as type
  parameters. Dispatch is fully static, with no per-request route lookup or
  dynamic terminal; the trim-safe routing profile.
- `@routes` groups: `group("prefix"; middleware=…) do … end` is expanded at
  compile time (paths prefixed, middleware tuples concatenated), so grouped
  routes stay fully static.
- `@routes` WebSocket endpoints: `ws("path", handler; on_open=, on_close=,
  allowed_origins=)` declares typed WS routes; upgrade, message, and close
  dispatch resolve the concrete handlers (trim-safe, sync mode).
- `App()` sync, `App(N)` async (N-worker pool), `App(executor=…)` explicit
  injection: the executor is a first-class argument, so every construction
  infers one concrete `App` type without relying on constant propagation.
  `AsyncExecutor(n)` gets a one-arg convenience constructor.
- `health(; health_path=, ready_path=, live_path=)` custom probe paths;
  `nothing` disables an endpoint (e.g. a single `/health`).
- `App` is immutable and typed: `use(app, mw; paths)` and `provide(app, (name = value,))`
  return a rebuilt `App`; middleware and DI services live in the context type.
- `route!(server, method, path) do req … end` and `ws!(server, path) do msg … end`
  do-block forms (a do-block passes the handler first, so the argument order
  mirrors the positional `route!(server, method, path, handler)`).
- **`WSClient`** — the per-connection handle passed to WebSocket callbacks:
  `id`, `uri`, the handshake `request` (DI services, headers, `remote_addr`),
  and a per-connection `state::Dict{Symbol,Any}` created in `on_open` and
  released with the connection. `sendws(server, client, data)` pushes to one
  client (async: reply-queue safe from any task; sync: from a handler).
- **Parametric WebSocket routes** — `ws!(app, "/rooms/:id::Int", …)` (and
  `ws("/rooms/:id::Int", …)` in `@routes`) capture typed path parameters,
  delivered as `client.params` (a `NamedTuple`) to `on_open`/`on_message`/
  `on_close`; `*rest` wildcards capture the remainder. A failed typed capture
  means "no WS match" and the request falls through to the HTTP pipeline. The
  `matchws(router, uri) → (endpoint, params)` protocol hook defaults to the
  exact `getwsendpoint` result, so custom routers keep working unchanged.

### Fixed
- **Response status validation (RFC 9110 §15)** — `Response` rejects status
  codes outside `100..599` with `ArgumentError` (all constructors, including
  transport rebuilds), preventing invalid 3-digit status lines.
- **Strict IPv6/IP-literal authority validation (RFC 4291/3986)** — literal
  IPv6 validation now checks group counts, single `::` compression, 1–4 hex
  digits, optional IPv4 tail, zone IDs and IPvFuture (no relaxed parser);
  malformed literals in `Host`/absolute-form targets answer `400`.
- **HTTP/1.0 streaming (RFC 9112 §6.1)** — streams toward HTTP/1.0 requests
  are close-delimited raw bytes with `Connection: close` and no
  `Transfer-Encoding: chunked`; HTTP/1.1 streams keep chunked framing. The
  protocol is tracked per connection and cleaned on close.
- **RFC response/version/request-header conformance** — `204 No Content` and
  `304 Not Modified` bodies are stripped at the transport (RFC 9110 §15.4.5/
  §15.5.5); ETag `304` responses preserve the validator/cache headers a 200
  would carry (`Cache-Control`, `Content-Location`, `Date`, `Expires`,
  `Vary` plus `ETag`, RFC 9110 §15.4.5) without copying
  `Content-Type`/`Content-Encoding`/`Content-Length`; unsupported HTTP
  versions (e.g. `HTTP/2.0`, `HTTP/9.9`, `HTTP/1.2`) answer `505 HTTP Version
  Not Supported` (RFC 9112 §2.3).
- **Strict Host/authority validation (RFC 3986 / RFC 9110 §7.2)** — Host and
  absolute-form targets validate reg-name/IP-literal/IPvFuture plus numeric
  port (rejecting `/ ? # @`, invalid ports and malformed brackets); an
  absolute-form target authority replaces the client `Host` in the Request
  (RFC 9112 §3.2.2); malformed target authorities answer `400`.
- **Repeated request field lines combine (RFC 9110 §5.3)** — duplicate request
  headers are merged with `", "` (`Cookie` with `"; "`; `Set-Cookie` stays
  separate) before handlers/middleware see them; no allocation when unique.
- **`Accept-Encoding` negotiation (`compress()`)** — parses qvalues and
  wildcards (`gzip;q=0`/`0.000` unacceptable, most-specific `*` vs `gzip`
  match, case-insensitive), merges `Accept-Encoding` into an existing `Vary`
  instead of skipping `Vary`, and matches header names case-insensitively.
- **Response header-injection guard (RFC 9110 §5.5)** — `Response` and
  `StreamResponse` construction reject header names that are not tokens, values
  containing CR/LF/NUL/CTLs, and transport-owned `Content-Length`/
  `Transfer-Encoding` (`ArgumentError`); serialization drops any invalid field
  added later via `push!` so response splitting cannot reach the wire.
- **WebSocket handshake validation (RFC 6455 §4.2.1)** — requires
  `Sec-WebSocket-Version: 13` (wrong version → `426` with
  `Sec-WebSocket-Version: 13`; missing → `400`) and a valid 16-byte base64
  `Sec-WebSocket-Key` (`400` otherwise).
- **StaticRouter fixed-path shadowing** — a fixed path with a non-matching
  method now shadows patterns/catch-alls (405) exactly like `Router`/compiled
  dispatch (the fixed scan missed this case under auto-HEAD probes).
- **Dispatch parity across `Router`, `freeze!`-compiled, and `StaticRouter`**:
  a typed capture that fails to parse answers `400` only when the whole pattern
  structurally matches (`/users/abraham` against `/users/:id::Int/posts` is a
  `404`), and a `*` catch-all that owns the path answers `405` (not `400`) when
  it does not serve the method. `hasroute(router, "*")` no longer reports the
  catch-all as an owned path.
- Unknown route parameter types (`/u/:id::UUID`) now throw `RouteError` at
  registration instead of silently degrading to a `String` capture — in both
  `route!` and `@routes`.
- Unrecognized HTTP method tokens (`BREW`, `PROPFIND`, …) answer `501 Not
  Implemented` (RFC 9110 §15.6.2) on all three dispatchers (a new
  `MethodNotImplemented` `RouteResult`), independent of the path. Mixed-case
  method `Symbol`s (`:GET`) still normalize (`:get`).
- **Bearer invalid token → `401 Unauthorized`** with `WWW-Authenticate: Bearer`
  (was `403`; RFC 6750 §3.1 `invalid_token` is a challenge). `BasicAuth`
  precomputes the expected `Basic …` header at construction (no per-request
  `base64encode`) and rejects control characters in `realm`.
- **RFC 9110/9112 wire conformance**: HTTP/1.1 requests without exactly one
  valid `Host` header answer `400` (and close); absolute-form request targets
  (`GET http://host/path`) are accepted and routed on their origin-form;
  `OPTIONS *` answers `200` with a server-wide `Allow` set; every response
  carries a `Date` header (cached IMF-fixdate); every `401` carries a
  `WWW-Authenticate` challenge (`ApiKey` for the API-key middleware, `Bearer`
  default), including thrown `UnauthorizedError`s and custom 401 responses.

### Performance
- **Per-request allocation cuts** — `Response(Format, …)` / `Response(status,
  body)` skip the temporary pair vector and extra merge when there are no
  custom headers; `_path_of` aliases query-less URI strings instead of copying
  the path; numeric `X-Request-Id`s are written digit-by-digit into the header
  buffer and async replies carry `rid`/close metadata (`HTTPReply`) instead of
  copying header vectors (also no header copy for `Connection: close` echo);
  `parse_headers` allocates the exact header vector instead of
  `sizehint!(12)`. Bench: frozen fixed 192→144 B, generic fixed 208→160 B,
  frozen param 528→480 B, generic param 640→592 B, cors+etag 768→720 B,
  scoped 192→144 B, `Request` construct 224→192 B.
- **WebSocket hot path** — the endpoint and typed params resolved at handshake
  are cached on the connection (`StaticRouter` stores the route index and
  recovers concrete types through generated dispatch; dynamic routers cache
  endpoint + params), so messages and `on_close` no longer re-run `matchws`,
  split the URI, or decode params per frame. The ordered-dispatch pending queue
  uses a head index with amortized compaction instead of `popfirst!` (no
  O(n²) shifts in bursts), and the handshake reuses the pipeline request's
  headers instead of parsing them twice.
- **Incremental response header validation** — `mergeheaders(::Response, …)`
  validates only the newly added pairs (O(k) instead of O(k²) across
  middleware chains); `formatheaders` still drops invalid fields as the final
  safety net.
- Allocation-free ASCII case-insensitive matching: `Headers.get`/`haskey`,
  `header()`, `Bearer` scheme checks, and `Connection: close` token parsing no
  longer allocate `lowercase`/`split` copies (512–640 B → 0 B per lookup or
  request). `PathFilter` precomputes its prefix joins; the single-pair
  `mergeheaders` path is one allocation smaller.
- The generic dispatch path resolves matches through a parametric
  `EndpointCall` terminal with the compiled-terminal resolution split out
  (fixed: 224 → 208 B/op; parametric: 672 → 640 B/op; frozen parametric:
  544 → 528 B/op).
- Added a randomized differential test suite (16 generated tables × all
  methods × 24 probe paths) asserting identical `(status, body, Allow)` across
  the generic, compiled, and static routers.

### Changed
- **Breaking**: `App(workers=n)` is now `App(n)`; `App(workers=0)` is `App()`
  and `App(0)` is an error. `queue_size` stays a keyword on `App(n; …)`.
- **Breaking**: `trap` returns the rebuilt `App` (rebind the result). Dynamic
  error and exception handlers are stored as typed tuples, making error handling
  statically resolvable.
- **Breaking**: `@router` renamed to `@routes` — it declares the route table;
  `Router()` remains the runtime-registered default.
- **Breaking**: `onstart!`/`onstop!`/`background!` are now
  `onstart`/`onstop`/`background` and return the rebuilt `App` (lifecycle hooks
  are stored as typed tuples, so hook dispatch is statically resolvable).
- Transport capability traits renamed to explicit names:
  `supportsws`/`supportstls`/`supportsstream` (were `canws`/`cantls`/`canstream`).
- `StreamResponse{P}` is parameterized on its producer function.
- `StaticRoute` is no longer exported; it is constructed by `@routes`.
- **Breaking**: WebSocket callbacks now receive the connection handle —
  `on_message(msg, client)`, `on_open(req, client)`, `on_close(client)`.
  Previously `on_message` had no way to identify the connection (stateful
  handlers had to use global side tables).
- **WebSocket handshakes now run through the middleware pipeline** (security
  fix): global and path-scoped middleware (`bearer`, `apikey`, `ratelimit`,
  `logger`, …) observe the upgrade request, and a short-circuiting response
  (401/403/429) aborts the handshake. `on_open` receives the same `Request`
  (with DI services) the middleware saw. Previously upgrades bypassed
  middleware entirely, so `use(app, bearer(...))` did not protect WS endpoints.

### Removed
- **Breaking**: the per-method route DSL verbs — `get!`, `post!`, `put!`,
  `patch!`, `delete!`, `options!`, `head!` — were removed. `get!`/`put!`/`delete!`
  overloaded `Base` container semantics (`delete!(app, path, handler)`
  *registered* a DELETE handler while reading as route removal), and the family
  duplicated the `route!` protocol across `Router`, `App`, and `RouteGroup`.
  Register with `route!(app, :delete, path, handler)`; `@routes` blocks keep
  the short `get(...)`/`post(...)` names for compile-time static tables.

### Known limitations
- Content-Length is always emitted by the Mongoose C `mg_http_reply` path,
  including `204`/`304` and HEAD responses (0 instead of the GET length);
  RFC 9110 §8.6 strictness needs a Mongoose_jll helper update.
- Malformed framing (duplicate/invalid `Content-Length`, unknown
  `Transfer-Encoding`) is closed by the Mongoose C parser without a 400/501
  response. Duplicate `Connection` header lines are also dropped by the C
  parser without a response (Julia-side repeated-field combining applies once
  a request reaches the adapter).
- HTTP/1.1 only; TLS 1.3 only (TLS 1.2 clients need a reverse proxy or a
  custom JLL). With `ws_ordered=false`, WS messages from one connection may
  run concurrently (ordering is guaranteed by the default `ws_ordered=true`).
  WebSocket masking/fragmentation reassembly is delegated to the Mongoose C
  parser; subprotocol selection is not implemented.

### AOT
- `juliac --trim=safe` builds working executables with the `StaticRouter`
  profile (0 verifier errors): the full pipeline over `FakeTransport` and a
  real server on the C transport. The AOT profile runs the event loop inline
  (trimmed exes cannot run tasks) and is sync-only. Local reference builds
  live under `examples/aot/` (gitignored).
- WebSocket routes in the AOT profile support typed params, per-connection
  state, and DI: `WSClient` carries the server's concrete request type, so
  `service(client.request, …)` stays trim-safe.

## [0.4.0] and earlier

Earlier releases predate this changelog.

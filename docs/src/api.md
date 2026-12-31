# API Reference

```@meta
CurrentModule = Mongoose
```

> **Public vs extension API.** `using Mongoose` gives the application-facing
> surface (servers, requests, responses, middleware builders, helpers). The
> extension protocols below (router protocol, pipeline seam, format encoding,
> string utilities) are exported by `Mongoose.Kernel` and are reachable
> as `Mongoose.<name>` or via `import Mongoose: <name>` — both work without
> being re-exported at the top level, keeping the user namespace clean.

## App

```@docs
App
AbstractServer
start!
shutdown!
isrunning
url
```

## Routing

```@docs
Router
StaticRouter
@routes
route!
ws!
freeze!
isfrozen
RouteGroup
group
group!
mount!
matchroute
hasroute
gethandler
getendpoint
haswsroutes
getwsendpoint
matchws
Matched
NoMatch
MethodMismatch
MethodNotImplemented
ParamMismatch
RouteResult
MethodMap
```

> Route registration is `route!(server_or_router, method, path, handler)`; the
> do-block form is `route!(server, :get, path) do req … end`. `@routes` blocks
> keep the short `get(...)`/`post(...)` names for compile-time static tables.
>
> WebSocket handshakes run through the middleware pipeline: global and
> path-scoped middleware protect `ws!` endpoints exactly like HTTP, and
> `on_open` receives the same `Request` (with DI services) the middleware saw.

## Request Processing

```@docs
process
PipelineContext
getterminal
invokeendpoint
scopedmiddleware
errorresponse
runpipeline
asmiddleware
asmiddlewares
asmiddlewaretuple
attach!
AbstractRequest
```

## Request & Response

```@docs
Request
Response
StreamResponse
Headers
asheaders
mergeheaders
Cookie
```

## Response Helpers

```@docs
json
html
text
redirect
setcookie
```

## Request Helpers

```@docs
query
hasquery
body
mediatype
ismediatype
parsejson
parseform
parsemultipart
multipartparts
eachmultipart
multipartfile
MultipartFile
parsecookies
context
header
service
services
withservices
provide
```

## URI & String Utilities

```@docs
parsequery
stripquery
formatheaders
urldecode
asstrings
statusreason
```

## Middleware

```@docs
use
cors
ratelimit
bearer
apikey
basicauth
logger
health
metrics
securityheaders
compress
etag
AbstractMiddleware
FunctionMiddleware
Logger
Health
Metrics
SecurityHeaders
Etag
Cors
Bearer
ApiKey
BasicAuth
RateLimit
Compress
```

## Server-Sent Events

```@docs
SSEWriter
emit
sse
```

## WebSocket

```@docs
WSMessage
WSClient
sendws
broadcastws
```

## Lifecycle

```@docs
onstart
onstop
background
assets!
```

## Configuration

```@docs
ServerConfig
TLSConfig
```

## Extensibility

Exports are the consumer surface. Extension code imports exactly what it
extends (required to add methods anyway):

```julia
import Mongoose: AbstractRouter, route!, matchroute, hasroute,
    Matched, NoMatch, MethodMismatch, ParamMismatch, Endpoint, SingleEndpoint
```

```@docs
AbstractRouter
SingleEndpoint
Endpoint
AbstractExecutor
SyncExecutor
AsyncExecutor
stop!
FakeExecutor
drain!
AbstractTransport
supportsws
supportstls
supportsstreaming
FakeTransport
close!
validate
ValidationError
```

## Base integrations

Framework types implement the standard Base protocols where it makes sense:
`length`/`isempty` on `Router` and `App`, ordered dict-like views on
`Headers` (`pairs`, `keys`, `values`, plus `getindex`, `haskey`, `get`,
`iterate`, `push!`/`append!`/`delete!`), `==` on `Headers` and `Response`,
and terse one-line `show` for `Router`, `App`, `Request`, `Response`, and
`StreamResponse`.

## Content Formats

```@docs
Plain
Html
Json
Css
Js
Xml
Binary
encode
decode
```

## Module

```@docs
Mongoose.Kernel
```

## Errors

```@docs
HTTPError
errorstatus
RouteError
ServerError
BindError
trap
```

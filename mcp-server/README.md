# mcp — MCP server for Haskell

[![mcp on Hackage](https://img.shields.io/hackage/v/mcp.svg)](https://hackage.haskell.org/package/mcp)

A complete server implementation of the
[Model Context Protocol (MCP)](https://modelcontextprotocol.io/) for Haskell,
built on Servant.

Serves two MCP protocol revisions side by side, on the same endpoint and
the same handlers: the session-based **2025-06-18** and the stateless
**2026-07-28** (see [Protocol revisions](#protocol-revisions)). Re-exports
the core protocol types from
[`mcp-types`](https://hackage.haskell.org/package/mcp-types) for convenience.

## Modules

- **`MCP.Server`** — Re-exports everything below for convenience.
- **`MCP.Server.Common`** — Transport-agnostic core: types, state management,
  request routing, `ProcessHandlers`, `ToolHandler` framework.
- **`MCP.Server.HTTP`** — Servant-based Streamable HTTP transports at the
  `/mcp` endpoint.  Provides both an authenticated API
  (`MCPAPI` / `mcpAPI`, scheme chosen via the `MCPAuth` type family, e.g.
  JWT) and a simple unauthenticated API (`SimpleHTTPAPI` / `simpleHttpApp`)
  for local development or use behind a reverse proxy.  Both are a Servant
  `Raw` endpoint over one request core (`MCP.Server.HTTP.Internal`) that
  decides status, headers and content type of every response.
- **`MCP.Server.Stdio`** — Stdio transport reading/writing JSON-RPC messages
  line-by-line, suitable for subprocess-based integrations.
- **`MCP.Server.Modern`** — The transport-independent part of revision
  `2026-07-28`: telling the eras apart, per-request `_meta`, `server/discover`,
  result post-processing. Applications do not need to import it.

## Install

```cabal
build-depends:
    base
  , servant
  , servant-server
  , servant-auth-server
  , aeson
  , mcp
```

If you only need the protocol types (e.g. for a client), depend on
[`mcp-types`](https://hackage.haskell.org/package/mcp-types) instead.

## Quick Start

```haskell
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies #-}

-- MyUser and greetSchema are placeholders for your own user type and
-- the tool's JSON input schema.

import Control.Concurrent.MVar (MVar, newMVar)
import MCP.Server
import Servant.Auth.Server (JWT)

-- Define your handler state and user types
type instance MCPHandlerState = ()
type instance MCPHandlerUser  = MyUser

-- Choose the servant-auth scheme(s) of the authenticated HTTP transport
type instance MCPAuth = '[JWT]

-- Create server state with capabilities
mkServerState :: IO (MVar MCPServerState)
mkServerState = do
  let impl = Implementation "my-server" "1.0.0" Nothing
      caps = ServerCapabilities
        { logging      = Nothing
        , prompts      = Nothing
        , resources    = Nothing
        , tools        = Just (ToolsCapability { listChanged = Just True })
        , completions  = Nothing
        , experimental = Nothing
        , extensions   = Nothing
        }
      handlers = withToolHandlers myTools defaultProcessHandlers
  newMVar $ initMCPServerState () Nothing Nothing caps impl Nothing handlers

-- Define tools using the ToolHandler framework
myTools :: [ToolHandler]
myTools =
  [ toolHandler "greet" (Just "Say hello") greetSchema $ \_args ->
      return $ ProcessSuccess $ toolTextResult ["Hello!"]
  ]
```

### Choosing the authentication scheme (`MCPAuth`)

The authenticated HTTP transport (`MCPAPI` / `mcpAPI`) takes its
`servant-auth` scheme list from the `MCPAuth` type family, and the library
ships no instance for it. An application that serves `MCPAPI` **must**
provide exactly one `type instance MCPAuth = ...`; without it the call to
`serveWithContext` fails to compile with
`No instance for 'AreAuths MCPAuth ...'`.

For JWT bearer tokens (what the library hard-coded before `MCPAuth` existed),
use `'[JWT]` as above. `MyUser` then needs `ToJWT` / `FromJWT` instances
(their defaults go through `ToJSON` / `FromJSON`), and the Servant context
carries the cookie and JWT settings:

```haskell
import qualified Network.Wai.Handler.Warp as Warp
import Servant (Context (..), Proxy (..), serveWithContext)
import qualified Servant.Auth.Server as AuthServer

instance AuthServer.ToJWT MyUser
instance AuthServer.FromJWT MyUser

main :: IO ()
main = do
  state_var <- mkServerState
  key <- AuthServer.generateKey
  let ctx = AuthServer.defaultCookieSettings
              :. AuthServer.defaultJWTSettings key
              :. EmptyContext
  Warp.run 8080 $ serveWithContext (Proxy :: Proxy MCPAPI) ctx (mcpAPI state_var)
```

Any other scheme with a `servant-auth-server` `IsAuth` instance (for example
an opaque-token lookup) can be listed instead, with its settings in the
context. The stdio transport and `simpleHttpApp` do not use `MCPAuth` and
need no instance.

## Protocol revisions

| Revision     | Era    | How a client starts                                   | Responses on HTTP          |
|--------------|--------|-------------------------------------------------------|----------------------------|
| `2025-06-18` | legacy | `initialize`, then requests in a session              | SSE stream per request     |
| `2026-07-28` | modern | any request; every request carries `_meta` (optionally `server/discover` first) | one JSON object per request |

The server decides the era of every request on its own, so clients of both
revisions can use one server at the same time:

- A request is **modern** when its `params._meta` contains
  `io.modelcontextprotocol/protocolVersion`, or its method is
  `server/discover`. On HTTP a request is also modern when its
  `MCP-Protocol-Version` header names `2026-07-28` (such a request without
  `_meta` is told it is malformed instead of being served as legacy).
- Every other request is **legacy** and is served exactly as before: same
  routing, same bytes on the wire. `initialize` is answered with
  `2025-06-18`. On HTTP, an `MCP-Protocol-Version` header that names none of
  `2025-03-26`, `2025-06-18` and `2025-11-25` is answered with `400`; without
  the header nothing changes.

What a modern client sees:

- **Statelessness.** Every request is served from its own `_meta`
  (`protocolVersion` and `clientCapabilities` are required, `logLevel` is
  optional). The initialization flag, the client capabilities, protocol
  version and log level stored by a legacy client's `initialize` /
  `logging/setLevel` are neither read nor changed, and the
  `mcp_handler_init` hook does not run (`mcp_handler_finalize` still runs
  after every request). `getRequestContext` reports `ModernEra` and the
  request's own `_meta`.
- **`server/discover`** answers with `supportedVersions` (`["2026-07-28"]`:
  the versions a request may name in `_meta`; `2025-06-18` is negotiated with
  `initialize` and is not listed), the server capabilities (with
  `extensions`), the instructions and the caching hints.
- **Results** carry `resultType: "complete"`, the server's identity in
  `_meta["io.modelcontextprotocol/serverInfo"]`, and on `server/discover`,
  `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list`
  and `resources/read` the caching hints `ttlMs` and `cacheScope`. A field a
  handler already set (for example an extension method answering with its
  own `ttlMs`, `cacheScope` or `resultType: "task"`) is kept. `_meta` objects
  (of results, tools, content blocks) are sent as `_meta`. (Legacy results
  keep the library's historic behaviour of merging `_meta` members into the
  enclosing object.)
- **Removed methods** — `initialize`, `ping`, `logging/setLevel`,
  `resources/subscribe`, `resources/unsubscribe` — are answered with
  `-32601`, as is any unknown method.
- **Tools**: an unknown tool is `-32602`; with `withToolHandlers`, a call
  that misses a required argument gets a tool result with `isError: true`
  that names the missing arguments (legacy clients keep getting `-32602`).
  `tools/list` keeps the order the tools were given in.
- **Errors** the revision forbids are not sent: a handler's `-32002` becomes
  `-32602`, `-32042` and other undefined codes from `-32099` to `-32020`
  become `-32603`. Use `resourceNotFound uri` for a missing resource (it picks
  the right code per era) and `requireClientCapabilities` /
  `rpcErrorWithData` for errors with `data`.
- **`subscriptions/listen`**: when the server advertises nothing to subscribe
  to (`listChanged` on tools, prompts or resources, or
  `resources.subscribe`), `-32601`. Otherwise the stream is acknowledged with
  an empty filter (the library has no way to send change notifications) and
  held open with keep-alive comments until the client closes it.

### Caching hints

```haskell
state = (initMCPServerState ...)
  { mcp_cache_ttl_ms = 300000      -- default 0: "immediately stale"
  , mcp_cache_scope  = CachePublic -- default CachePrivate
  }
```

The defaults are conservative: `ttlMs: 0` is what clients assume for a server
that sends no hint, because the library cannot know how often an
application's lists and resources change and cannot notify clients when they
do; `cacheScope: "private"` keeps caches from being shared across
authorization contexts. Raise the TTL when the lists are static, and use
`CachePublic` only when the cacheable results are the same for every user.
Legacy results never carry the hints.

### Not supported yet

- Multi round-trip requests (`InputRequiredResult`, `inputResponses`,
  `requestState`). Server-to-client requests (`ProcessClientInput`) exist
  only for legacy clients; in a modern request a handler that returns
  `ProcessClientInput` ends the request with `-32021` (the client did not
  declare `sampling`, `elicitation` or `roots`) or `-32603`.
- Notifications on a response stream (`notifications/progress`,
  `notifications/message`) and change notifications on `subscriptions/listen`.
- `x-mcp-header` tool parameters and the matching `Mcp-Param-*` header
  validation (the headers are ignored; no tool declares one).
- JSON Schema 2020-12 keywords in tool schemas beyond `type`, `properties`
  and `required` (the `InputSchema` type models only those).

## HTTP behaviour

Both HTTP transports implement the Streamable HTTP transport at `/mcp`.
For every message, and for `2025-06-18` requests:

| Request                                                    | Response                                                 |
|------------------------------------------------------------|----------------------------------------------------------|
| `POST` with a JSON-RPC request                             | `200`, `text/event-stream`, the answer as an SSE event   |
| `POST` with a notification                                 | `202 Accepted`, no body                                  |
| `POST` with a response or error to a pending server request | `202 Accepted`, no body; wakes the waiting request       |
| `POST` with a response or error nobody waits for           | `400`, JSON-RPC error `-32600` without id                |
| `POST` with a body that is not JSON                        | `400`, JSON-RPC error `-32700`                           |
| `POST` with JSON that is not one JSON-RPC message, or with a `jsonrpc` other than `"2.0"` | `400`, JSON-RPC error `-32600` |
| `POST` with a `Content-Type` other than `application/json` | `415`                                                    |
| `POST` with an `Accept` that excludes `text/event-stream`  | `406`                                                    |
| `GET`, `DELETE`, any other method                          | `405`, `Allow: POST` (no standalone SSE stream)          |
| an `Origin` that `mcp_origin_validator` rejects            | `403`                                                    |
| a path below `/mcp`                                        | `404`, checked first                                     |
| (authenticated transport) failed authentication            | `401`, checked right after the path, before all other rows |

A handler error (`ProcessServerError`, or `throwError` in `MCPServerT`) is
sent as JSON-RPC error `-32603` on the response stream. So is a client's
JSON-RPC error in answer to a server-to-client request (`ProcessClientInput`,
e.g. a declined sampling request): the original request ends with `-32603`,
the client's message, and the client's error object as `data`. The `403`,
`405` and `415` outcomes are decided before the request body is read.

The HTTP transports have no sessions, so they do not gate requests on
`initialize`: every request is processed whether or not a client has sent
`initialize`, and a server restart does not turn clients away. The stdio
transport, where one process serves one client, answers legacy requests
before `initialize` with `-32002`; modern requests are never gated.

For `2026-07-28` requests, after the path, authentication, `Origin`, method,
`Content-Type` and body checks above, in this order:

| Request                                                     | Response                                     |
|-------------------------------------------------------------|----------------------------------------------|
| `id` is `null`                                              | `400`, `-32600`                              |
| `_meta` without `protocolVersion` (a string) or `clientCapabilities` (an object), or with an invalid `logLevel` | `400`, `-32602` |
| `MCP-Protocol-Version` missing or not the `_meta` version; `Mcp-Method` missing or not the method; `Mcp-Name` missing or not the tool / prompt name or resource URI (`tools/call`, `prompts/get`, `resources/read`; `=?base64?...?=` values are decoded first) | `400`, `-32020` |
| a protocol version other than `2026-07-28`                  | `400`, `-32022`, `data: {supported, requested}` |
| an `Accept` that excludes `application/json`                | `406`                                        |
| a result                                                    | `200`, `application/json`                    |
| `-32601` (unknown or removed method)                        | `404`, `application/json`                    |
| `-32021` (missing client capability)                        | `400`, `application/json`                    |
| any other JSON-RPC error                                    | `200`, `application/json`                    |
| an accepted `subscriptions/listen`                          | `200`, `text/event-stream`: the acknowledgement, then keep-alive comments |

Header names are compared case-insensitively, values case-sensitively after
trimming surrounding whitespace. Notifications are answered with `202` in
both revisions.

### Origin validation

The MCP specification requires servers to validate the `Origin` header
against DNS rebinding attacks. Validation is off by default; turn it on for
any server a browser can reach (including one on `localhost`):

```haskell
state = (initMCPServerState ...)
  { mcp_origin_validator = Just (`elem` ["https://app.example.com"]) }
```

A request whose `Origin` is present and not accepted is answered with `403`;
requests without `Origin` (non-browser clients) pass.

An unauthenticated local server is exactly the DNS-rebinding case this
requirement is about, so a `simpleHttpApp` deployment on `localhost` should
set a validator restricted to localhost origins, for example:

```haskell
-- http or https, localhost / 127.0.0.1 / [::1], any port or none
localOnly :: Text -> Bool
localOnly o = or
  [ o == base || (base <> ":") `T.isPrefixOf` o
  | scheme <- ["http://", "https://"]
  , host <- ["localhost", "127.0.0.1", "[::1]"]
  , let base = scheme <> host
  ]
```

## Per-request context and custom methods

Inside a handler, `getCurrentUser` returns the authenticated user and
`getRequestContext` the context of the request being served: its protocol
era, the protocol version in effect, the client capabilities (typed, and the
raw JSON for members the types do not model), the requested log level and
the HTTP headers (unfiltered, so they include credentials such as the
`Authorization` header; `show` of the context redacts them, best-effort by
header name, so an application that receives credentials under other header
names must not rely on it). Each is `Nothing` when the transport does not
know it. For a `2026-07-28` request everything comes from the request's own
`_meta`. For a `2025-06-18` request the HTTP transports, which have no
sessions, report the headers and the `MCP-Protocol-Version` header but not
the client capabilities; the stdio transport reports what the client sent
with `initialize`.

```haskell
myTool _args = do
  mb_ctx <- getRequestContext
  let version = mb_ctx >>= request_protocol_version
  pure $ ProcessSuccess $ toolTextResult [maybe "unknown" id version]
```

Methods the library does not route itself, such as those of MCP extensions
(`skills/list`, `tasks/get`, ...), go to the optional `fallbackHandler`. It
gets the method name and the raw params, and returns `Just` a result or
`Nothing` to let the library answer as it would without it (normally
"method not found"):

```haskell
handlers = (withToolHandlers myTools defaultProcessHandlers)
  { fallbackHandler = Just $ \method params -> case method of
      "skills/list" -> pure $ Just $ ProcessSuccess $ object ["skills" .= ([] :: [Value])]
      _ -> pure Nothing
  }
```

It is also consulted for a built-in method whose own handler is not set,
never for one whose handler is. Advertise what it serves with the
`extensions` map of `ServerCapabilities`, e.g.
`extensions = Just (Map.fromList [("io.modelcontextprotocol/skills", object [])])`,
and check that the client declared it with `requireClientCapabilities`,
which answers `-32021` otherwise:

```haskell
"skills/list" -> fmap Just $
  requireClientCapabilities
    (object ["extensions" .= object ["io.modelcontextprotocol/skills" .= object []]])
    (pure $ ProcessSuccess $ object ["skills" .= ([] :: [Value]), "ttlMs" .= (60000 :: Int)])
```

In a `2026-07-28` request the library adds `resultType`, the server info and
(for the cacheable methods) the caching hints only where the result does
not set them.

A fully documented example server lives in
[`mcp-server/example/`](https://github.com/DPella/mcp/tree/main/mcp-server/example).

## Features

- **Three transports**: authenticated HTTP, simple unauthenticated HTTP, and stdio
- **Pluggable authentication** via `servant-auth-server` (authenticated HTTP
  transport); the application picks the scheme with `type instance MCPAuth = ...`,
  e.g. `'[JWT]`
- **Simple HTTP** for local development or behind a reverse proxy (`simpleHttpApp`)
- **Extensible handler framework**: `ProcessHandlers` record with optional
  handlers for each MCP method, plus a catch-all (`fallbackHandler`) for
  methods of MCP extensions
- **Per-request context**: `getCurrentUser` and `getRequestContext` (protocol
  era and version, client capabilities, log level, HTTP headers) inside
  every handler
- **Error helpers**: `requireClientCapabilities`, `resourceNotFound`,
  `rpcErrorWithData`
- **Tool helpers**: `ToolHandler`, `toolHandler`, `withToolHandlers`,
  `toolTextResult`, `toolTextError`
- **Server-to-client requests**: `ProcessClientInput` for sampling,
  elicitation, and other client callbacks on both transports (legacy
  revision only)
- **MCP 2025-06-18 and 2026-07-28** on the same endpoint, with
  `server/discover`, per-request metadata, header validation, caching hints
  and extensions for the stateless revision

## License

MPL-2.0

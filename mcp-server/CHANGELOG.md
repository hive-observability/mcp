# Changelog

## 0.4.0.0

This release brings the library from MCP revision `2025-06-18` to serving
`2025-06-18` and the stateless `2026-07-28` side by side. It collects the
breaking changes of four steps: the configurable authentication scheme, the
rewritten HTTP transport core, the extension points (request context,
catch-all handler, `extensions`), and the new revision. Requires
`mcp-types` 0.2.

### Added
- **MCP revision `2026-07-28`** (the stateless, "modern" era), served next to
  `2025-06-18` on the same endpoint, by both HTTP transports and by stdio,
  with the same handlers. A request is modern when its `params._meta` names
  `io.modelcontextprotocol/protocolVersion` or its method is
  `server/discover` (on HTTP also when its `MCP-Protocol-Version` header
  names `2026-07-28`); every other request is served as before. For a modern
  request:
  - the per-request `_meta` is validated (`protocolVersion` and
    `clientCapabilities` required, `logLevel` optional; `-32602`, HTTP `400`
    otherwise) and becomes the request context (`ModernEra`, version, typed
    and raw capabilities, log level, headers); nothing stored by a legacy
    `initialize` or `logging/setLevel` is read or changed, and
    `mcp_handler_init` does not run;
  - on HTTP the headers are checked against the body: `MCP-Protocol-Version`,
    `Mcp-Method`, and `Mcp-Name` for `tools/call`, `prompts/get` and
    `resources/read` (Base64 sentinel values decoded); a missing, mismatched
    or malformed header is `-32020` with `400`. Then an unsupported version
    is `-32022` with `data.supported` and `data.requested` and `400`, and an
    `Accept` without `application/json` is `406`;
  - the answer is one JSON-RPC response with `Content-Type:
    application/json` (HTTP `404` for `-32601`, `400` for `-32020`, `-32021`,
    `-32022`, `200` otherwise); a request id of `null` is `-32600`;
  - `server/discover` is answered by the library (`supportedVersions:
    ["2026-07-28"]`, capabilities with `extensions`, instructions, caching
    hints, server info);
  - `initialize`, `ping`, `logging/setLevel`, `resources/subscribe` and
    `resources/unsubscribe` are `-32601`;
  - `subscriptions/listen` is `-32601` when the server advertises nothing to
    subscribe to, and otherwise acknowledged with an empty filter on an SSE
    stream that stays open (keep-alive comments every 15 seconds) until the
    client closes it; stdio sends the acknowledgement only;
  - results carry `resultType: "complete"`,
    `_meta["io.modelcontextprotocol/serverInfo"]`, and on the cacheable
    methods `ttlMs` and `cacheScope`, each only where the handler did not set
    it; `_meta` objects stay `_meta`;
  - the error codes the revision forbids are not sent: a handler's `-32002`
    becomes `-32602`, `-32042` and undefined codes from `-32099` to `-32020`
    become `-32603`;
  - a handler's `ProcessClientInput` ends the request with `-32021` (the
    client did not declare `sampling`, `elicitation` or `roots`) or `-32603`:
    the revision has no server-to-client requests, and multi round-trip
    requests are not supported yet.
- `MCP.Server.Modern`: what the transports share for the new revision
  (`requestEra`, `parseRequestMeta`, `modernRequestContext`,
  `unsupportedVersionError`, `runModernRequest`, `discoverResult`,
  `modernResultValue`, `modernErrorInfo`, `clientInputUnsupported`, ...).
  Applications do not need it.
- Caching hints: `MCPServerState` fields `mcp_cache_ttl_ms` (default `0`)
  and `mcp_cache_scope` (default `CachePrivate`), sent as `ttlMs` and
  `cacheScope` on the cacheable results of modern requests.
- Error helpers in `MCP.Server.Common`: `rpcErrorWithData` (a JSON-RPC error
  with `data`, carried in the new state field `mcp_error_data` and read by
  the transports with `takeErrorData`), `resourceNotFound` (`-32602` in the
  modern era, `-32002` in the legacy one, both with the URI in `data`),
  `requireClientCapabilities` and `missingClientCapabilities` (`-32021` with
  `data.requiredCapabilities`).
- `MCP.Server.HTTP.Internal`: `modernHeaderMismatch`, `decodeHeaderValue`,
  and the `MCPEventStream` step `EventKeepAlive`.
- The example server advertises a vendor extension served by the
  `fallbackHandler`, sets caching hints, restricts the unauthenticated mode
  to localhost origins, and has a `--conformance` mode with the fixtures of
  the official MCP conformance suite.
- Optional `Origin` validation for the HTTP transports: the new field
  `mcp_origin_validator :: Maybe (Text -> Bool)` of `MCPServerState`. When it
  is `Just allowed`, a request whose `Origin` header is present and not
  accepted by `allowed` (or not valid UTF-8) is answered with
  `403 Forbidden` before it is processed; requests without `Origin` pass. On
  the authenticated transport authentication is checked first. The default
  (`initMCPServerState`) is `Nothing`, so existing deployments are not
  restricted. The 2025-06-18 specification requires servers to validate
  `Origin` against DNS rebinding; set it for any server a browser can reach,
  and in particular restrict a `simpleHttpApp` server on localhost to
  localhost origins.
- `clientInputErrorInfo` in `MCP.Server.Common`: the error a request ends
  with when the client answers its server-to-client request with an error.
- Per-request context for handlers, read with
  `getRequestContext :: MCPServerT (Maybe RequestContext)` in the style of
  `getCurrentUser`. A `RequestContext` holds the protocol era of the request
  (`ProtocolEra`: `LegacyEra` or `ModernEra`), the protocol version in effect,
  the client capabilities (typed, and the raw JSON), the requested log level
  and the HTTP request headers; each is `Nothing` when unknown. Every
  transport sets it before a handler runs, including the continuation of a
  `ProcessClientInput`, and restores the previous context afterwards (none,
  between requests), also when the handler fails or throws. For a legacy request the HTTP transports fill in the
  headers and the `MCP-Protocol-Version` header's value (client
  capabilities are unknown there: there are no sessions), the stdio
  transport the version and capabilities of `initialize`; a modern request's
  context comes from its `_meta` (see above). Also new:
  `redactCredentialHeaders` (the `Show` instance of `RequestContext` uses it,
  as the headers include credentials such as `Authorization`; the field
  itself is unfiltered, and the redaction is best-effort by header name),
  `legacyRequestContext`, `withRequestContext` (for applications that call
  `processMethod` directly; it restores the previous context on exit, so it
  nests), `MCP.Server.HTTP.Internal.httpRequestContext` and the
  `MCPServerState` field `mcp_request_context`. The stdio transport
  keeps what `initialize` established in its own loop, not in
  `MCPServerState`.
- `mcp` depends on `case-insensitive` directly (it already did through
  `http-types`), for the case-insensitive header names in
  `redactCredentialHeaders`.
- Catch-all method handler: the new field `fallbackHandler :: Maybe (Text ->
  Value -> MCPServerT (Maybe (ProcessResult Value)))` of `ProcessHandlers`.
  It receives the method name and raw params of every request the library
  has no handler for (methods it does not know, such as those of MCP
  extensions like `skills/list` or `tasks/get`, and built-in methods whose
  own handler is `Nothing`) and answers it with `Just` a result, or declines
  with `Nothing`, in which case the request is answered as before: `-32601`
  (method not found), or, for a built-in method whose handler is unset and
  whose params are malformed, `-32602` (invalid params). It never shadows a
  built-in method whose handler is set, nor `initialize`, `ping` and
  `logging/setLevel`; on stdio the initialization gate applies to it. It
  runs in `MCPServerT` with `getCurrentUser` and `getRequestContext`
  available, on both HTTP
  transports and stdio, and its results are post-processed like the
  built-in ones. `defaultProcessHandlers` leaves it `Nothing`, so nothing
  changes until an application sets it.
- `ServerCapabilities` and `ClientCapabilities` (from `mcp-types`) have an
  `extensions` map for MCP extensions (revision `2026-07-28`), omitted from
  the JSON when `Nothing`; see the `mcp-types` changelog.

### Changed
- A legacy HTTP message whose `MCP-Protocol-Version` header names a revision
  other than `2025-03-26`, `2025-06-18` and `2025-11-25` is answered with
  `400` and JSON-RPC error `-32600` (`data.supported`, `data.requested`), as
  `2025-06-18` requires; without the header nothing changes. A header that
  names `2026-07-28` makes the request modern (a request without `_meta` is
  then `-32602`).
- `withToolHandlers`: a modern request that misses required arguments gets a
  tool result with `isError: true` naming them; legacy requests (and direct
  `processMethod` calls without a request context) keep getting `-32602`.
- The legacy transports attach `mcp_error_data` as the `data` of a
  `ProcessRPCError`; it is only set by the new helpers, so existing handlers
  send the same bytes as before.
- **Breaking** (`MCP.Server.HTTP.Internal`): `MCPEventStream` has a new
  constructor, `EventKeepAlive`; code that consumes a stream by pattern
  matching must handle it (write an SSE comment).
- `mcp` depends on `base64-bytestring` (`>=1.2 && <1.3`) to decode Base64
  header values; it was already a transitive dependency through `jose`.
- **Breaking**: the authentication scheme of the authenticated HTTP transport
  (`MCPAPI` / `mcpAPI`) is no longer hard-coded to JWT. `MCPAPI` now uses
  `Auth MCPAuth MCPHandlerUser`, where `MCPAuth :: [Type]` is a new open type
  family exported from `MCP.Server.Common` (and `MCP.Server`). The library
  provides no instance, so any scheme with a `servant-auth-server` `IsAuth`
  instance can be plugged in (for example an opaque-token lookup). The
  READMEs, haddocks and package description document the new requirement.
- **Breaking**: both HTTP transports are now a Servant `Raw` endpoint at
  `/mcp` that hands every request to one core,
  `MCP.Server.HTTP.Internal.handleMCPHTTPRequest`. The core receives the
  method, headers and body (`MCPHTTPRequest`) and returns status, headers and
  body (`MCPHTTPResponse`), so the library, not Servant's content
  negotiation, decides every response. Types:
  - `MCPAPI = "mcp" :> Auth MCPAuth MCPHandlerUser :> Raw` (was a `StreamPost`
    and a `StreamGet` route); `mcpAPI` keeps its type
    `MVar MCPServerState -> Server MCPAPI`, which now unfolds to
    `AuthResult MCPHandlerUser -> Tagged Handler Application`.
  - `SimpleHTTPAPI = "mcp" :> Raw`; `simpleHttpApp` is unchanged.
  - `handleMCPRequest :: MVar MCPServerState -> AuthResult MCPHandlerUser ->
    Tagged Handler Application` (was a `StreamPost` handler taking the
    decoded `JSONRPCMessage`).
  - Removed `handleMCPEvents` (the `GET` handler) and
    `MCP.Server.HTTP.Internal.handleMCPRequestCore`; added
    `MCPHTTPRequest`, `MCPHTTPResponse`, `MCPHTTPBody`, `MCPEventStream`,
    `handleMCPHTTPRequest`, `mcpHTTPApplication`, `mcpHTTPResponseToWai`
    and `renderSSEEvent` to `MCP.Server.HTTP.Internal`. `JSONRPCFrame` and
    `JSONRPCEvent` stay.
  - `mcp` now depends on `http-types` directly (it already did through
    `servant` and `wai`).
- **Breaking**: `mcp_pending_responses` is now
  `IntMap (MVar (Either JSONRPCErrorInfo Aeson.Value))` (was
  `IntMap (MVar Aeson.Value)`), so a client's error answer can reach the
  waiting request. `MCP.Server.HTTP.Internal.MCPHTTPRequest`'s
  `mcp_http_body` is the action that reads the body
  (`IO ByteString`), and `MCPEventStream` has a new `EventScoped` step.
- The HTTP transports follow the Streamable HTTP transport of MCP
  `2025-06-18` where they deviated from it:
  - A `POST`ed notification, or a response or client error that answers a
    pending server-to-client request, is answered with
    `202 Accepted` and no body (was `200` with an SSE event carrying a
    made-up `"ok"` notification, or an empty stream, or `400` for a client
    error). A response to a server-to-client request (`ProcessClientInput`)
    still wakes the request waiting for it; a response that no request waits
    for is answered with `400` and a JSON-RPC error without id (was a stream
    aborted after `200`).
  - A body that is not JSON is answered with `400` and JSON-RPC error
    `-32700`; JSON that is not a single JSON-RPC message, a request with a
    wrong `jsonrpc` version or with an invalid `id`, with `400` and `-32600`
    (was `400` with a plain-text or Servant-generated body).
  - `GET`, `DELETE` and every other method but `POST` are answered with
    `405 Method Not Allowed` and `Allow: POST`; the server offers no
    standalone SSE stream (`GET` used to return `200` with an empty stream).
  - A `ProcessServerError` is sent as JSON-RPC error `-32603` (internal
    error) on the response stream, also when it comes from the continuation
    of a `ProcessClientInput`; the stream used to be aborted after its `200`
    had been sent.
  - On the authenticated route, after the path check (`404` for paths below
    `/mcp`), authentication comes first: an unauthenticated request gets
    `401` whatever its method, `Origin`, content type or body (unauthenticated malformed bodies used to get `400`/`415`, other
    methods `405`). The `401` bodies are unchanged.
  - Unchanged: a request is answered with `200` and an SSE stream whose
    frames are byte-for-byte what they were; a wrong or missing
    `Content-Type` gets `415`; an `Accept` header that excludes
    `text/event-stream` gets `406`; a path below `/mcp` gets `404`.
- The HTTP transports no longer gate requests on `initialize`. They have no
  sessions, so the process-wide `mcp_server_initialized` flag was wrong
  there: one client's `initialize` opened the server for every client, and
  after a restart every connected client got `-32002` until some client sent
  `initialize` again. They now call `processMethod True`, so every request is
  processed whether or not `initialize` was seen. This is a lifecycle check,
  not access control: the authenticated transport still authenticates every
  request. `initialize` still sets `mcp_server_initialized`, and that flag
  still decides when `mcp_handler_init` runs. The stdio transport, where one
  process serves one client, keeps the gate. `processMethod`'s signature is
  unchanged; its haddock describes how each transport passes the flag.

### Fixed
- `withToolHandlers` answers a `tools/call` for an unknown tool name with
  JSON-RPC error `-32602` (invalid params), as the `2025-06-18` specification
  shows, instead of `-32601` (method not found). The message text
  (`Tool not found: <name>`) is unchanged.
- A client's JSON-RPC error in answer to a server-to-client request
  (`ProcessClientInput`) no longer leaves the HTTP request waiting forever:
  it ends the request with `-32603` (`clientInputErrorInfo`); stdio answers
  the same case the same way (it used to send `-32603` with only the
  client's message). The entry in `mcp_pending_responses` is now removed
  when the answer arrives, when the response stream ends, or when the thread
  serving it receives an exception; it used to stay when the stream ended
  without an answer. Known limitation: a client that disconnects silently
  while the server waits is not detected under Warp, so its entry and the
  waiting thread stay until an answer arrives; a wait timeout or keep-alive
  writes would be needed and are not part of this release.
- The HTTP transports decide `403`, `405` and `415` before reading the
  request body, and reject notifications, responses and errors whose
  `jsonrpc` is not `"2.0"` with `400` / `-32600` (requests already were).

### Migration
- `MCPServerState` fields, all changes since 0.3.2.0: five new fields,
  `mcp_origin_validator` (`Nothing`), `mcp_request_context` (`Nothing`),
  `mcp_cache_ttl_ms` (`0`), `mcp_cache_scope` (`CachePrivate`) and
  `mcp_error_data` (`Nothing`); `mcp_pending_responses` has a new type (see
  below). `initMCPServerState` keeps its arguments and sets the new fields to
  the values shown, and record updates keep compiling. Code that builds the
  record with record syntax adds the five fields; positional construction
  passes five more arguments. To turn `Origin` validation on:

  ```haskell
  state = (initMCPServerState ...)
    { mcp_origin_validator = Just (`elem` ["https://app.example.com"]) }
  ```
- Nothing is needed to serve modern clients: existing handlers are reached
  by both eras. Things to check:
  - handlers that answer a missing resource or prompt with a code of their
    own: use `resourceNotFound`, or `-32602`, which both revisions accept;
  - handlers that return `ProcessClientInput`: modern clients cannot answer
    it (see above);
  - `mcp_handler_init` does not run for modern clients: initialise the
    handler state in `initMCPServerState`, and use `getCurrentUser` for
    identity;
  - raise `mcp_cache_ttl_ms` when your tool, prompt and resource lists are
    static, and set `mcp_cache_scope = CachePublic` only when they are the
    same for every user;
  - advertising `listChanged` (or `resources.subscribe`) makes the server
    accept `subscriptions/listen` streams, which never carry a notification.
- Applications serving `MCPAPI` must add exactly one instance. To keep the
  previous JWT behaviour (with `DataKinds` and `TypeFamilies` enabled):

  ```haskell
  import Servant.Auth.Server (JWT)

  type instance MCPAuth = '[JWT]
  ```

  Without it, `serveWithContext (Proxy @MCPAPI) ...` fails to compile with
  `No instance for 'AreAuths MCPAuth ...'`. Applications that only use the
  stdio transport or `simpleHttpApp` need no instance.
- Code that only serves `MCPAPI` with `serveWithContext` or
  `hoistServerWithContext ... (mcpAPI state)`, or calls `simpleHttpApp`,
  compiles unchanged. Code that called `handleMCPEvents` or
  `handleMCPRequestCore`, or took the old route structure apart
  (`postHandler :<|> getHandler`), must use `mcpAPI`, `simpleHttpApp` or
  `MCP.Server.HTTP.Internal.mcpHTTPApplication` instead.
- Clients that treated the `200` + `"ok"` reply to a notification as success
  must accept `202` (every Streamable HTTP client does).
- With the `initialize` gate gone on HTTP, a request can reach a handler
  before `mcp_handler_init` has ever run, and after a server restart the hook
  does not run again until some client sends `initialize`. Applications that
  relied on the gate to guarantee initialised handler state must not rely on
  it on HTTP: initialise the state in `initMCPServerState`, or have handlers
  cope with uninitialised state (stdio still enforces the gate).
- Code that reads `mcp_pending_responses` or fills its `MVar`s must use
  `Right result` for a result and `Left errorInfo` for a client error.
- `ServerCapabilities` has a new field, `extensions`. Code that builds it
  with record syntax adds `extensions = Nothing` (the JSON sent to clients is
  then unchanged); positional construction takes one more argument.
- `ProcessHandlers` has a new field, `fallbackHandler`. Code that starts from
  `defaultProcessHandlers` (or `withToolHandlers`) and sets fields with record
  updates keeps compiling; code that applies the `ProcessHandlers`
  constructor positionally passes one more argument (`Nothing`).

## 0.3.2.0

### Fixed
- Use the authenticated user from each HTTP request when processing JWT-authenticated
  MCP requests.

## 0.3.1.0

### Added
- Simple unauthenticated HTTP transport (`SimpleHTTPAPI` / `simpleHttpApp`) in
  `MCP.Server.HTTP`, for local development or use behind a reverse proxy.
- `MCP.Server.HTTP.Internal`: shared handler core factored out of the HTTP
  transport, eliminating duplication between the JWT and simple transports.
- `--simple-http` flag in the example server.
- Integration tests for the simple HTTP transport.

## 0.3.0.1

### Added
- Protocol types extracted into `mcp-types`; server remains as `mcp`.
- `MCP.Server.Common`: transport-agnostic types, state, request routing, and tool helpers.
- `MCP.Server.HTTP`: Servant-based HTTP transport with JWT authentication and SSE responses.
- `MCP.Server.Stdio`: stdio transport reading/writing JSON-RPC messages line-by-line.
- `MCP.Server`: re-exports all three submodules for backwards compatibility.
- Re-exports `MCP.Protocol` and `MCP.Types` from `mcp-types` for convenience.
- Integration test suite covering both HTTP and stdio transports.

### Migration
- Change `import MCP` to `import MCP.Server`.
- If you only need types, depend on `mcp-types` instead of `mcp`.

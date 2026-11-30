# Changelog

## Unreleased

### Changed
- **Breaking**: the authentication scheme of the authenticated HTTP transport
  (`MCPAPI` / `mcpAPI`) is no longer hard-coded to JWT. `MCPAPI` now uses
  `Auth MCPAuth MCPHandlerUser`, where `MCPAuth :: [Type]` is a new open type
  family exported from `MCP.Server.Common` (and `MCP.Server`). The library
  provides no instance, so any scheme with a `servant-auth-server` `IsAuth`
  instance can be plugged in (for example an opaque-token lookup).

### Fixed
- `withToolHandlers` answers a `tools/call` for an unknown tool name with
  JSON-RPC error `-32602` (invalid params), as the `2025-06-18` specification
  shows, instead of `-32601` (method not found). The message text
  (`Tool not found: <name>`) is unchanged.
- The test suite and the example server compile again: both now declare
  `type instance MCPAuth = '[JWT]`.
- Documentation (READMEs, haddocks, package description) describes `MCPAuth`
  and no longer refers to the HTTP transport as JWT-only or to the
  nonexistent module `MCP.Server.SimpleHTTP`.

### Migration
- Applications serving `MCPAPI` must add exactly one instance. To keep the
  previous JWT behaviour (with `DataKinds` and `TypeFamilies` enabled):

  ```haskell
  import Servant.Auth.Server (JWT)

  type instance MCPAuth = '[JWT]
  ```

  Without it, `serveWithContext (Proxy @MCPAPI) ...` fails to compile with
  `No instance for 'AreAuths MCPAuth ...'`. Applications that only use the
  stdio transport or `simpleHttpApp` need no instance.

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

{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}

{- |
Module:      MCP.Server.HTTP.Internal
License:     MPL-2.0
Maintainer:  <matti@dpella.io>, <lobo@dpella.io>

Shared internals for HTTP-based MCP transports.

Both HTTP transports in "MCP.Server.HTTP", the authenticated
transport t'MCP.Server.HTTP.MCPAPI', whose scheme is chosen by 'MCPAuth',
and the unauthenticated 'MCP.Server.HTTP.simpleHttpApp', are
Servant t'Servant.API.Raw' endpoints that hand every request at @\/mcp@ to
'mcpHTTPApplication'.  That WAI application reads the request into
a t'MCPHTTPRequest' (method, headers, body) and runs the core,
'handleMCPHTTPRequest', which decides the complete t'MCPHTTPResponse':
status, headers and body.  The core is pure with respect to HTTP framing,
so it can be tested and reused without Servant.

The core implements the Streamable HTTP transport of MCP revision
@2025-06-18@:

* @POST@ with a JSON-RPC request: @200@, @Content-Type: text\/event-stream@,
  an SSE stream carrying the response (preceded by any server-to-client
  request a handler makes through 'ProcessClientInput').  Requests are not
  gated on @initialize@ (there are no sessions to tie it to).
* @POST@ with a JSON-RPC notification or response: @202 Accepted@, no body.
* A body that is not JSON: @400@ with JSON-RPC error @-32700@; JSON that is
  not a single JSON-RPC message, or a request with a wrong @jsonrpc@ version
  or an invalid @id@: @400@ with JSON-RPC error @-32600@.
* A @Content-Type@ other than @application\/json@: @415@.  An @Accept@
  header that excludes @text\/event-stream@ on a request: @406@.
* Any method but @POST@: @405@ with @Allow: POST@ (no standalone SSE stream
  is offered on @GET@).
* An @Origin@ header rejected by 'mcp_origin_validator': @403@, no body.

While a request's handler runs (and the continuation of a
'ProcessClientInput'), 'getCurrentUser' returns the authenticated user and
'getRequestContext' the request's t'RequestContext' ('httpRequestContext');
both are cleared afterwards.
-}
module MCP.Server.HTTP.Internal (
    -- * Raw request and response
    MCPHTTPRequest (..),
    MCPHTTPResponse (..),
    MCPHTTPBody (..),
    MCPEventStream (..),

    -- * Core request handler
    handleMCPHTTPRequest,
    httpRequestContext,

    -- * WAI glue
    mcpHTTPApplication,
    mcpHTTPResponseToWai,
    renderSSEEvent,

    -- * SSE framing (Servant content type, kept for compatibility)
    JSONRPCFrame,
    JSONRPCEvent,
) where

import Control.Concurrent.MVar
import Control.Monad (when)
import Control.Monad.Except
import Control.Monad.State.Lazy
import Data.Aeson (encode, object, toJSON, (.=))
import Data.Aeson qualified as Aeson
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy.Char8 qualified as BSL
import Data.IntMap qualified as IM
import Data.Maybe (fromMaybe, isJust)
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import MCP.Server.Common
import Network.HTTP.Media ((//))
import Network.HTTP.Media qualified as Media
import Network.HTTP.Types (
    Method,
    RequestHeaders,
    ResponseHeaders,
    Status,
    hAccept,
    hContentType,
    methodPost,
    status200,
    status202,
    status400,
    status403,
    status404,
    status405,
    status406,
    status415,
 )
import Network.Wai qualified as Wai
import Servant.API (Accept (..), FramingRender (..), MimeRender (..))

-- ---------------------------------------------------------------------------
-- SSE framing types
-- ---------------------------------------------------------------------------

-- | Frame for JSON-RPC messages — appends a newline after each chunk.
data JSONRPCFrame

instance FramingRender JSONRPCFrame where
    framingRender _ f = fmap (\x -> f x <> "\n")

-- | Content-type for Server-Sent Events.
data JSONRPCEvent

instance Accept JSONRPCEvent where
    contentType _ = "text" // "event-stream"

instance MimeRender JSONRPCEvent JSONRPCMessage where
    mimeRender _ val =
        ("event: message\n" <>) $
            ("data:" <> encode (toJSON val) <> "\n")

{- | Render one JSON-RPC message as a complete SSE event, terminator included:

@
event: message
data:{...}

@

These are the same bytes the earlier Servant @StreamPost@ endpoint produced
('JSONRPCEvent' content, 'JSONRPCFrame' framing).
-}
renderSSEEvent :: JSONRPCMessage -> BSL.ByteString
renderSSEEvent msg = mimeRender (Proxy :: Proxy JSONRPCEvent) msg <> "\n"

-- ---------------------------------------------------------------------------
-- Raw request and response
-- ---------------------------------------------------------------------------

-- | An HTTP request to the MCP endpoint, as the core sees it.
data MCPHTTPRequest = MCPHTTPRequest
    { mcp_http_method :: Method
    -- ^ Request method, e.g. @POST@
    , mcp_http_headers :: RequestHeaders
    -- ^ All request headers
    , mcp_http_body :: BSL.ByteString
    -- ^ The complete request body
    }

-- | The complete HTTP response the core chose for a request.
data MCPHTTPResponse = MCPHTTPResponse
    { mcp_http_status :: Status
    , mcp_http_response_headers :: ResponseHeaders
    -- ^ Response headers, @Content-Type@ included where there is a body
    , mcp_http_response_body :: MCPHTTPBody
    }

-- | Body of an t'MCPHTTPResponse'.
data MCPHTTPBody
    = -- | No body (e.g. @202@, @405@)
      MCPHTTPBodyEmpty
    | -- | A fixed body (e.g. a JSON-RPC error on @400@)
      MCPHTTPBodyBytes BSL.ByteString
    | -- | An SSE stream of JSON-RPC messages, each rendered by 'renderSSEEvent'
      MCPHTTPBodySSE MCPEventStream

{- | A stream of JSON-RPC messages sent as SSE events.

Unlike Servant's @StepT@ it has no error step: every failure the core knows
about is turned into a JSON-RPC error message on the stream, so a stream is
never cut off after its @200@ status has been sent.
-}
data MCPEventStream
    = -- | End of the stream
      EventStop
    | -- | Send a message, then continue
      EventYield JSONRPCMessage MCPEventStream
    | -- | Run an action (e.g. wait for the client's answer), then continue
      EventAwait (IO MCPEventStream)

-- ---------------------------------------------------------------------------
-- WAI glue
-- ---------------------------------------------------------------------------

{- | WAI application for the MCP endpoint.

Expects the request's 'Wai.pathInfo' to be what is left after the endpoint
path (Servant's t'Servant.API.Raw' strips @mcp@): an empty path (or a single
trailing slash) is the endpoint itself, anything else is answered with
@404@.  The request body is read completely before the core runs.

When @mb_user@ is @'Just' user@, the server calls @mcp_handler_init user@
on an @initialize@ request while 'mcp_server_initialized' is still unset
(authenticated transport), and 'getCurrentUser' returns the user while the
request's handler runs.  With 'Nothing' (@simpleHttpApp@) the init hook is
skipped.
-}
mcpHTTPApplication ::
    MVar MCPServerState ->
    -- | Authenticated user, if available
    Maybe MCPHandlerUser ->
    Wai.Application
mcpHTTPApplication state_var mb_user wai_req respond
    | not (endpointPath (Wai.pathInfo wai_req)) =
        respond $ Wai.responseLBS status404 [] ""
    | otherwise = do
        body <- Wai.strictRequestBody wai_req
        resp <-
            handleMCPHTTPRequest state_var mb_user $
                MCPHTTPRequest
                    { mcp_http_method = Wai.requestMethod wai_req
                    , mcp_http_headers = Wai.requestHeaders wai_req
                    , mcp_http_body = body
                    }
        respond (mcpHTTPResponseToWai resp)
  where
    endpointPath [] = True
    endpointPath [""] = True
    endpointPath _ = False

-- | Convert an t'MCPHTTPResponse' into a WAI response.
mcpHTTPResponseToWai :: MCPHTTPResponse -> Wai.Response
mcpHTTPResponseToWai MCPHTTPResponse{..} =
    case mcp_http_response_body of
        MCPHTTPBodyEmpty -> Wai.responseLBS mcp_http_status mcp_http_response_headers ""
        MCPHTTPBodyBytes bytes -> Wai.responseLBS mcp_http_status mcp_http_response_headers bytes
        MCPHTTPBodySSE stream ->
            Wai.responseStream mcp_http_status mcp_http_response_headers $ \write flush ->
                let loop EventStop = flush
                    loop (EventAwait next) = next >>= loop
                    loop (EventYield msg rest) = do
                        write (BB.lazyByteString (renderSSEEvent msg))
                        flush
                        loop rest
                 in loop stream

-- ---------------------------------------------------------------------------
-- Core request handler
-- ---------------------------------------------------------------------------

{- | Transport-agnostic HTTP request handler: decides status, headers and
body for one request to the MCP endpoint.

Checks, in this order: @Origin@ ('mcp_origin_validator', @403@), method
(@405@), @Content-Type@ (@415@), body (@400@), and for requests @Accept@
(@406@).  A notification or response is answered with @202@; a response that
matches a pending server-to-client request (see 'ProcessClientInput') wakes
the stream waiting for it.  A request is processed with 'processMethod' and
answered with an SSE stream.  Authentication is not part of the core; the
authenticated transport checks it before calling here.

The HTTP transports have no sessions, so requests are not gated on
'mcp_server_initialized': a request is processed whether or not any client
has sent @initialize@ (see 'processMethod').  The flag is still set by
@initialize@ and still decides when @mcp_handler_init@ runs.
-}
handleMCPHTTPRequest ::
    MVar MCPServerState ->
    -- | Authenticated user, if available (see 'mcpHTTPApplication')
    Maybe MCPHandlerUser ->
    MCPHTTPRequest ->
    IO MCPHTTPResponse
handleMCPHTTPRequest state_var mb_user req@MCPHTTPRequest{..} = do
    validator <- mcp_origin_validator <$> readMVar state_var
    if originAllowed validator mcp_http_headers
        then handleAllowedRequest state_var mb_user req
        else return (emptyResponse status403 [])

{- | Whether an origin validator lets a request through: no validator, no
@Origin@ header, or a UTF-8 @Origin@ value the validator accepts.
-}
originAllowed :: Maybe (Text -> Bool) -> RequestHeaders -> Bool
originAllowed Nothing _ = True
originAllowed (Just allowed) hdrs =
    case lookup "Origin" hdrs of
        Nothing -> True
        Just raw -> either (const False) allowed (decodeUtf8' raw)

-- | 'handleMCPHTTPRequest' once the @Origin@ check has passed.
handleAllowedRequest ::
    MVar MCPServerState ->
    Maybe MCPHandlerUser ->
    MCPHTTPRequest ->
    IO MCPHTTPResponse
handleAllowedRequest state_var mb_user MCPHTTPRequest{..}
    | mcp_http_method /= methodPost = return methodNotAllowed
    | not jsonContentType = return (emptyResponse status415 [])
    | otherwise =
        case Aeson.eitherDecode mcp_http_body of
            Left err ->
                return $ badRequest pARSE_ERROR ("Parse error: " <> T.pack err) Nothing
            Right json_value -> case Aeson.fromJSON json_value of
                Aeson.Error err ->
                    return $
                        badRequest
                            iNVALID_REQUEST
                            ("Invalid JSON-RPC message: " <> T.pack err)
                            Nothing
                Aeson.Success msg -> do
                    logDebug "[request] " (encode msg)
                    handleMessage msg
  where
    jsonContentType =
        case lookup hContentType mcp_http_headers of
            Nothing -> False
            Just ct -> isJust (Media.matchContent ["application" // "json"] ct)
    acceptsEventStream =
        isJust $
            Media.matchAccept ["text" // "event-stream"] $
                fromMaybe "*/*" (lookup hAccept mcp_http_headers)

    logDebug :: BSL.ByteString -> BSL.ByteString -> IO ()
    logDebug prefix body = do
        lvl <- mcp_log_level <$> readMVar state_var
        case lvl of
            Just level | level >= Debug -> BSL.putStrLn (prefix <> body)
            _ -> return ()

    handleMessage :: JSONRPCMessage -> IO MCPHTTPResponse
    handleMessage = \case
        -- Notifications are accepted and not processed further.
        NotificationMessage _ -> return accepted
        -- A client may answer a server-to-client request with an error.  It is
        -- accepted, but cannot be handed to the waiting continuation, which
        -- only takes a result.
        ErrorMessage _ -> return accepted
        -- Fill in the MVar of the pending server-to-client request.
        ResponseMessage (JSONRPCResponse _ (RequestId req_id) result) ->
            case Aeson.fromJSON req_id of
                Aeson.Error _ ->
                    return $ badRequest iNVALID_REQUEST "Invalid response id" Nothing
                Aeson.Success req_index -> do
                    mb_mvar <- modifyMVar state_var $ \cur_st ->
                        let pending = mcp_pending_responses cur_st
                         in return
                                ( cur_st{mcp_pending_responses = IM.delete req_index pending}
                                , IM.lookup req_index pending
                                )
                    case mb_mvar of
                        Nothing ->
                            return $
                                badRequest
                                    iNVALID_REQUEST
                                    "Server received unexpected response"
                                    Nothing
                        Just mvar -> do
                            _ <- tryPutMVar mvar result
                            return accepted
        RequestMessage (JSONRPCRequest jsonrpc req_id method params)
            | jsonrpc /= rPC_VERSION ->
                return $
                    badRequest
                        iNVALID_REQUEST
                        ("Invalid jsonrpc version, must be '" <> rPC_VERSION <> "'")
                        (validId req_id)
            | not (isValidRequestId req_id) ->
                return $
                    badRequest
                        iNVALID_REQUEST
                        "Invalid request ID, must be string, number, or null"
                        Nothing
            | not acceptsEventStream -> return (emptyResponse status406 [])
            | otherwise -> do
                stream <- processRequest req_id method params
                return $
                    MCPHTTPResponse
                        { mcp_http_status = status200
                        , mcp_http_response_headers = [(hContentType, "text/event-stream")]
                        , mcp_http_response_body = MCPHTTPBodySSE stream
                        }

    validId req_id
        | isValidRequestId req_id = Just req_id
        | otherwise = Nothing

    processRequest :: RequestId -> Text -> Aeson.Value -> IO MCPEventStream
    processRequest req_id method params = do
        server_initialized <- mcp_server_initialized <$> readMVar state_var

        -- Initialize handler state on first initialize request
        -- (only when an authenticated user is available)
        case mb_user of
            Just auth_user ->
                when (not server_initialized && method == "initialize") $
                    modifyMVar_ state_var $
                        \cur_st@MCPServerState
                            { mcp_handler_state = handler_st
                            , mcp_handler_init = mb_handler_init
                            } -> case mb_handler_init of
                                Nothing -> return cur_st
                                Just handler_init -> do
                                    h_st' <- handler_init auth_user handler_st
                                    return cur_st{mcp_handler_state = h_st'}
            Nothing -> return ()

        -- Process the request routing to the appropriate handler.
        -- Set mcp_current_user and mcp_request_context while the handler
        -- runs, then clear them before releasing the shared state. Handlers
        -- read them via getCurrentUser and getRequestContext. If the handler
        -- throws, modifyMVar puts the state from before the request back.
        --
        -- HTTP has no sessions: mcp_server_initialized is shared by every
        -- client of the process, so it says nothing about the client sending
        -- this request. Requests are processed as if initialized (see
        -- processMethod).
        res <-
            modifyMVar state_var $
                runWithCurrentUser (processMethod True method params)

        -- Log the response if debug level
        logDebug ("[response] " <> BSL.fromStrict (encodeUtf8 method) <> " -> ") $
            case res of
                ProcessSuccess val -> encode val
                ProcessRPCError code msg -> encode $ object ["error" .= msg, "code" .= code]
                ProcessServerError err -> encode $ object ["serverError" .= err]
                ProcessClientInput{} -> "client-input"

        -- Get the stream to return
        stream <- resultStream req_id res

        -- Finalize handler state after use
        modifyMVar_ state_var $
            \st@MCPServerState
                { mcp_handler_state = handler_st
                , mcp_handler_finalize = mb_finalizer
                } -> do
                    case mb_finalizer of
                        Nothing -> return st
                        Just handler_finalize -> do
                            handler_st' <- handler_finalize handler_st
                            return st{mcp_handler_state = handler_st'}
        return stream

    resultStream :: RequestId -> ProcessResult Aeson.Value -> IO MCPEventStream
    resultStream req_id = \case
        ProcessServerError err ->
            return $ EventYield (errorMessage req_id iNTERNAL_ERROR err) EventStop
        ProcessRPCError code msg ->
            return $ EventYield (errorMessage req_id code msg) EventStop
        ProcessSuccess response ->
            return $
                flip EventYield EventStop $
                    ResponseMessage $
                        JSONRPCResponse rPC_VERSION req_id (recurReplaceMeta $ toJSON response)
        ProcessClientInput ci_mthd ci_params ci_cont -> do
            mvar <- newEmptyMVar
            r_id <- modifyMVar state_var $ \cur_st -> do
                let pr_id = mcp_pending_responses_next cur_st
                let pending = mcp_pending_responses cur_st
                return
                    ( cur_st
                        { mcp_pending_responses = IM.insert pr_id mvar pending
                        , mcp_pending_responses_next = pr_id + 1
                        }
                    , pr_id
                    )
            let server_req_id = RequestId $ Aeson.Number $ fromIntegral r_id
                msg = RequestMessage $ JSONRPCRequest rPC_VERSION server_req_id ci_mthd ci_params
            return $
                EventYield msg $
                    EventAwait $ do
                        ci_resp <- takeMVar mvar
                        result <-
                            modifyMVar state_var $
                                runWithCurrentUser $
                                    runExceptT $
                                        ci_cont ci_resp
                        case result of
                            Left err -> resultStream req_id (ProcessServerError err)
                            Right response -> resultStream req_id response

    request_context :: RequestContext
    request_context = httpRequestContext mcp_http_headers

    runWithCurrentUser :: StateT MCPServerState IO a -> MCPServerState -> IO (MCPServerState, a)
    runWithCurrentUser action cur_st = do
        let cur_st_with_user = cur_st{mcp_current_user = mb_user}
        (result, final_st) <- runStateT (withRequestContext request_context action) cur_st_with_user
        pure (final_st{mcp_current_user = Nothing}, result)

{- | The t'RequestContext' of a request to an HTTP transport, from its
headers: all of them in 'request_http_headers', and the value of the
@MCP-Protocol-Version@ header (when present and valid UTF-8, as sent) in
'request_protocol_version'.  Every request belongs to the 'LegacyEra'; the
client capabilities are not known, as the HTTP transports have no sessions.
-}
httpRequestContext :: RequestHeaders -> RequestContext
httpRequestContext hdrs =
    legacyRequestContext
        { request_protocol_version =
            lookup "MCP-Protocol-Version" hdrs >>= either (const Nothing) Just . decodeUtf8'
        , request_http_headers = Just hdrs
        }

-- ---------------------------------------------------------------------------
-- Response helpers
-- ---------------------------------------------------------------------------

errorMessage :: RequestId -> Int -> Text -> JSONRPCMessage
errorMessage req_id code msg =
    ErrorMessage $ JSONRPCError rPC_VERSION req_id $ JSONRPCErrorInfo code msg Nothing

emptyResponse :: Status -> ResponseHeaders -> MCPHTTPResponse
emptyResponse status hdrs = MCPHTTPResponse status hdrs MCPHTTPBodyEmpty

-- | @202 Accepted@, no body: a notification or response was accepted.
accepted :: MCPHTTPResponse
accepted = emptyResponse status202 []

-- | @405 Method Not Allowed@: only @POST@ is served.
methodNotAllowed :: MCPHTTPResponse
methodNotAllowed = emptyResponse status405 [("Allow", "POST")]

{- | @400 Bad Request@ with a JSON-RPC error body.  The error carries the
request's id when it is known, otherwise @null@.
-}
badRequest :: Int -> Text -> Maybe RequestId -> MCPHTTPResponse
badRequest code msg mb_id =
    MCPHTTPResponse
        { mcp_http_status = status400
        , mcp_http_response_headers = [(hContentType, "application/json")]
        , mcp_http_response_body =
            MCPHTTPBodyBytes $
                encode $
                    JSONRPCError rPC_VERSION (fromMaybe (RequestId Aeson.Null) mb_id) $
                        JSONRPCErrorInfo code msg Nothing
        }

import common, internal, std/asyncdispatch, std/asyncnet, std/base64,
  std/httpclient, std/nativesockets, std/random, std/strutils, std/sysrand,
  std/tables, std/times, std/uri, ws, zippy

when defined(emscripten):
  {.error: "windy/http is not supported on emscripten".}

when defined(ssl):
  import std/net, std/openssl

  # asyncnet verifies a certificate's chain but never whose certificate it
  # is, so any trusted certificate would pass for any host. This verify
  # callback also requires the peer's certificate to name the host asked for.
  proc X509_STORE_CTX_get_error_depth(store: pointer): cint
    {.cdecl, dynlib: DLLUtilName, importc.}
  proc X509_STORE_CTX_get_current_cert(store: pointer): PX509
    {.cdecl, dynlib: DLLUtilName, importc.}
  proc X509_STORE_CTX_get_ex_data(store: pointer, index: cint): pointer
    {.cdecl, dynlib: DLLUtilName, importc.}
  proc X509_STORE_CTX_set_error(store: pointer, error: cint)
    {.cdecl, dynlib: DLLUtilName, importc.}
  proc SSL_get_ex_data_X509_STORE_CTX_idx(): cint
    {.cdecl, dynlib: DLLSSLName, importc.}

  proc verifyHost(preverified: int, store: pointer): int {.cdecl.} =
    ## Runs for each certificate of the chain, the peer's own last.
    if preverified != 1 or X509_STORE_CTX_get_error_depth(store) != 0:
      return preverified
    let
      ssl = cast[SslPtr](X509_STORE_CTX_get_ex_data(
        store, SSL_get_ex_data_X509_STORE_CTX_idx()
      ))
      host = SSL_get_servername(ssl)
    if host.isNil:
      # Connections to an address send no name to compare with.
      return 1
    const
      alwaysCheckSubject = 0x1.cuint
      hostnameMismatch = 62.cint
    if X509_check_host(
      X509_STORE_CTX_get_current_cert(store),
      host,
      host.len.cint,
      alwaysCheckSubject,
      nil
    ) == 1:
      return 1
    X509_STORE_CTX_set_error(store, hostnameMismatch)
    return 0

  var hostVerifyingContext: SslContext

  proc tlsContext(): SslContext =
    ## The context of every TLS connection made here.
    if hostVerifyingContext == nil:
      hostVerifyingContext = newContext(verifyMode = CVerifyPeer)
      SSL_CTX_set_verify(
        hostVerifyingContext.context, SSL_VERIFY_PEER, verifyHost
      )
    hostVerifyingContext

  proc requireVerified(socket: AsyncSocket, host: string) =
    ## asyncnet returns from a failed handshake without raising, so ask.
    let certificate = socket.sslHandle.SSL_get_peer_certificate()
    if certificate.isNil:
      raise newException(SslError, "No verified TLS connection to " & host)
    X509_free(certificate)
    if socket.sslHandle.SSL_get_verify_result() != 0:
      raise newException(
        SslError,
        "The TLS certificate is not a trusted one for " & host
      )

type
  HttpRequestState = ref object
    url, verb: string
    headers: seq[HttpHeader]
    requestBody: string
    deadline: float64
    canceled: bool

    onError: HttpErrorCallback
    onResponse: HttpResponseCallback
    onUploadProgress: HttpProgressCallback
    onDownloadProgress: HttpProgressCallback

    client: AsyncHttpClient

  WebSocketState = ref object
    url: string
    protocols: seq[string]
    headers: seq[HttpHeader]
    deadline: float64
    noDelay: bool
    closed: bool

    onError: HttpErrorCallback
    onOpen, onClose: common.Callback
    onMessage: WebSocketMessageCallback

    webSocket: WebSocket

let httpDispatcher = newDispatcher()

var
  httpRequests: Table[HttpRequestHandle, HttpRequestState]
  webSockets: Table[WebSocketHandle, WebSocketState]

template usingHttpDispatcher(body: untyped) =
  let prevDispatcher = getGlobalDispatcher()
  setGlobalDispatcher(httpDispatcher)
  try:
    body
  finally:
    setGlobalDispatcher(prevDispatcher)

proc newHttpRequestHandle(): HttpRequestHandle =
  let state = HttpRequestState()

  while true:
    result = windyRand.rand(int.high).HttpRequestHandle
    if result notin httpRequests and result.WebSocketHandle notin webSockets:
      httpRequests[result] = state
      break

proc newWebSocketHandle(): WebSocketHandle =
  let state = WebSocketState()

  while true:
    result = windyRand.rand(int.high).WebSocketHandle
    if result.HttpRequestHandle notin httpRequests and result notin webSockets:
      webSockets[result] = state
      break

proc cancel*(handle: HttpRequestHandle) {.raises: [].} =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.canceled = true
  try:
    state.client.close()
  except:
    discard

proc close*(handle: WebSocketHandle) {.raises: [].} =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.closed = true
  if state.webSocket != nil:
    try:
      state.webSocket.hangup()
    except:
      discard

proc httpRequestTasklet(handle: HttpRequestHandle) {.async.} =
  await sleepAsync(0) # Sleep until next poll

  let state = httpRequests.getOrDefault(handle, nil)
  if state.canceled:
    return

  when defined(ssl):
    state.client = newAsyncHttpClient(sslContext = tlsContext())
  else:
    state.client = newAsyncHttpClient()

  let onProgressChanged = proc(total, progress, speed: BiggestInt) {.async.} =
    if not state.canceled and state.onDownloadProgress != nil:
      let total = if total == 0: -1 else: total.int
      try:
        state.onDownloadProgress(progress.int, total.int)
      except:
        handle.cancel()
        httpRequests.del(handle)
        if state.onError != nil:
          state.onError(getCurrentExceptionMsg())

  state.client.onProgressChanged =
    cast[ProgressChangedProc[Future[void]]](onProgressChanged)

  let headers = newHttpHeaders()
  for header in state.headers:
    headers[header.key] = header.value

  let httpResponse = HttpResponse()

  try:
    let verb =
      case state.verb.toUpperAscii():
      of "GET": HttpGet
      of "POST": HttpPost
      of "PUT": HttpPut
      of "PATCH": HttpPatch
      of "DELETE": HttpDelete
      else:
        raise newException(ValueError, "Invalid verb: " & state.verb)
    let response = await state.client.request(
      state.url,
      verb,
      state.requestBody,
      headers
    )

    if state.canceled:
      handle.cancel()
    else:
      httpResponse.code = response.code.int
      httpResponse.body = await response.body

      for key, value in response.headers:
        httpResponse.headers[key] = value

      if httpResponse.headers["content-encoding"].toLowerAscii() == "gzip":
        httpResponse.body = uncompress(httpResponse.body, dfGzip)

      if not state.canceled and state.onDownloadProgress != nil:
        state.onDownloadProgress(httpResponse.body.len, httpResponse.body.len)
      if not state.canceled and state.onResponse != nil:
        state.onResponse(httpResponse)

    # Handle is always removed after all callbacks (but before onError)
    httpRequests.del(handle)
  except:
    httpRequests.del(handle)
    if not state.canceled and state.onError != nil:
      state.onError(getCurrentExceptionMsg())

proc upgrade(state: WebSocketState): Future[WebSocket] {.async.} =
  ## Opens the connection and performs the WebSocket handshake, with the
  ## subprotocols offered and the request headers the caller asked for.
  let
    url = parseUri(state.url)
    secure = url.scheme == "wss"
  if url.scheme notin ["ws", "wss"]:
    raise newException(
      WebSocketError,
      "Scheme " & url.scheme & " not supported yet"
    )
  for header in state.headers:
    # A line break in a header would begin another one.
    if (header.key & header.value).contains({'\r', '\n'}):
      raise newException(ValueError, "A WebSocket header holds a line break")

  let
    port =
      if url.port.len > 0: parseInt(url.port)
      elif secure: 443
      else: 80
    socket = newAsyncSocket()
  try:
    if secure:
      when defined(ssl):
        tlsContext().wrapSocket(socket)
      else:
        raise newException(
          WebSocketError,
          "SSL support is not available. Compile with -d:ssl for wss://"
        )
    await socket.connect(url.hostname, Port(port))
    when defined(ssl):
      if secure:
        socket.requireVerified(url.hostname)

    var request =
      "GET " & (if url.path.len > 0: url.path else: "/") &
      (if url.query.len > 0: "?" & url.query else: "") & " HTTP/1.1\r\n" &
      "Host: " & url.hostname &
      (if url.port.len > 0: ":" & url.port else: "") & "\r\n" &
      "Upgrade: websocket\r\n" &
      "Connection: Upgrade\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "Sec-WebSocket-Key: " & base64.encode(urandom(16)) & "\r\n"
    if state.protocols.len > 0:
      request.add(
        "Sec-WebSocket-Protocol: " & state.protocols.join(", ") & "\r\n"
      )
    for header in state.headers:
      request.add(header.key & ": " & header.value & "\r\n")
    await socket.send(request & "\r\n")

    let status = (await socket.recvLine()).splitWhitespace()
    if status.len < 2 or not status[0].startsWith("HTTP/"):
      raise newException(
        WebSocketFailedUpgradeError,
        "Failed to Upgrade (Possibly Connected to non-WebSocket url)"
      )
    var upgraded, protocol: string
    while true:
      let line = await socket.recvLine()
      if line.len == 0:
        raise newException(WebSocketFailedUpgradeError, "Failed to Upgrade")
      if line == "\r\n":
        break
      let parts = line.split(':', 1)
      if parts.len == 2:
        case parts[0].strip().toLowerAscii()
        of "upgrade": upgraded = parts[1].strip()
        of "sec-websocket-protocol": protocol = parts[1].strip()
        else: discard
    if status[1] != "101" or upgraded.toLowerAscii() != "websocket":
      raise newException(
        WebSocketFailedUpgradeError,
        "Failed to Upgrade (HTTP " & status[1] & ")"
      )
    if state.protocols.len > 0 and protocol notin state.protocols:
      raise newException(
        WebSocketProtocolMismatchError,
        "Protocol mismatch (expected: " & $state.protocols &
          ", got: " & protocol & ")"
      )

    return WebSocket(
      tcpSocket: socket,
      masked: true,
      readyState: Open,
      protocol: protocol
    )
  except:
    socket.close()
    raise

proc webSocketTasklet(handle: WebSocketHandle) {.async.} =
  await sleepAsync(0) # Sleep until next poll

  let state = webSockets.getOrDefault(handle, nil)
  if state.closed:
    return

  var onOpenCalled: bool
  try:
    state.webSocket = await state.upgrade()
    if state.noDelay and state.webSocket != nil:
      state.webSocket.tcpSocket.setSockOpt(
        OptNoDelay,
        true,
        level = IPPROTO_TCP.cint
      )
    if state.closed:
      state.webSocket.hangup()
    else:
      onOpenCalled = true
      if state.onOpen != nil:
        state.onOpen()
      while not state.closed:
        let (opcode, data) = await state.webSocket.receivePacket()
        case opcode:
        of Text:
          if state.onMessage != nil:
            state.onMessage(data, Utf8Message)
        of Binary:
          if state.onMessage != nil:
            state.onMessage(data, BinaryMessage)
        of Ping:
          await state.webSocket.send(data, Pong)
        of Pong:
          discard
        of Cont:
          discard
        of Close:
          state.webSocket.hangup()
          break
  except:
    webSockets.del(handle)
    if not state.closed and state.onError != nil:
      state.onError(getCurrentExceptionMsg())

  webSockets.del(handle)

  if state.webSocket != nil and state.webSocket.readyState != Closed:
    try:
        state.webSocket.hangup()
    except:
      discard

  if onOpenCalled and state.onClose != nil:
    state.onClose()

proc webSocketSendTasklet(
  handle: WebSocketHandle,
  msg: string,
  kind: WebSocketMessageKind
) {.async.} =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil or state.closed or state.webSocket == nil:
    return

  let opcode =
    case kind
    of Utf8Message:
      Opcode.Text
    of BinaryMessage:
      Opcode.Binary
  await state.webSocket.send(msg, opcode)

proc startTasklet(handle: HttpRequestHandle) =
  try:
    usingHttpDispatcher:
      asyncCheck handle.httpRequestTasklet()
  except:
    quit("Failed to start HTTP request tasklet")

proc startTasklet(handle: WebSocketHandle) =
  try:
    usingHttpDispatcher:
      asyncCheck handle.webSocketTasklet()
  except:
    quit("Failed to start WebSocket tasklet")

proc pollHttp*() =
  usingHttpDispatcher:
    if hasPendingOperations():
      poll(0)

  let now = epochTime()

  for handle, state in httpRequests:
    if state.deadline > 0 and state.deadline <= now:
      let msg = "Deadline of " & $state.deadline & " exceeded, time is " & $now
      handle.cancel()
      if state.onError != nil:
        state.onError(msg)

  for handle, state in webSockets:
    if state.deadline > 0 and state.deadline <= now and state.webSocket == nil:
      let msg = "Deadline of " & $state.deadline & " exceeded, time is " & $now
      handle.close()
      if state.onError != nil:
        state.onError(msg)

proc httpWaitTimeout*(timeoutMs: int): int =
  ## Keeps asynchronous network progress responsive during native event waits.
  result = clamp(timeoutMs, 0, int32.high.int)
  usingHttpDispatcher:
    if hasPendingOperations():
      result = min(result, 10)

proc startHttpRequest*(
  url: string,
  verb = "GET",
  headers = newSeq[HttpHeader](),
  body = "",
  deadline = defaultHttpDeadline
): HttpRequestHandle {.raises: [].} =
  result = newHttpRequestHandle()

  var headers = headers
  headers.addDefaultHeaders()

  let state = httpRequests.getOrDefault(result, nil)
  state.url = url
  state.verb = verb
  state.headers = headers
  state.requestBody = body
  state.deadline = deadline

  result.startTasklet()

proc deadline*(handle: HttpRequestHandle): float64 =
    let state = httpRequests.getOrDefault(handle, nil)
    if state == nil:
      return
    state.deadline

proc `deadline=`*(handle: HttpRequestHandle, deadline: float64) =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.deadline = deadline

proc `onError=`*(
  handle: HttpRequestHandle,
  callback: HttpErrorCallback
) =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onError = callback

proc `onResponse=`*(
  handle: HttpRequestHandle,
  callback: HttpResponseCallback
) =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onResponse = callback

proc `onUploadProgress=`*(
  handle: HttpRequestHandle,
  callback: HttpProgressCallback
) =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onUploadProgress = callback

proc `onDownloadProgress=`*(
  handle: HttpRequestHandle,
  callback: HttpProgressCallback
) =
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onDownloadProgress = callback

proc openWebSocket*(
  url: string,
  deadline = defaultHttpDeadline,
  noDelay = false,
  protocols = newSeq[string](),
  headers = newSeq[HttpHeader]()
): WebSocketHandle {.raises: [].} =
  ## Opens a WebSocket. `protocols` are the subprotocols offered, of which
  ## the server must accept one. `headers` are sent with the opening request.
  result = newWebSocketHandle()

  let state = webSockets.getOrDefault(result, nil)
  state.url = url
  state.protocols = protocols
  state.headers = headers
  state.deadline = deadline
  state.noDelay = noDelay

  result.startTasklet()

proc `onError=`*(
  handle: WebSocketHandle,
  callback: HttpErrorCallback
) =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onError = callback

proc `onOpen=`*(
  handle: WebSocketHandle,
  callback: common.Callback
) =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onOpen = callback

proc `onMessage=`*(
  handle: WebSocketHandle,
  callback: WebSocketMessageCallback
) =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onMessage = callback

proc `onClose=`*(
  handle: WebSocketHandle,
  callback: common.Callback
) =
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onClose = callback

proc send*(
  handle: WebSocketHandle,
  msg: string,
  kind = Utf8Message
) {.raises: [].} =
  try:
    usingHttpDispatcher:
      asyncCheck handle.webSocketSendTasklet(msg, kind)
  except:
    discard

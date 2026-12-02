import std/[strutils, tables], ../../common, ../../internal

{.compile("networking.m", "-fobjc-arc").}
{.passL: "-framework Foundation".}

type IosWebSocketState = ref object
  opened, closing: bool
  onOpen, onClose: Callback
  onMessage: WebSocketMessageCallback
  onError: HttpErrorCallback

var webSockets: Table[WebSocketHandle, IosWebSocketState]

proc windyIosWebSocketStart(
  handle: int, url, protocols: cstring, deadline: float64
): cstring {.importc, cdecl, raises: [].}
proc windyIosWebSocketDeferError(
  handle: int, message: cstring
) {.importc, cdecl, raises: [].}
proc windyIosWebSocketSend(
  handle: int, data: pointer, length: csize_t, binary: cint
) {.importc, cdecl, raises: [].}
proc windyIosWebSocketClose(handle: int) {.importc, cdecl, raises: [].}

template handleWebSocketCallback(body: untyped) =
  ## Contains exceptions at the Foundation callback boundary.
  try:
    body
  except Exception as error:
    stderr.writeLine("Windy iOS WebSocket: " & error.msg)

proc windyIosWebSocketOpened(rawHandle: int) {.exportc, cdecl.} =
  let state = webSockets.getOrDefault(rawHandle.WebSocketHandle)
  if state != nil and not state.closing:
    state.opened = true
    handleWebSocketCallback:
      if state.onOpen != nil:
        state.onOpen()

proc windyIosWebSocketMessage(
  rawHandle: int, data: pointer, length: csize_t, binary: cint
) {.exportc, cdecl.} =
  let state = webSockets.getOrDefault(rawHandle.WebSocketHandle)
  if state != nil and not state.closing and state.onMessage != nil:
    var message = newString(length.int)
    if length > 0:
      copyMem(addr message[0], data, length.int)
    let kind = if binary != 0: BinaryMessage else: Utf8Message
    handleWebSocketCallback:
      state.onMessage(message, kind)

proc windyIosWebSocketEnded(
  rawHandle: int, message: cstring
) {.exportc, cdecl.} =
  let
    handle = rawHandle.WebSocketHandle
    state = webSockets.getOrDefault(handle)
  if state == nil:
    return
  webSockets.del(handle)
  handleWebSocketCallback:
    if message != nil and not state.closing and state.onError != nil:
      state.onError($message)
  handleWebSocketCallback:
    if state.opened and state.onClose != nil:
      state.onClose()

proc openWebSocket*(
  url: string,
  deadline = defaultHttpDeadline,
  noDelay = false,
  protocols: openArray[string] = []
): WebSocketHandle {.raises: [].} =
  ## Opens an iOS WebSocket with an optional ordered list of subprotocols.
  ## Use the main thread. URLSession does not expose TCP_NODELAY.
  while true:
    result = windyRand.next().WebSocketHandle
    if result notin webSockets:
      webSockets[result] = IosWebSocketState()
      break

  let protocolError = validateWebSocketProtocols(protocols)
  if protocolError.len > 0:
    windyIosWebSocketDeferError(result.int, protocolError.cstring)
  elif '\0' in url:
    windyIosWebSocketDeferError(result.int, "Invalid WebSocket URL")
  else:
    let error = windyIosWebSocketStart(
      result.int, url.cstring, protocols.join(",").cstring, deadline
    )
    if error != nil:
      windyIosWebSocketDeferError(result.int, error)

proc close*(handle: WebSocketHandle) {.raises: [].} =
  let state = webSockets.getOrDefault(handle)
  if state != nil and not state.closing:
    state.closing = true
    windyIosWebSocketClose(handle.int)

proc send*(
  handle: WebSocketHandle, msg: string, kind = Utf8Message
) {.raises: [].} =
  let state = webSockets.getOrDefault(handle)
  if state != nil and state.opened and not state.closing:
    windyIosWebSocketSend(
      handle.int, msg.cstring, msg.len.csize_t, cint(kind == BinaryMessage)
    )

proc `onOpen=`*(handle: WebSocketHandle, callback: Callback) =
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onOpen = callback

proc `onClose=`*(handle: WebSocketHandle, callback: Callback) =
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onClose = callback

proc `onMessage=`*(handle: WebSocketHandle, callback: WebSocketMessageCallback) =
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onMessage = callback

proc `onError=`*(handle: WebSocketHandle, callback: HttpErrorCallback) =
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onError = callback

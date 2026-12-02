import
  std/[strutils, tables],
  ../../common, ../../internal, ../apple/blocks,
  networkdefs, protocols

type
  IosWebSocketState = ref object
    task: NSURLSessionWebSocketTask
    deadline: NSTimer
    protocols: seq[string]
    startError: string
    opened, closing: bool
    onOpen, onClose: Callback
    onMessage: WebSocketMessageCallback
    onError: HttpErrorCallback

  SocketCapture = object
    handle: WebSocketHandle
    task: NSURLSessionWebSocketTask

  SocketCompletion = object
    capture: SocketCapture
    message: NSURLSessionWebSocketMessage
    error: NSError

var
  webSockets: Table[WebSocketHandle, IosWebSocketState]
  taskHandles: Table[int, WebSocketHandle]
  session: NSURLSession
  delegate: ID

template handleWebSocketCallback(body: untyped) =
  ## Contains exceptions at the Foundation callback boundary.
  try:
    body
  except Exception as error:
    try:
      stderr.writeLine("Windy iOS WebSocket: " & error.msg)
    except IOError:
      discard

proc clearDeadline(state: IosWebSocketState) {.raises: [].} =
  ## Invalidates and releases the socket's handshake timer.
  state.deadline.invalidate()
  state.deadline.release()
  state.deadline = NSTimer(0)

proc detach(
  state: IosWebSocketState
): NSURLSessionWebSocketTask {.raises: [].} =
  ## Clears the timer and transfers ownership of the native task.
  state.clearDeadline()
  result = state.task
  if result.int != 0:
    taskHandles.del(result.int)
    state.task = NSURLSessionWebSocketTask(0)

proc finishSocket(handle: WebSocketHandle, message = "") {.raises: [].} =
  ## Closes the native task and delivers the terminal callbacks at most once.
  let state = webSockets.getOrDefault(handle)
  if state == nil:
    return
  webSockets.del(handle)

  let task = state.detach()
  if message.len > 0:
    task.cancel()
  task.release()

  handleWebSocketCallback:
    if message.len > 0 and not state.closing and state.onError != nil:
      state.onError(message)
  handleWebSocketCallback:
    if state.opened and state.onClose != nil:
      state.onClose()

proc finishDeferred(context: pointer) {.cdecl.} =
  ## Delivers deferred completion after the caller can install callbacks.
  let
    handle = cast[int](context).WebSocketHandle
    state = webSockets.getOrDefault(handle)
  if state != nil:
    handle.finishSocket(state.startError)

proc receiveMessage(handle: WebSocketHandle) {.raises: [].}
  ## Begins the next native read for an open socket.

proc deliverReceive(context: pointer) {.cdecl.} =
  ## Processes the received message and arranges another read on the main queue.
  let
    completion = cast[ptr SocketCompletion](context)
    capture = completion.capture
    state = webSockets.getOrDefault(capture.handle)
  defer:
    completion.message.release()
    completion.error.release()
    deallocShared(completion)

  if state == nil or state.closing or state.task.int != capture.task.int:
    return
  if completion.error.int != 0:
    if state.task.closeCode() == NSURLSessionWebSocketCloseCodeInvalid:
      capture.handle.finishSocket($completion.error)
    else:
      capture.handle.finishSocket()
    return

  handleWebSocketCallback:
    if state.onMessage != nil:
      let
        native = completion.message
        binary = native.`type`() == NSURLSessionWebSocketMessageTypeData
        data =
          if binary:
            native.data()
          else:
            native.string().dataUsingEncoding(NSUTF8StringEncoding)
        kind = if binary: BinaryMessage else: Utf8Message
      var message = newString(data.length().int)
      if message.len > 0:
        copyMem(message[0].addr, data.bytes(), message.len)
      state.onMessage(message, kind)
  capture.handle.receiveMessage()

proc receiveCompleted(
  callback: ptr ObjcBlock[SocketCapture],
  message: NSURLSessionWebSocketMessage,
  error: NSError
) {.cdecl.} =
  ## Retains native objects until the main queue can process the read.
  let completion = createShared(SocketCompletion)
  completion[] = SocketCompletion(
    capture: callback.capture,
    message: message.retain(),
    error: error.retain()
  )
  dispatchAsyncMain(completion, deliverReceive)

proc receiveMessage(handle: WebSocketHandle) {.raises: [].} =
  let state = webSockets.getOrDefault(handle)
  if state != nil and not state.closing:
    let capture = SocketCapture(handle: handle, task: state.task)
    var callback: ObjcBlock[SocketCapture]
    callback.initBlock(cast[pointer](receiveCompleted), capture)
    state.task.receiveMessageWithCompletionHandler(callback.addr)

proc deliverSendError(context: pointer) {.cdecl.} =
  ## Terminates an open socket if its send fails before a close frame arrives.
  let
    completion = cast[ptr SocketCompletion](context)
    capture = completion.capture
    state = webSockets.getOrDefault(capture.handle)
  defer:
    completion.error.release()
    deallocShared(completion)

  if state != nil and not state.closing and
    state.task.int == capture.task.int and
    state.task.closeCode() == NSURLSessionWebSocketCloseCodeInvalid:
      capture.handle.finishSocket($completion.error)

proc sendCompleted(
  callback: ptr ObjcBlock[SocketCapture], error: NSError
) {.cdecl.} =
  ## Forwards native send failures to the main queue.
  if error.int != 0:
    let completion = createShared(SocketCompletion)
    completion[] = SocketCompletion(
      capture: callback.capture,
      error: error.retain()
    )
    dispatchAsyncMain(completion, deliverSendError)

proc didOpen(
  self: ID, command: SEL, nativeSession: NSURLSession,
  task: NSURLSessionWebSocketTask, protocol: NSString
) {.cdecl.} =
  ## Validates the selected subprotocol before notifying the client.
  let
    handle = taskHandles.getOrDefault(task.int)
    state = webSockets.getOrDefault(handle)
  if state == nil or state.task.int != task.int or state.closing:
    return
  if state.protocols.len > 0 and $protocol notin state.protocols:
    handle.finishSocket(
      "Server did not select an offered WebSocket subprotocol"
    )
    return

  state.clearDeadline()
  state.opened = true
  handleWebSocketCallback:
    if state.onOpen != nil:
      state.onOpen()
  handle.receiveMessage()

proc didComplete(
  self: ID, command: SEL, nativeSession: NSURLSession,
  task: NSURLSessionWebSocketTask, error: NSError
) {.cdecl.} =
  ## Handles handshake failures, leaving opened sockets to their read callbacks.
  let
    handle = taskHandles.getOrDefault(task.int)
    state = webSockets.getOrDefault(handle)
  if state != nil and state.task.int == task.int and not state.opened:
    let message =
      if error.int == 0: "WebSocket handshake failed"
      else: $error
    handle.finishSocket(message)

proc deadlineExpired(self: ID, command: SEL, timer: NSTimer) {.cdecl.} =
  ## Fails a pending handshake only while its timer is still current.
  let
    handle = timer.userInfo().NSNumber.integerValue().WebSocketHandle
    state = webSockets.getOrDefault(handle)
  if state != nil and state.deadline.int == timer.int:
    handle.finishSocket("WebSocket connection deadline exceeded")

proc startSession(): bool {.raises: [].} =
  ## Registers the Foundation delegate and retains the shared ephemeral session.
  if session.int != 0:
    return true

  let cls = objc_allocateClassPair(
    NSObject.getClass(), "WindyIosWebSocketDelegate"
  )
  if cls.int == 0:
    return false

  let protocol = iosProtocol("NSURLSessionWebSocketDelegate")
  if protocol.int != 0:
    discard class_addProtocol(cls, protocol)
  discard class_addMethod(
    cls, s"URLSession:webSocketTask:didOpenWithProtocol:",
    cast[IMP](didOpen), "v@:@@@"
  )
  discard class_addMethod(
    cls, s"URLSession:task:didCompleteWithError:",
    cast[IMP](didComplete), "v@:@@@"
  )
  discard class_addMethod(
    cls, s"windyDeadlineExpired:", cast[IMP](deadlineExpired), "v@:@"
  )
  objc_registerClassPair(cls)

  delegate = cls.new()
  session = NSURLSession.sessionWithConfiguration(
    NSURLSessionConfiguration.ephemeralSessionConfiguration(),
    delegate,
    NSOperationQueue.mainQueue()
  ).retain()
  session.int != 0

proc startTask(
  handle: WebSocketHandle,
  state: IosWebSocketState,
  url: string,
  protocols: openArray[string],
  deadline: float64
): string {.raises: [].} =
  ## Validates the URL and starts a Foundation WebSocket task.
  if NSURLSessionWebSocketTask.getClass().int == 0:
    return "WebSockets require iOS 13 or later"

  let address = NSURL.URLWithString(@url)
  if ($address.host()).len == 0 or ($address.scheme()).toLowerAscii() notin
    ["ws", "wss"]:
      return "Invalid WebSocket URL"
  if not startSession():
    return "Unable to start the iOS WebSocket session"

  if protocols.len == 0:
    state.task = session.webSocketTaskWithURL(address).retain()
  else:
    let offer = NSMutableArray.arrayWithCapacity(protocols.len.uint)
    for protocol in protocols:
      offer.addObject((@protocol).ID)
    state.protocols = @protocols
    state.task = session.webSocketTaskWithURL(address, offer.NSArray).retain()
  if state.task.int == 0:
    return "Unable to create the iOS WebSocket"

  taskHandles[state.task.int] = handle
  if deadline > 0 and deadline < Inf:
    state.deadline = NSTimer.alloc().initWithFireDate(
      NSDate.dateWithTimeIntervalSince1970(deadline),
      0.0,
      delegate,
      s"windyDeadlineExpired:",
      NSNumber.numberWithInteger(handle.int).ID,
      false
    )
    NSRunLoop.mainRunLoop().addTimer(state.deadline, NSRunLoopCommonModes)
  state.task.resume()

proc openWebSocket*(
  url: string,
  deadline = defaultHttpDeadline,
  noDelay = false,
  protocols: openArray[string] = []
): WebSocketHandle {.raises: [].} =
  ## Opens an iOS WebSocket with an optional ordered list of subprotocols.
  ## Use the main thread. URLSession does not expose TCP_NODELAY.
  let state = IosWebSocketState()
  while true:
    result = windyRand.next().WebSocketHandle
    if result notin webSockets:
      webSockets[result] = state
      break

  state.startError = validateWebSocketProtocols(protocols)
  if state.startError.len == 0:
    if '\0' in url:
      state.startError = "Invalid WebSocket URL"
    else:
      state.startError = startTask(result, state, url, protocols, deadline)
  if state.startError.len > 0:
    dispatchAsyncMain(cast[pointer](result.int), finishDeferred)

proc close*(handle: WebSocketHandle) {.raises: [].} =
  ## Cancels a pending handshake or closes an open WebSocket.
  let state = webSockets.getOrDefault(handle)
  if state != nil and not state.closing:
    state.closing = true
    let task = state.detach()
    if state.opened:
      task.cancelWithCloseCode(
        NSURLSessionWebSocketCloseCodeNormalClosure, NSData(0)
      )
    else:
      task.cancel()
    task.release()
    dispatchAsyncMain(cast[pointer](handle.int), finishDeferred)

proc send*(
  handle: WebSocketHandle, msg: string, kind = Utf8Message
) {.raises: [].} =
  ## Sends a message through the Foundation WebSocket task.
  let state = webSockets.getOrDefault(handle)
  if state == nil or state.closing or not state.opened:
    return

  let message =
    case kind
    of BinaryMessage:
      let data = NSData.dataWithBytes(msg.cstring, msg.len.csize_t)
      NSURLSessionWebSocketMessage.alloc().initWithData(data)
    of Utf8Message:
      let text = NSString.alloc().initWithBytes(
        msg.cstring, msg.len.csize_t, NSUTF8StringEncoding
      )
      if text.int == 0:
        return
      let value = NSURLSessionWebSocketMessage.alloc().initWithString(text)
      text.release()
      value

  let capture = SocketCapture(handle: handle, task: state.task)
  var callback: ObjcBlock[SocketCapture]
  callback.initBlock(cast[pointer](sendCompleted), capture)
  state.task.sendMessage(message, callback.addr)
  message.release()

proc `onOpen=`*(handle: WebSocketHandle, callback: Callback) =
  ## Sets the callback for a successful WebSocket handshake.
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onOpen = callback

proc `onClose=`*(handle: WebSocketHandle, callback: Callback) =
  ## Sets the callback for closure of an opened WebSocket.
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onClose = callback

proc `onMessage=`*(
  handle: WebSocketHandle, callback: WebSocketMessageCallback
) =
  ## Sets the callback for each message.
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onMessage = callback

proc `onError=`*(handle: WebSocketHandle, callback: HttpErrorCallback) =
  ## Sets the callback for connection and transport failures.
  let state = webSockets.getOrDefault(handle)
  if state != nil:
    state.onError = callback

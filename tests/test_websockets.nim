## A WebSocket opened with subprotocols and request headers sends both with
## its opening request, and exchanges messages afterwards as before.
import std/[asyncdispatch, asynchttpserver, monotimes, strutils, times]
import windy, ws

var
  offered, token, received, opened, serverHeard: string
  open: bool
  failure: string

proc untilClosed(socket: WebSocket) {.async.} =
  ## Leaves the closing to the client, as a server in the middle of a
  ## conversation would.
  try:
    while true:
      discard await socket.receiveStrPacket()
  except CatchableError:
    discard

proc answer(request: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    # The server splits a header's list at its commas.
    offered = request.headers.getOrDefault("Sec-WebSocket-Protocol")
      .toSeq.join(",")
    token = request.headers.getOrDefault("X-Test-Token")
    case request.url.path
    of "/chosen":
      # The client offers two; this server speaks the second.
      request.headers["Sec-WebSocket-Protocol"] = "chat.v2"
      let socket = await newWebSocket(request, "chat.v2")
      await socket.send("hello")
      serverHeard = await socket.receiveStrPacket()
      await socket.untilClosed()
    of "/none":
      # A server that ignores the offer and names no subprotocol.
      request.headers.del("Sec-WebSocket-Protocol")
      let socket = await newWebSocket(request)
      await socket.send("unwanted")
      await socket.untilClosed()
    else:
      await request.respond(Http404, "")

let server = newAsyncHttpServer()
server.listen(Port(0), "127.0.0.1")
let address = "ws://127.0.0.1:" & $server.getPort.int

proc accept() {.async.} =
  while true:
    await server.acceptRequest(answer)

asyncCheck accept()

proc settle(what: string, done: proc(): bool) =
  let deadline = getMonoTime() + initDuration(seconds = 10)
  while not done():
    doAssert getMonoTime() < deadline, "never happened: " & what
    if hasPendingOperations():
      poll(1)
    when defined(windows):
      pollEvents()
    else:
      pollHttp()

block subprotocolsAndHeaders:
  let socket = openWebSocket(
    address & "/chosen?room=1",
    protocols = @["chat.v1", "chat.v2"],
    headers = @[HttpHeader(key: "X-Test-Token", value: "s3cret")]
  )
  socket.onOpen = proc() = open = true
  socket.onError = proc(message: string) = failure = message
  socket.onMessage = proc(message: string, kind: WebSocketMessageKind) =
    received = message
    socket.send("bye")
  settle("the exchange", proc(): bool = serverHeard.len > 0 or failure.len > 0)
  doAssert failure.len == 0, failure
  doAssert open and received == "hello" and serverHeard == "bye"
  socket.close()
  doAssert token == "s3cret"
  doAssert offered == "chat.v1,chat.v2", offered

block plainSocketsAreUnchanged:
  offered = "unset"
  token = "unset"
  open = false
  failure = ""
  let socket = openWebSocket(address & "/none")
  socket.onOpen = proc() = open = true
  socket.onError = proc(message: string) = failure = message
  socket.onMessage = proc(message: string, kind: WebSocketMessageKind) =
    received = message
  received = ""
  settle("the plain exchange", proc(): bool = received.len > 0 or failure.len > 0)
  doAssert failure.len == 0, failure
  doAssert open and received == "unwanted" and offered == "" and token == ""
  socket.close()

when not defined(windows):
  # WinHTTP does not report the server's choice, so there it is not checked.
  block aServerThatAcceptsNoneIsRefused:
    open = false
    failure = ""
    received = ""
    let socket = openWebSocket(address & "/none", protocols = @["chat.v1"])
    socket.onOpen = proc() = open = true
    socket.onError = proc(message: string) = failure = message
    socket.onMessage = proc(message: string, kind: WebSocketMessageKind) =
      received = message
    settle("the refusal", proc(): bool = failure.len > 0 or open)
    doAssert not open and received == "", "an unoffered subprotocol was used"
    doAssert "Protocol mismatch" in failure, failure

  block headersCannotBeSplit:
    failure = ""
    token = "unset"
    let socket = openWebSocket(
      address & "/chosen",
      headers = @[HttpHeader(key: "X-Test-Token", value: "a\r\nX-Other: b")]
    )
    socket.onError = proc(message: string) = failure = message
    settle("the refusal", proc(): bool = failure.len > 0)
    doAssert "line break" in failure and token == "unset"

echo "WebSocket subprotocols and request headers: OK"

import
  std/[base64, locks, net, strutils],
  crunchy, mummy

const
  FixtureHost* = "127.0.0.1"
  ProtocolHeader = "Sec-WebSocket-Protocol"
  Protocols = @["windy.v1", "windy.v2"]
  WebSocketGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

type
  FixtureServer* = tuple[server: Server, port: Port]
  Route = enum
    Legacy = "/legacy"
    Selected = "/selected"
    Missing = "/missing"
    Wrong = "/wrong"

var
  lock: Lock
  visited: set[Route]
  unexpectedRequests: int
  closedSockets: int

initLock(lock)

proc resetFixture*() =
  ## Clears the results before starting another fixture run.
  withLock lock:
    visited = {}
    unexpectedRequests = 0
    closedSockets = 0

proc fixtureCloseCount*(): int =
  ## Returns how many connections the server has observed closing.
  withLock lock:
    result = closedSockets

proc fixturePort*(): Port =
  ## Finds an available loopback port for the next Mummy server.
  let probe = newSocket()
  defer:
    probe.close()
  probe.bindAddr(Port(0), FixtureHost)
  probe.getLocalAddr()[1]

proc fixtureFailures(): string {.gcsafe.} =
  ## Lists missing handshake cases and unexpected WebSocket requests.
  withLock lock:
    for route in Route:
      if route notin visited:
        result.add("No valid WebSocket request at " & $route & "\n")
    if unexpectedRequests > 0:
      result.add($unexpectedRequests & " unexpected WebSocket request(s)\n")

proc verifyFixture*() =
  ## Requires each expected handshake and rejects unexpected client requests.
  let failures = fixtureFailures()
  doAssert failures.len == 0, failures

proc reject(request: Request, message: string) {.gcsafe.} =
  ## Records a test failure and rejects the invalid upgrade.
  withLock lock:
    inc unexpectedRequests
  request.respond(400, body = message)

proc fixtureRequest*(request: Request): bool {.gcsafe.} =
  ## Handles fixture upgrades and leaves other paths to the caller.
  if request.path == "/verify":
    let failures = fixtureFailures()
    if failures.len == 0:
      request.respond(200, body = "WebSocket fixture ok")
    else:
      request.respond(500, body = failures)
    return true
  if cmpIgnoreCase(request.headers["Upgrade"], "websocket") != 0:
    return false

  let route =
    case request.path
    of $Legacy: Legacy
    of $Selected: Selected
    of $Missing: Missing
    of $Wrong: Wrong
    else:
      request.reject("Unexpected WebSocket request at " & request.path)
      return true

  let key = request.headers["Sec-WebSocket-Key"]
  if key.len == 0 or request.headers["Sec-WebSocket-Version"] != "13":
    request.reject("Invalid WebSocket handshake at " & request.path)
    return true

  var offered: seq[string]
  for (name, value) in request.headers:
    if cmpIgnoreCase(name, ProtocolHeader) == 0:
      for protocol in value.split(','):
        offered.add(protocol.strip())
  let expected = if route == Legacy: @[] else: Protocols
  if offered != expected:
    request.reject("Unexpected subprotocol offers at " & request.path)
    return true

  withLock lock:
    visited.incl(route)

  var headers: HttpHeaders
  headers["Connection"] = "Upgrade"
  headers["Upgrade"] = "websocket"
  headers["Sec-WebSocket-Accept"] = base64.encode(sha1(key & WebSocketGuid))
  case route
  of Selected:
    headers[ProtocolHeader] = Protocols[1]
  of Wrong:
    headers[ProtocolHeader] = "windy.other"
  else:
    discard
  request.respond(101, headers)
  true

proc fixtureWebSocket*(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  ## Sends a welcome message and echoes subsequent frames.
  case event
  of OpenEvent:
    websocket.send("windy-ready", mummy.TextMessage)
  of MessageEvent:
    websocket.send(message.data, message.kind)
  of CloseEvent:
    withLock lock:
      inc closedSockets
  else:
    discard

proc fixtureHttp(request: Request) {.gcsafe.} =
  ## Routes a standalone server request.
  if not fixtureRequest(request):
    request.respond(404)

proc newFixture*(): FixtureServer =
  ## Creates a loopback fixture for the native test or simulator runner.
  resetFixture()
  result.port = fixturePort()
  result.server = newServer(fixtureHttp, fixtureWebSocket, workerThreads = 1)

proc serveFixture*(fixture: FixtureServer) {.thread.} =
  ## Runs the fixture until the server is closed.
  fixture.server.serve(fixture.port, FixtureHost)

proc fixtureUrl*(fixture: FixtureServer): string =
  ## Returns the base WebSocket URL for the fixture.
  "ws://" & FixtureHost & ":" & $fixture.port

when isMainModule:
  let fixture = newFixture()
  var worker: Thread[FixtureServer]
  createThread(worker, serveFixture, fixture)
  fixture.server.waitUntilReady()
  echo fixture.fixtureUrl()
  stdout.flushFile()
  joinThread(worker)

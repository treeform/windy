import
  std/times,
  windy

when defined(emscripten):
  proc emscripten_run_script_string(script: cstring): cstring {.
    importc, header: "<emscripten.h>".}
  proc emscripten_run_script(script: cstring) {.
    importc, header: "<emscripten.h>".}
elif not defined(windows):
  import std/os

const
  Protocols = ["windy.v1", "windy.v2"]
  Welcome = "windy-ready"
  TestMessage = "windy\0ping"
  Timeout = 5.0

proc pollUntil*(done: proc(): bool, path: string) =
  ## Polls the active backend until the socket reports the expected event.
  let deadline = epochTime() + Timeout
  while not done():
    doAssert epochTime() < deadline, "Timed out waiting for " & path
    when defined(emscripten):
      pollEvents()
    elif defined(windows):
      waitEvents(1)
    else:
      pollHttp()
      sleep(1)

proc check(socket: WebSocketHandle, path: string, shouldOpen: bool) =
  ## Checks the handshake and exchanges a binary message on success.
  var
    opened, welcomed, echoed, closed: bool
    error: string

  defer:
    socket.close()

  socket.onOpen = proc() =
    opened = true

  socket.onMessage = proc(data: string, kind: WebSocketMessageKind) =
    if welcomed:
      doAssert kind == BinaryMessage and data == TestMessage, path
      echoed = true
      socket.close()
    else:
      doAssert kind == Utf8Message and data == Welcome, path
      welcomed = true
      socket.send(TestMessage, BinaryMessage)

  socket.onError = proc(reason: string) =
    error = reason

  socket.onClose = proc() =
    closed = true

  pollUntil(proc(): bool = echoed or closed or error.len > 0, path)
  if shouldOpen:
    doAssert error.len == 0, path & ": " & error
    doAssert opened, path & " did not open"
    doAssert welcomed and echoed, path & " did not echo the test message"
    when not defined(emscripten):
      pollUntil(proc(): bool = closed or error.len > 0, path & " close")
      doAssert closed and error.len == 0, path & ": " & error
  else:
    doAssert error.len > 0, path & " did not report a WebSocket error"
    doAssert not opened and not welcomed, path & " accepted an invalid handshake"

proc testProtocols*(base: string) =
  ## Exercises negotiated, legacy, invalid-response and invalid-offer cases.
  check(
    openWebSocket(base & "/selected", protocols = Protocols),
    "/selected",
    true
  )
  check(openWebSocket(base & "/legacy", noDelay = true), "/legacy", true)
  check(openWebSocket(base & "/legacy", protocols = []), "/legacy", true)
  check(
    openWebSocket(base & "/missing", protocols = Protocols),
    "/missing",
    false
  )
  check(openWebSocket(base & "/wrong", protocols = Protocols), "/wrong", false)
  check(
    openWebSocket(base & "/invalid-character", protocols = ["bad protocol"]),
    "/invalid-character",
    false
  )
  check(
    openWebSocket(base & "/invalid-duplicate", protocols = ["same", "same"]),
    "/invalid-duplicate",
    false
  )
  check(
    openWebSocket(base & "/invalid-nul", protocols = ["over\0looked"]),
    "/invalid-nul",
    false
  )

when defined(emscripten):
  testProtocols($emscripten_run_script_string("'ws://' + location.host"))
  echo "WebSocket protocols ok"
  emscripten_run_script("fetch('/websocket-test-passed')")

import
  std/times,
  windy

when defined(emscripten):
  proc emscripten_run_script_string(script: cstring): cstring {.
    importc, header: "<emscripten.h>".}
else:
  import std/os

const
  Protocols = ["windy.v1", "windy.v2"]
  Welcome = "windy-ready"
  Timeout = 5.0

proc check(socket: WebSocketHandle, path: string, shouldOpen: bool) =
  ## Checks the opening handshake and delivery of the first text message.
  var
    opened = false
    received = false
    message: string
    kind: WebSocketMessageKind
    error: string

  defer:
    socket.close()

  socket.onOpen = proc() =
    opened = true

  socket.onMessage = proc(data: string, messageKind: WebSocketMessageKind) =
    message = data
    kind = messageKind
    received = true

  socket.onError = proc(reason: string) =
    error = reason

  let deadline = epochTime() + Timeout
  while not received and error.len == 0:
    doAssert epochTime() < deadline, "Timed out waiting for " & path
    when defined(emscripten):
      pollEvents()
    elif defined(windows):
      waitEvents(1)
    else:
      pollHttp()
      sleep(1)

  if shouldOpen:
    doAssert error.len == 0, path & ": " & error
    doAssert opened, path & " did not open"
    doAssert received and message == Welcome and kind == Utf8Message,
      path & " did not deliver the welcome message"
  else:
    doAssert error.len > 0, path & " did not report a WebSocket error"
    doAssert not opened and not received, path & " accepted an invalid handshake"

proc testProtocols(base: string) =
  ## Exercises negotiated, legacy, invalid-response and invalid-offer cases.
  check(
    openWebSocket(base & "/selected", protocols = Protocols),
    "/selected",
    true
  )
  check(openWebSocket(base & "/legacy"), "/legacy", true)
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
else:
  testProtocols(paramStr(1))

echo "WebSocket protocols ok"

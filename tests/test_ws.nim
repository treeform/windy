import mummy, test_ws_protocols, ws_fixture

when not defined(windows) or defined(windyUseStdHttp):
  import windy
  from std/asyncdispatch import callSoon, poll

  proc testCloseFromCaller(base: string) =
    ## Closes a socket from application code while a read is pending.
    let socket = openWebSocket(base & "/legacy")
    var
      welcomed, appCallbackRan: bool
      closeCount: int
      error: string
    defer:
      socket.close()

    socket.onMessage = proc(data: string, kind: WebSocketMessageKind) =
      doAssert kind == Utf8Message and data == "windy-ready"
      welcomed = true
    socket.onClose = proc() =
      inc closeCount
    socket.onError = proc(reason: string) =
      error = reason

    pollUntil(proc(): bool = welcomed or error.len > 0, "WebSocket welcome")
    doAssert error.len == 0, error

    # The socket has a pending read, and the application has its own work.
    callSoon(proc() {.gcsafe.} = appCallbackRan = true)
    socket.close()
    socket.close()
    doAssert httpWaitTimeout(1000) == 0
    poll(0)
    doAssert appCallbackRan
    pollUntil(
      proc(): bool = (closeCount > 0 and fixtureCloseCount() > 0) or
        error.len > 0,
      "WebSocket close from application code"
    )
    doAssert error.len == 0, error
    doAssert closeCount == 1 and fixtureCloseCount() == 1

proc main() =
  ## Exercises Windy's native WebSocket API against a local Mummy server.
  let fixture = newFixture()
  var worker: Thread[FixtureServer]
  createThread(worker, serveFixture, fixture)
  defer:
    fixture.server.close()
    joinThread(worker)
  fixture.server.waitUntilReady()
  when not defined(windows) or defined(windyUseStdHttp):
    testCloseFromCaller(fixture.fixtureUrl())
  testProtocols(fixture.fixtureUrl())
  verifyFixture()
  echo "WebSocket protocols ok"

main()

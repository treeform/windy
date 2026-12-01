import
  std/os,
  windy

const
  Offers = @["windy.v1", "windy.v2"]
  BinaryPayload = "windy\0ping"
  Challenges: array[7, tuple[path: string, protocols: seq[string], valid: bool]] = [
    ("/legacy", @[], true),
    ("/selected", Offers, true),
    ("/missing", Offers, false),
    ("/wrong", Offers, false),
    ("/invalid-character", @["windy v1"], false),
    ("/invalid-duplicate", @["windy.v1", "windy.v1"], false),
    ("/invalid-nul", @["windy.v1\0x"], false)
  ]

proc pthread_main_np(): cint {.importc, header: "<pthread.h>".}
  ## Checks whether the caller is on the UIKit main thread.

proc checkMainThread() =
  ## Verifies that iOS delivers the WebSocket callback on the main thread.
  doAssert pthread_main_np() != 0, "WebSocket callback ran off the main thread"

proc testChallenge(baseUrl: string, index: int) =
  ## Runs one handshake and continues from the terminal callback.
  if index == Challenges.len:
    echo "WebSocket protocols ok"
    quit(0)

  let
    challenge = Challenges[index]
    url = baseUrl & challenge.path
    socket =
      if challenge.protocols.len == 0:
        openWebSocket(url)
      else:
        openWebSocket(url, protocols = challenge.protocols)
  var opened, greeted, echoed: bool

  socket.onOpen = proc() =
    checkMainThread()
    doAssert challenge.valid, "Unexpected open at " & challenge.path
    doAssert not opened, "Repeated open at " & challenge.path
    opened = true

  socket.onMessage = proc(message: string, kind: WebSocketMessageKind) =
    checkMainThread()
    doAssert opened, "Message before open at " & challenge.path
    if not greeted:
      doAssert kind == Utf8Message and message == "windy-ready"
      greeted = true
      socket.send(BinaryPayload, BinaryMessage)
    else:
      doAssert not echoed and kind == BinaryMessage and message == BinaryPayload
      echoed = true
      socket.close()

  socket.onError = proc(message: string) =
    checkMainThread()
    doAssert not challenge.valid, challenge.path & ": " & message
    doAssert not opened and message.len > 0
    testChallenge(baseUrl, index + 1)

  socket.onClose = proc() =
    checkMainThread()
    doAssert greeted and echoed, "Early close at " & challenge.path
    testChallenge(baseUrl, index + 1)

runApplication(proc() =
  doAssert paramCount() >= 1, "Expected the loopback WebSocket base URL"
  testChallenge(paramStr(1), 0)
)

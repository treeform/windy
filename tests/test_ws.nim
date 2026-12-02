import
  mummy,
  test_ws_protocols, ws_fixture

proc main() =
  ## Exercises Windy's native WebSocket API against a local Mummy server.
  let fixture = newFixture()
  var worker: Thread[FixtureServer]
  createThread(worker, serveFixture, fixture)
  defer:
    fixture.server.close()
    joinThread(worker)
  fixture.server.waitUntilReady()
  testProtocols(fixture.fixtureUrl())
  verifyFixture()
  echo "WebSocket protocols ok"

main()

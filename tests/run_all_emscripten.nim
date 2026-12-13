## Compiles all Emscripten examples, opens tabs, and serves assets over HTTP.

import
  std/[atomics, browsers, monotimes, os, osproc, strformat, strutils,
    tempfiles, times],
  mummy, mummy/routers,
  ws_fixture

when not declared(Thread):
  import std/threads

const Examples = [
  "basic",
  "basic_boxy",
  "basic_textured_quad",
  "basic_triangle",
  "callbacks",
  "clipboard",
  "content_scale",
  "cursor_position_test",
  "custom_cursor",
  "dragdrop",
  "fixedsize",
  "fullscreen",
  "icon",
  "mouse_inside",
  "opengl_version",
  "openurl",
  "property_changes",
  "screens",
  "scrollwheel",
  "system_cursors",
  "tray",
]

const
  ServerPortNumber = 8080
  ProtocolTest = "test_ws_protocols"
  FilesystemTest = "test_browser_filesystem"
  WheelTest = "test_browser_wheel"

var browserPassed: Atomic[bool]

proc guessContentType(path: string): string =
  ## Returns a basic content type for static files.
  let ext = splitFile(path).ext.toLowerAscii()
  case ext
  of ".html":
    "text/html; charset=utf-8"
  of ".js":
    "text/javascript; charset=utf-8"
  of ".wasm":
    "application/wasm"
  of ".data":
    "application/octet-stream"
  of ".css":
    "text/css; charset=utf-8"
  of ".json":
    "application/json; charset=utf-8"
  of ".png":
    "image/png"
  of ".jpg", ".jpeg":
    "image/jpeg"
  of ".svg":
    "image/svg+xml; charset=utf-8"
  else:
    "application/octet-stream"

proc isSafeRelativePath(relativePath: string): bool =
  ## Returns true when the relative path does not escape the root.
  if relativePath.len == 0:
    return true
  if relativePath.startsWith('/'):
    return false
  if '\0' in relativePath:
    return false
  for part in relativePath.split('/'):
    if part == "..":
      return false
  true

proc openTabs(urls: seq[string]) =
  ## Opens URLs in the default browser.
  for url in urls:
    openDefaultBrowser(url)

proc removeBrowserProfile(profile: string) =
  ## Retries cleanup while Chromium subprocesses finish writing the profile.
  let deadline = getMonoTime() + initDuration(seconds = 3)
  while true:
    try:
      removeDir(profile)
      return
    except OSError:
      if getMonoTime() >= deadline:
        raise
      sleep(50)

proc runBrowserTest(url, executable, testName: string) =
  ## Starts Chromium and waits for the page to report a successful test.
  let profile = createTempDir("windy-browser-", "")
  defer:
    removeBrowserProfile(profile)

  var args = @["--headless", "--disable-gpu", "--log-level=3", "--no-first-run",
    "--disable-background-networking", "--user-data-dir=" & profile]
  if testName == WheelTest:
    # Window creation requires WebGL even though this input test never draws.
    args.add(["--enable-unsafe-swiftshader", "--force-device-scale-factor=2"])
  args.add(url)
  let browser = startProcess(
    executable, args = args,
    options = {poParentStreams}
  )
  defer:
    if browser.running():
      browser.terminate()
      discard browser.waitForExit(3000)
    browser.close()

  let deadline = getMonoTime() + initDuration(seconds = 30)
  while not browserPassed.load():
    doAssert browser.running(), "Chromium exited before " & testName & " passed"
    doAssert getMonoTime() < deadline, testName & " timed out"
    sleep(20)
  if testName == ProtocolTest:
    verifyFixture()
  echo testName, " passed in Chromium"

proc serveEmscriptenDir(
  emscriptenDir: string,
  port: Port,
  urls: seq[string],
  browser, testName: string
) =
  ## Serves examples or runs the WebSocket test to completion in Chromium.
  resetFixture()
  browserPassed.store(false)
  var router: Router

  router.get("/", proc(request: Request) {.gcsafe.} =
    var body = "<!doctype html><html><body><h1>Windy Emscripten Examples</h1><ul>"
    for name in Examples:
      body.add("<li><a href=\"/" & name & ".html\">" & name & ".html</a></li>")
    body.add("<li><a href=\"/" & ProtocolTest & ".html\">WebSocket test</a></li>")
    body.add("</ul></body></html>")

    var headers: HttpHeaders
    headers["Content-Type"] = "text/html; charset=utf-8"
    request.respond(200, headers, body)
  )

  let passedPath = case testName
    of FilesystemTest: "/filesystem-test-passed"
    of WheelTest: "/wheel-test-passed"
    else: "/websocket-test-passed"
  router.get(passedPath, proc(request: Request) {.gcsafe.} =
    request.respond(204, emptyHttpHeaders())
    browserPassed.store(true)
  )

  router.get("/**", proc(request: Request) {.gcsafe.} =
    var relativePath = request.path
    if relativePath.startsWith('/'):
      relativePath = relativePath[1 .. ^1]

    if not isSafeRelativePath(relativePath):
      request.respond(403, emptyHttpHeaders(), "Forbidden")
      return

    var filePath = emscriptenDir / relativePath
    if dirExists(filePath):
      filePath = filePath / "index.html"

    if not fileExists(filePath):
      request.respond(404, emptyHttpHeaders(), "Not found")
      return

    let body = readFile(filePath)
    var headers: HttpHeaders
    headers["Content-Type"] = guessContentType(filePath)
    headers["Cross-Origin-Opener-Policy"] = "same-origin"
    headers["Cross-Origin-Embedder-Policy"] = "require-corp"
    request.respond(200, headers, body)
  )

  let staticHandler = router.toHandler()
  let server = newServer(
    proc(request: Request) {.gcsafe.} =
      if not fixtureRequest(request):
        staticHandler(request),
    fixtureWebSocket,
    workerThreads = 2
  )
  echo fmt"Serving {emscriptenDir} at http://{FixtureHost}:{port.uint16}/"

  when compileOption("threads"):
    var serverWorker: Thread[FixtureServer]
    createThread(serverWorker, serveFixture, (server, port))
    server.waitUntilReady()
    if browser.len > 0:
      try:
        runBrowserTest(urls[0], browser, testName)
      finally:
        server.close()
        joinThread(serverWorker)
    else:
      echo "Press Ctrl-C to stop."
      openTabs(urls)
      joinThread(serverWorker)
  else:
    echo "Warning: Build without threads, opening tabs before server starts."
    openTabs(urls)
    server.serve(port, FixtureHost)

proc findBrowser(): string =
  ## Finds a Chromium executable for the noninteractive browser tests.
  let configured = getEnv("WINDY_BROWSER")
  if configured.len > 0:
    return configured
  for name in ["google-chrome", "chromium", "chromium-browser"]:
    result = findExe(name)
    if result.len > 0:
      return
  when defined(macosx):
    let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if fileExists(chrome):
      return chrome
  quit("Chromium was not found. Set WINDY_BROWSER to its executable path.")

proc main() =
  ## Compiles all Emscripten examples, then serves and opens them in tabs.
  let
    startDir = getCurrentDir()
    rootDir = currentSourcePath().parentDir.parentDir
    emscriptenDir = rootDir / "examples" / "emscripten"
  defer:
    setCurrentDir(startDir)
  setCurrentDir(rootDir)

  let usage = "Usage: run_all_emscripten [--websocket-test | --filesystem-test | --wheel-test]"
  if paramCount() > 1: quit(usage)
  let testOnly = paramCount() == 1
  let testName = case (if testOnly: paramStr(1) else: "")
    of "", "--websocket-test": ProtocolTest
    of "--filesystem-test": FilesystemTest
    of "--wheel-test": WheelTest
    else: quit(usage)
  var browser: string
  if testOnly:
    when compileOption("threads"):
      browser = findBrowser()
    else:
      quit("Build with --threads:on to run the browser test.")

  let
    port = if testOnly: fixturePort() else: Port(ServerPortNumber)
    rootUrl = fmt"http://{FixtureHost}:{port.uint16}/"
    testUrl = rootUrl & testName & ".html"
  let testExitCode = execCmd("nim c -d:emscripten tests/" & testName & ".nim")
  if testExitCode != 0:
    quit(testExitCode)
  if testOnly:
    serveEmscriptenDir(emscriptenDir, port, @[testUrl], browser, testName)
    return

  echo "=== Windy Emscripten Runner ==="
  echo "Compiling all examples first with: nim c -d:emscripten"
  echo "Serving generated files over HTTP after successful compilation.\n"

  for i, name in Examples:
    let nimFile = "examples" / (name & ".nim")

    echo fmt"[{i + 1}/{Examples.len}] Compiling: {name}"
    let exitCode = execCmd(fmt"nim c -d:emscripten {nimFile}")
    if exitCode != 0:
      echo fmt"  ERROR: {name} failed to compile with exit code {exitCode}"
      quit(exitCode)
    echo ""

  echo "=== Compilation complete ===\n"

  var urls: seq[string]
  for i, name in Examples:
    let url = rootUrl & name & ".html"
    echo fmt"[{i + 1}/{Examples.len}] Queueing tab: {url}"
    urls.add(url)

  echo ""
  serveEmscriptenDir(emscriptenDir, port, urls & @[testUrl], browser, testName)

when isMainModule:
  main()

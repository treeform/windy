import
  std/[base64, json, tables, strutils, unicode, times],
  ../../common, ../../internal, vmath, pixie

# include for EMSCRIPTEN_KEEPALIVE
{.emit: """
#include <emscripten.h>
EM_JS(double, windy_canvas_left, (), {
  return Module.canvas.getBoundingClientRect().left;
});
EM_JS(double, windy_canvas_top, (), {
  return Module.canvas.getBoundingClientRect().top;
});
""".}
proc windy_canvas_left(): cdouble {.importc, nodecl.}
proc windy_canvas_top(): cdouble {.importc, nodecl.}

import emdefs

type
  Window* = ref object
    onCloseRequest*: Callback
    onFrame*: Callback
    onTouch*: TouchCallback
    onMove*: Callback
    onResize*: Callback
    onFocusChange*: Callback
    onMouseMove*: Callback
    onScroll*: Callback
    onButtonPress*: ButtonCallback
    onButtonRelease*: ButtonCallback
    onRune*: RuneCallback
    onTextInput*: TextInputCallback
    onTextEdit*: TextInputEditCallback
    onImeChange*: Callback
    onFileDrop*: FileDropCallback
    onFileDropPaths*: FileDropPathsCallback

    ## In Emscripten, the canvas is the more or less the window.
    canvas: cstring
    state: WindowState
    cachedTitle: string

  # use HttpRequestHandle from common.nim
  EmsHttpRequestState = ref object
    url, verb: string
    headers: seq[HttpHeader]
    requestBody: string
    deadline: float64
    startTime: float64
    completed: bool

    onError: HttpErrorCallback
    onResponse: HttpResponseCallback
    onUploadProgress: HttpProgressCallback
    onDownloadProgress: HttpProgressCallback

    # Fetch specific
    fetch*: ptr emscripten_fetch_t
    bodyKeepAlive*: string

  EmsWebSocketState = ref object
    url: string
    deadline: float64
    closed: bool

    onError: HttpErrorCallback
    onOpen, onClose: Callback
    onMessage: WebSocketMessageCallback

type WheelPlatform = enum
  wpOther, wpMac, wpWindows

proc wheelPlatform(): WheelPlatform =
  proc free(buffer: cstring) {.importc, header: "<stdlib.h>".}
  let
    buffer = get_platform()
    name = ($buffer).toLowerAscii()
  free(buffer)
  if name.startsWith("mac"): wpMac
  elif name.startsWith("win"): wpWindows
  else: wpOther

let hostWheelPlatform = wheelPlatform()

var
  quitRequested*: bool
  onQuitRequest*: Callback
  multiClickInterval*: Duration = initDuration(milliseconds = 200)
  multiClickRadius*: float = 4

  initialized: bool
  windows: seq[Window]
  currentContext: EMSCRIPTEN_WEBGL_CONTEXT_HANDLE
  mainWindow: Window  # Track the main window for events
  httpRequests: Table[HttpRequestHandle, EmsHttpRequestState]
  webSockets: Table[WebSocketHandle, EmsWebSocketState]

  # Browser events can arrive while Asyncify has suspended onFrame.
  frameDispatchActive: bool
  pendingResize: bool
  pendingFocusChange: bool
  clipboardText: string

proc handleButtonPress(window: Window, button: Button)
proc handleButtonRelease(window: Window, button: Button)
proc handleRune(window: Window, rune: Rune)
proc setupEventHandlers(window: Window)  # Forward declaration
proc drainDeferredWindowEvents()  # Forward declaration

proc close*(handle: WebSocketHandle) {.raises: [].}

proc init =
  if initialized:
    return
  initialized = true
  # Browsers do not expose the user's double click speed, so use a
  # common default. Without this DoubleClick never fires because the
  # interval stays at zero.
  platformDoubleClickInterval = 0.5
  setup_windy_runtime()

proc makeContextCurrent*(window: Window) =
  if currentContext != 0:
    discard emscripten_webgl_make_context_current(currentContext)

proc swapBuffers*(window: Window) =
  # In Emscripten/WebGL, swapping is automatic
  discard

proc close*(window: Window) =
  ## Emscripten windows cannot be closed.
  warn "Emscripten windows cannot be closed"

proc closeRequested*(window: Window): bool =
  return false

proc abortFetch(state: EmsHttpRequestState) =
  let fetch = state.fetch
  if fetch == nil:
    return
  state.fetch = nil
  emscripten_fetch_close(fetch)

proc pollHttp() =
  ## Poll HTTP requests.
  let now = epochTime()
  # Deadline checks
  for handle, state in httpRequests:
    if state.completed: continue
    if state.deadline > 0 and state.deadline <= now:
      state.completed = true
      state.abortFetch()
      if state.onError != nil:
        state.onError("Deadline exceeded")
  var expiredSockets: seq[WebSocketHandle]
  for handle, state in webSockets:
    if not state.closed and state.deadline > 0 and state.deadline <= now:
      expiredSockets.add(handle)
  for handle in expiredSockets:
    let state = webSockets.getOrDefault(handle, nil)
    if state != nil and state.onError != nil:
      state.onError("Deadline exceeded")
    handle.close()

proc pollEvents*() =
  ## Polls for events.
  ## Note: Will block to match frames per second.
  if mainWindow != nil:
    if mainWindow.onFrame != nil:
      frameDispatchActive = true
      try:
        mainWindow.onFrame()
      finally:
        frameDispatchActive = false
    mainWindow.state.perFrame = PerFrame()
  drainDeferredWindowEvents()
  pollHttp()
  emscripten_sleep(0)

proc waitEvents*(timeoutMs: int) =
  ## Yields to browser-managed events and animation frames without blocking.
  ## The browser controls scheduling, so timeoutMs has no effect here.
  pollEvents()

proc wakeEvents*() {.raises: [], gcsafe.} =
  ## Browser callbacks already wake their event loop.
  discard

proc size*(window: Window): IVec2 =
  # Get the size of the canvas in physical pixels (CSS size × DPR).
  let dpr = get_device_pixel_ratio()
  result.x = (get_window_width().float32 * dpr).int32
  result.y = (get_window_height().float32 * dpr).int32

proc `size=`*(window: Window, size: IVec2) =
  ## Size cannot be set on emscripten windows.
  warn "Size cannot be set on emscripten windows"

proc `title=`*(window: Window, title: string) =
  ## Sets the title of the window.
  window.cachedTitle = title
  set_document_title(title.cstring)

proc `title`*(window: Window): string =
  ## Gets the title of the window.
  window.cachedTitle

proc visible*(window: Window): bool =
  ## Gets the visibility of the window.
  #TODO: Implement HTML visibility.
  true

proc `visible=`*(window: Window, visible: bool) =
  # Visible is always cannot be set on emscripten windows.
  warn "Visible cannot be set on emscripten windows"

proc runeInputEnabled*(window: Window): bool =
  window.state.runeInputEnabled

proc `runeInputEnabled=`*(window: Window, enabled: bool) =
  window.state.runeInputEnabled = enabled

proc pos*(window: Window): IVec2 =
  ## Position cannot be gotten on emscripten windows.
  warn "Position cannot be gotten on emscripten windows"

proc `pos=`*(window: Window, pos: IVec2) =
  ## Position cannot be set on emscripten windows.
  warn "Position cannot be set on emscripten windows"

proc centerWindow*(window: Window) =
  ## Position cannot be controlled on emscripten windows.
  warn "Position cannot be controlled on emscripten windows"

proc url*(window: Window): string =
  ## Gets the URL of the window.
  let len = get_window_url_length()
  if len <= 1:
    return ""
  var s = newString(len - 1)
  discard get_window_url_into(s.cstring, len)
  return s

proc framebufferSize*(window: Window): IVec2 =
  ## Gets the framebuffer size of the window.
  result.x = get_canvas_width()
  result.y = get_canvas_height()

proc minimized*(window: Window): bool =
  false  # Not tracked in browser context

proc `minimized=`*(window: Window, minimized: bool) =
  discard  # Not applicable in browser

proc maximized*(window: Window): bool =
  false  # Not tracked in browser context

proc `maximized=`*(window: Window, maximized: bool) =
  discard  # Not applicable in browser

proc fullscreen*(window: Window): bool =
  false  # Could be implemented with Fullscreen API

proc `fullscreen=`*(window: Window, fullscreen: bool) =
  discard

proc focused*(window: Window): bool =
  true  # Not applicable in browser.

proc `focused=`*(window: Window, focused: bool) =
  discard  # Focus is controlled by browser

proc updateCanvasSize(window: Window) =
  ## Update canvas size to match window dimensions scaled by device pixel ratio.
  let dpr = get_device_pixel_ratio()
  set_canvas_size(
    (get_window_width().float32 * dpr).round().int32,
    (get_window_height().float32 * dpr).round().int32
  )

proc contentScale*(window: Window): float32 =
  ## Gets the content scale of the window.
  let contentScale = get_device_pixel_ratio().float32
  if window.state.contentScale != contentScale:
    window.state.contentScale = contentScale
    window.updateCanvasSize()
  return window.state.contentScale

proc newWindow*(
  title = "",
  size = ivec2(0, 0),
  pos = ivec2(0, 0),
  screen = 0,
  visible = true,
  vsync = true,
  openglVersion = OpenGL3Dot3,
  msaa = msaaDisabled,
  depthBits = 24,
  stencilBits = 8,
  redBits = 8,
  greenBits = 8,
  blueBits = 8,
  alphaBits = 8,
  decorated = true,
  transparent = false,
  floating = false,
  resizable = true,
  maximized = false,
  minimized = false,
  fullscreen = false,
  focus = true
): Window =
  init()

  result = Window()
  result.canvas = "#canvas"

  # Create WebGL context
  var attrs: EmscriptenWebGLContextAttributes
  emscripten_webgl_init_context_attributes(attrs.addr)

  attrs.alpha = alphaBits > 0
  attrs.depth = depthBits > 0
  attrs.stencil = stencilBits > 0
  attrs.antialias = msaa != msaaDisabled
  attrs.premultipliedAlpha = true
  attrs.preserveDrawingBuffer = false
  attrs.majorVersion = 2  # WebGL 2.0
  attrs.minorVersion = 0
  attrs.enableExtensionsByDefault = true

  currentContext = emscripten_webgl_create_context(result.canvas, attrs.addr)
  if currentContext == 0:
    # Try WebGL 1.0 if 2.0 fails
    attrs.majorVersion = 1
    currentContext = emscripten_webgl_create_context(result.canvas, attrs.addr)
    if currentContext == 0:
      raise WindyError.newException("Failed to create WebGL context")

  windows.add(result)
  mainWindow = result

  # Initialize event state
  result.state.perFrame = PerFrame()

  # Setup event handlers
  setupEventHandlers(result)

  # Set the title of the window.
  result.title = title

  # Set the correct canvas size based on the window size and content scale.
  result.updateCanvasSize()

  # Make canvas focusable for keyboard input
  make_canvas_focusable()

proc mousePos*(window: Window): IVec2 =
  (window.state.mousePos.vec2 * window.contentScale).ivec2

proc mouseInside*(window: Window): bool =
  ## True while the cursor is over this window's content.
  window.state.mouseInside

proc mousePrevPos*(window: Window): IVec2 =
  (window.state.mousePrevPos.vec2 * window.contentScale).ivec2

proc mouseDelta*(window: Window): IVec2 =
  (window.state.perFrame.mouseDelta.vec2 * window.contentScale).ivec2

proc mouseCaptured*(window: Window): bool =
  ## Returns true when the mouse is captured for relative look.
  window.state.mouseCaptured

proc captureMouse*(window: Window) =
  ## Hide the cursor and report unbounded relative mouse deltas.
  if window.state.mouseCaptured:
    return
  window.state.mouseCaptured = true
  # Browsers grant pointer lock only inside a user gesture, so a refused
  # request retries on the next click or key press.
  request_pointer_lock()

proc releaseMouse*(window: Window) =
  ## Show the cursor and restore normal absolute mouse tracking.
  if not window.state.mouseCaptured:
    return
  window.state.mouseCaptured = false
  cancel_pointer_lock()
  discard emscripten_exit_pointerlock()

proc scrollDelta*(window: Window): Vec2 =
  window.state.perFrame.scrollDelta

proc screenToContent*(window: Window, v: Vec2): Vec2 =
  v

proc contentToScreen*(window: Window, v: Vec2): Vec2 =
  v

proc buttonDown*(window: Window): ButtonView =
  window.state.buttonDown.ButtonView

proc buttonPressed*(window: Window): ButtonView =
  window.state.perFrame.buttonPressed.ButtonView

proc buttonReleased*(window: Window): ButtonView =
  window.state.perFrame.buttonReleased.ButtonView

proc buttonToggle*(window: Window): ButtonView =
  window.state.buttonToggle.ButtonView

# Clipboard functions
proc clipboardContent*(): string =
  ## Returns the text supplied by the latest browser paste event.
  clipboardText

proc `clipboardContent=`*(content: string) =
  discard  # Would need JavaScript interop

# Screen functions
proc getScreens*(): seq[Screen] =
  @[Screen(
    left: 0,
    right: 1920,  # Would need to query actual screen size
    top: 0,
    bottom: 1080,
    primary: true
  )]

# Cursor functions
proc cursor*(window: Window): Cursor =
  window.state.cursor

proc `cursor=`*(window: Window, cursor: Cursor) =
  ## Sets the cursor displayed over the canvas.
  window.state.cursor = cursor
  case cursor.kind:
  of ArrowCursor:
    set_cursor("auto")
  of PointerCursor:
    set_cursor("pointer")
  of IBeamCursor:
    set_cursor("text")
  of CrosshairCursor:
    set_cursor("crosshair")
  of ClosedHandCursor:
    set_cursor("grabbing")
  of OpenHandCursor:
    set_cursor("grab")
  of ResizeLeftCursor:
    set_cursor("w-resize")
  of ResizeRightCursor:
    set_cursor("e-resize")
  of ResizeLeftRightCursor:
    set_cursor("col-resize")
  of ResizeUpCursor:
    set_cursor("n-resize")
  of ResizeDownCursor:
    set_cursor("s-resize")
  of ResizeUpDownCursor:
    set_cursor("row-resize")
  of OperationNotAllowedCursor:
    set_cursor("not-allowed")
  of WaitCursor:
    set_cursor("wait")
  of CustomCursor:
    if cursor.image == nil:
      set_cursor("auto")
    else:
      let
        data =
          try:
            base64.encode(cursor.image.encodeImage(PngFormat))
          except PixieError as error:
            raise newException(
              WindyError,
              "Unable to encode cursor image: " & error.msg,
              error
            )
        value = "url(\"data:image/png;base64," & data & "\") " &
          $cursor.hotspot.x & " " & $cursor.hotspot.y & ", crosshair"
      set_cursor(value.cstring)

# Style functions
proc style*(window: Window): WindowStyle =
  DecoratedResizable

proc `style=`*(window: Window, style: WindowStyle) =
  discard

# Icon functions
proc icon*(window: Window): Image =
  nil

proc `icon=`*(window: Window, icon: Image) =
  discard

proc startDrag*(window: Window, pos: IVec2) =
  discard

proc stopDrag*(window: Window) =
  discard

proc startResize*(window: Window, pos: IVec2, direction: int) =
  discard

proc stopResize*(window: Window) =
  discard

proc vsync*(window: Window): bool =
  true  # Browser controls vsync

proc `vsync=`*(window: Window, vsync: bool) =
  discard

proc openglVersion*(window: Window): OpenGLVersion =
  OpenGL3Dot0  # WebGL 2.0 ~ OpenGL ES 3.0

proc msaa*(window: Window): MSAA =
  msaaDisabled

proc redBits*(window: Window): int =
  8

proc greenBits*(window: Window): int =
  8

proc blueBits*(window: Window): int =
  8

proc alphaBits*(window: Window): int =
  8

proc depthBits*(window: Window): int =
  24

proc stencilBits*(window: Window): int =
  8

proc setClipboardString*(s: string) =
  ## Requests an asynchronous write to the system clipboard.
  ## Use a secure context and call from a user input callback for browser
  ## compatibility. Failed writes are reported in the browser console.
  write_clipboard_text(s.cstring)

proc getClipboardString*(): string =
  ## Returns the text supplied by the latest browser paste event.
  clipboardText

proc getClipboardContentKinds*(): set[ClipboardContentKind] =
  ## Image clipboard is not implemented on Emscripten yet.
  discard

proc getClipboardImage*(): Image =
  ## Image clipboard is not implemented on Emscripten yet.
  nil

proc setClipboardImage*(image: Image) {.raises: [WindyError].} =
  ## Reports unsupported synchronous image clipboard writes in browsers.
  raise newException(
    WindyError,
    "Image clipboard writes are not supported on Emscripten"
  )


proc closeIme*(window: Window) =
  if window.state.imeCompositionString.len > 0:
    window.state.imeCompositionString = ""
    window.state.imeCursorIndex = 0
    if window.onImeChange != nil:
      window.onImeChange()

proc imeCursorIndex*(window: Window): int =
  window.state.imeCursorIndex

proc imeCompositionString*(window: Window): string =
  window.state.imeCompositionString

# OpenGL extension loading
proc loadExtensions*() =
  # Extensions are loaded automatically in WebGL
  discard

# Convert JavaScript key codes to windy Button enum
proc keyCodeToButton(keyCode: culong): Button =
  ## Maps legacy key codes when the browser has no physical key code.
  case keyCode:
  of 27: KeyEscape
  of 32: KeySpace
  of 13: KeyEnter
  of 8: KeyBackspace
  of 9: KeyTab
  of 16: KeyLeftShift
  of 17: KeyLeftControl
  of 18: KeyLeftAlt
  of 20: KeyCapsLock
  of 33: KeyPageUp
  of 34: KeyPageDown
  of 35: KeyEnd
  of 36: KeyHome
  of 37: KeyLeft
  of 38: KeyUp
  of 39: KeyRight
  of 40: KeyDown
  of 46: KeyDelete
  of 65: KeyA
  of 66: KeyB
  of 67: KeyC
  of 68: KeyD
  of 69: KeyE
  of 70: KeyF
  of 71: KeyG
  of 72: KeyH
  of 73: KeyI
  of 74: KeyJ
  of 75: KeyK
  of 76: KeyL
  of 77: KeyM
  of 78: KeyN
  of 79: KeyO
  of 80: KeyP
  of 81: KeyQ
  of 82: KeyR
  of 83: KeyS
  of 84: KeyT
  of 85: KeyU
  of 86: KeyV
  of 87: KeyW
  of 88: KeyX
  of 89: KeyY
  of 90: KeyZ
  of 91, 92: KeyLeftSuper
  of 93: KeyRightSuper
  of 48: Key0
  of 49: Key1
  of 50: Key2
  of 51: Key3
  of 52: Key4
  of 53: Key5
  of 54: Key6
  of 55: Key7
  of 56: Key8
  of 57: Key9
  of 186: KeySemicolon
  of 187: KeyEqual
  of 188: KeyComma
  of 189: KeyMinus
  of 190: KeyPeriod
  of 191: KeySlash
  of 192: KeyBacktick
  of 219: KeyLeftBracket
  of 220: KeyBackslash
  of 221: KeyRightBracket
  of 222: KeyApostrophe
  else: ButtonUnknown

proc keyEventToButton(event: ptr EmscriptenKeyboardEvent): Button =
  ## Maps physical browser keys independently of the keyboard layout.
  let code = $cast[cstring](addr event.code[0])
  if code.len == 4 and code.startsWith("Key") and code[3] in 'A' .. 'Z':
    return Button(KeyA.ord + code[3].ord - 'A'.ord)
  if code.len == 6 and code.startsWith("Digit") and code[5] in '0' .. '9':
    return Button(Key0.ord + code[5].ord - '0'.ord)
  if code.len == 7 and code.startsWith("Numpad") and code[6] in '0' .. '9':
    return Button(Numpad0.ord + code[6].ord - '0'.ord)
  case code
  of "Backquote": KeyBacktick
  of "Minus": KeyMinus
  of "Equal": KeyEqual
  of "Backspace": KeyBackspace
  of "Tab": KeyTab
  of "BracketLeft": KeyLeftBracket
  of "BracketRight": KeyRightBracket
  of "Backslash", "IntlBackslash": KeyBackslash
  of "CapsLock": KeyCapsLock
  of "Semicolon": KeySemicolon
  of "Quote": KeyApostrophe
  of "Enter": KeyEnter
  of "ShiftLeft": KeyLeftShift
  of "Comma": KeyComma
  of "Period": KeyPeriod
  of "Slash": KeySlash
  of "ShiftRight": KeyRightShift
  of "ControlLeft": KeyLeftControl
  of "MetaLeft", "OSLeft": KeyLeftSuper
  of "AltLeft": KeyLeftAlt
  of "Space": KeySpace
  of "AltRight": KeyRightAlt
  of "MetaRight", "OSRight": KeyRightSuper
  of "ContextMenu": KeyMenu
  of "ControlRight": KeyRightControl
  of "Delete": KeyDelete
  of "Home": KeyHome
  of "End": KeyEnd
  of "Insert": KeyInsert
  of "PageUp": KeyPageUp
  of "PageDown": KeyPageDown
  of "Escape": KeyEscape
  of "ArrowUp": KeyUp
  of "ArrowDown": KeyDown
  of "ArrowLeft": KeyLeft
  of "ArrowRight": KeyRight
  of "PrintScreen": KeyPrintScreen
  of "ScrollLock": KeyScrollLock
  of "Pause": KeyPause
  of "F1": KeyF1
  of "F2": KeyF2
  of "F3": KeyF3
  of "F4": KeyF4
  of "F5": KeyF5
  of "F6": KeyF6
  of "F7": KeyF7
  of "F8": KeyF8
  of "F9": KeyF9
  of "F10": KeyF10
  of "F11": KeyF11
  of "F12": KeyF12
  of "NumLock": KeyNumLock
  of "NumpadDecimal": NumpadDecimal
  of "NumpadEnter": NumpadEnter
  of "NumpadAdd": NumpadAdd
  of "NumpadSubtract": NumpadSubtract
  of "NumpadMultiply": NumpadMultiply
  of "NumpadDivide": NumpadDivide
  of "NumpadEqual": NumpadEqual
  else:
    # Android browsers can omit event.code despite supporting WebGL2.
    let button = keyCodeToButton(event.keyCode)
    if event.location == 2:
      case button
      of KeyLeftShift: return KeyRightShift
      of KeyLeftControl: return KeyRightControl
      of KeyLeftAlt: return KeyRightAlt
      of KeyLeftSuper: return KeyRightSuper
      else: discard
    button

proc syncModifiers(
  window: Window,
  event: ptr EmscriptenKeyboardEvent,
  button = ButtonUnknown,
  pressed = false
) =
  ## Makes the event's modifier state visible before any callbacks run.
  let previous = window.state.buttonDown
  for (left, right, held) in [
    (KeyLeftControl, KeyRightControl, event.ctrlKey),
    (KeyLeftShift, KeyRightShift, event.shiftKey),
    (KeyLeftAlt, KeyRightAlt, event.altKey),
    (KeyLeftSuper, KeyRightSuper, event.metaKey)
  ]:
    if button in {left, right}:
      if pressed:
        window.state.buttonDown.incl(button)
      else:
        window.state.buttonDown.excl(button)
    if not held:
      window.state.buttonDown.excl(left)
      window.state.buttonDown.excl(right)
    elif left notin window.state.buttonDown and
      right notin window.state.buttonDown:
        window.state.buttonDown.incl(left)
  let current = window.state.buttonDown
  for changed in previous - current:
    if changed != button:
      window.handleButtonRelease(changed)
  for changed in current - previous:
    if changed != button:
      window.handleButtonPress(changed)

proc mouseButtonToButton(button: cushort): Button =
  case button:
  of 0: MouseLeft
  of 1: MouseMiddle
  of 2: MouseRight
  else: MouseButton4

# Event handlers
proc updateMousePosition(window: Window, mouseEvent: ptr EmscriptenMouseEvent) =
  ## Use canvas-relative coordinates for both canvas and document events.
  let position = ivec2(
    int32(mouseEvent.clientX.float64 - windy_canvas_left()),
    int32(mouseEvent.clientY.float64 - windy_canvas_top())
  )
  window.state.mousePrevPos = window.state.mousePos
  if window.state.hasPrevMouse:
    window.state.perFrame.mouseDelta += position - window.state.mousePos
  window.state.mousePos = position
  window.state.hasPrevMouse = true

proc onMouseDown(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  # Ensure canvas has focus when clicked
  make_canvas_focusable()
  window.updateMousePosition(mouseEvent)
  window.state.mouseInside = true
  let button = mouseButtonToButton(mouseEvent.button)
  window.handleButtonPress(button)
  return 1

proc onMouseUp(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  let button = mouseButtonToButton(mouseEvent.button)
  if button notin window.state.buttonDown:
    return 0
  window.updateMousePosition(mouseEvent)
  window.handleButtonRelease(button)
  return 1

proc onMouseMove(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  if window.state.mouseCaptured:
    # Pointer lock reports relative motion; the cursor position stays put.
    window.state.perFrame.mouseDelta += ivec2(
      mouseEvent.movementX.int32, mouseEvent.movementY.int32)
    if window.onMouseMove != nil:
      window.onMouseMove()
    return 1
  if not window.state.mouseInside and
      window.state.buttonDown * {MouseLeft, MouseMiddle, MouseRight, MouseButton4} == {}:
    return 0
  window.updateMousePosition(mouseEvent)
  if window.onMouseMove != nil:
    window.onMouseMove()
  return 1

proc onMouseEnter(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  window.state.mouseInside = true
  window.state.hasPrevMouse = false
  window.updateMousePosition(mouseEvent)
  return 1

proc onMouseLeave(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  window.state.mouseInside = false
  return 1

proc onWheel(eventType: cint, wheelEvent: ptr EmscriptenWheelEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Handle browser wheel events with OS-specific normalization.
  let window = cast[Window](userData)

  var delta = vec2(wheelEvent.deltaX.float32, wheelEvent.deltaY.float32)
  if hostWheelPlatform == wpWindows:
    case wheelEvent.deltaMode
    of 0: # Chromium maps three configured lines to 100 CSS pixels on Windows.
      delta *= 3'f32 / 100
    of 1: discard # Already in lines or characters.
    of 2: # Match the Win32 page estimate in logical 8 by 16 text cells.
      delta *= vec2(get_window_width().float32 / 8, get_window_height().float32 / 16)
    else: return 0
    # WM_MOUSEWHEEL is positive up and WM_MOUSEHWHEEL is positive right.
    delta.y = -delta.y
  else:
    case wheelEvent.deltaMode
    of 0: discard # CSS pixels.
    of 1:
      # NSScrollView moves ten points per line by default.
      delta *= (if hostWheelPlatform == wpMac: 10'f32 else: 16'f32)
    of 2: delta *= vec2(get_window_width().float32, get_window_height().float32)
    else: return 0
    # A precise AppKit scrolling point is one Windy unit. Both AppKit axes
    # run opposite to the DOM, including when natural scrolling is enabled.
    delta *= (if hostWheelPlatform == wpMac: -1'f32 else: 0.2'f32)
  window.state.perFrame.scrollDelta += delta
  if window.onScroll != nil:
    window.onScroll()
  return 1

proc onKeyDown(eventType: cint, keyEvent: ptr EmscriptenKeyboardEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Delivers key presses and lets printable keys produce a text event.
  let
    window = cast[Window](userData)
    button = keyEventToButton(keyEvent)
    key = $cast[cstring](addr keyEvent.key[0])
  window.syncModifiers(keyEvent, button, pressed = true)
  if window.runeInputEnabled and button == KeyV and
    (keyEvent.metaKey or (keyEvent.ctrlKey and not keyEvent.altKey)):
      # Let the browser deliver clipboard text before notifying the editor.
      return 0
  if button != ButtonUnknown:
    window.handleButtonPress(button)
  if window.runeInputEnabled and not keyEvent.metaKey and
    (not keyEvent.ctrlKey or keyEvent.altKey) and
    (key.runeLen == 1 or key == "Dead" or key == "Process"):
      # Cancelling keydown also suppresses the browser's keypress event.
      return 0
  return 1

proc onKeyUp(eventType: cint, keyEvent: ptr EmscriptenKeyboardEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Delivers releases with up-to-date modifier state.
  let
    window = cast[Window](userData)
    button = keyEventToButton(keyEvent)
  window.syncModifiers(keyEvent, button)
  if button != ButtonUnknown:
    window.handleButtonRelease(button)
  if button in {KeyLeftSuper, KeyRightSuper} and not keyEvent.metaKey:
    # Browsers can omit releases for keys used in Command shortcuts.
    let held = window.state.buttonDown - {
      KeyLeftControl, KeyRightControl, KeyLeftShift, KeyRightShift,
      KeyLeftAlt, KeyRightAlt, KeyLeftSuper, KeyRightSuper
    }
    for released in held:
      if released >= Key0:
        window.handleButtonRelease(released)
  return 1

proc onKeyPress(eventType: cint, keyEvent: ptr EmscriptenKeyboardEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Delivers text once through the shared desktop rune handler.
  let window = cast[Window](userData)
  window.syncModifiers(keyEvent)
  if not keyEvent.metaKey and
    (not keyEvent.ctrlKey or keyEvent.altKey) and keyEvent.charCode > 0:
      window.handleRune(Rune(keyEvent.charCode))
  return 1

proc onPointerlockChange(eventType: cint, event: ptr EmscriptenPointerlockChangeEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Reports a browser-ended pointer lock, such as Escape, as a released mouse.
  let window = cast[Window](userData)
  if event.isActive == 0:
    window.state.mouseCaptured = false
    cancel_pointer_lock()
  window.state.hasPrevMouse = false
  return 1

proc onFocus(eventType: cint, focusEvent: ptr EmscriptenFocusEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  if frameDispatchActive:
    pendingFocusChange = true
    return 1
  if window.onFocusChange != nil:
    window.onFocusChange()
  return 1

proc onBlur(eventType: cint, focusEvent: ptr EmscriptenFocusEvent, userData: pointer): EM_BOOL {.cdecl.} =
  ## Releases held input before notifying the application of focus loss.
  let window = cast[Window](userData)
  clearButtonsTemplate()
  window.state.hasPrevMouse = false
  window.state.perFrame.mouseDelta = ivec2(0)
  if frameDispatchActive:
    pendingFocusChange = true
    return 1
  if window.onFocusChange != nil:
    window.onFocusChange()
  return 1

proc onResize(eventType: cint, uiEvent: ptr EmscriptenUiEvent, userData: pointer): EM_BOOL {.cdecl.} =
  let window = cast[Window](userData)
  if frameDispatchActive:
    pendingResize = true
    return 1
  window.updateCanvasSize()

  if window.onResize != nil:
    window.onResize()
  return 1

proc drainDeferredWindowEvents() =
  ## Runs window callbacks deferred while onFrame was suspended.
  if mainWindow == nil:
    return
  if pendingResize:
    pendingResize = false
    mainWindow.updateCanvasSize()
    if mainWindow.onResize != nil:
      mainWindow.onResize()
  if pendingFocusChange:
    pendingFocusChange = false
    if mainWindow.onFocusChange != nil:
      mainWindow.onFocusChange()

proc setupEventHandlers(window: Window) =
  # Mouse events
  discard emscripten_set_mousedown_callback_on_thread(window.canvas, cast[pointer](window), 1, onMouseDown, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_mouseup_callback_on_thread(EMSCRIPTEN_EVENT_TARGET_DOCUMENT, cast[pointer](window), 1, onMouseUp, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_mousemove_callback_on_thread(EMSCRIPTEN_EVENT_TARGET_DOCUMENT, cast[pointer](window), 1, onMouseMove, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_mouseenter_callback_on_thread(window.canvas, cast[pointer](window), 1, onMouseEnter, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_mouseleave_callback_on_thread(window.canvas, cast[pointer](window), 1, onMouseLeave, EM_CALLBACK_THREAD_CONTEXT)

  # Wheel event
  discard emscripten_set_wheel_callback_on_thread(window.canvas, cast[pointer](window), 1, onWheel, EM_CALLBACK_THREAD_CONTEXT)

  # Keyboard events (use canvas to avoid querySelector issues)
  discard emscripten_set_keydown_callback_on_thread(window.canvas, cast[pointer](window), 1, onKeyDown, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_keyup_callback_on_thread(window.canvas, cast[pointer](window), 1, onKeyUp, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_keypress_callback_on_thread(window.canvas, cast[pointer](window), 1, onKeyPress, EM_CALLBACK_THREAD_CONTEXT)

  discard emscripten_set_pointerlockchange_callback_on_thread(EMSCRIPTEN_EVENT_TARGET_DOCUMENT, cast[pointer](window), 1, onPointerlockChange, EM_CALLBACK_THREAD_CONTEXT)
  # Focus events
  discard emscripten_set_focus_callback_on_thread(window.canvas, cast[pointer](window), 1, onFocus, EM_CALLBACK_THREAD_CONTEXT)
  discard emscripten_set_blur_callback_on_thread(window.canvas, cast[pointer](window), 1, onBlur, EM_CALLBACK_THREAD_CONTEXT)

  # Window resize handler
  discard emscripten_set_resize_callback_on_thread(EMSCRIPTEN_EVENT_TARGET_WINDOW, cast[pointer](window), 1, onResize, EM_CALLBACK_THREAD_CONTEXT)

  # Drag and drop handler
  setup_drag_drop_handlers_internal(window.canvas, cast[pointer](window))
  setup_paste_handler(window.canvas, cast[pointer](window))

proc handleButtonPress(window: Window, button: Button) =
  handleButtonPressTemplate()

proc handleButtonRelease(window: Window, button: Button) =
  handleButtonReleaseTemplate()

proc handleRune(window: Window, rune: Rune) =
  handleRuneTemplate()

proc windy_paste_callback(userData: pointer, text: cstring): cint {.
  exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#"
.} =
  ## Delivers browser clipboard text as one editor paste operation.
  let window = cast[Window](userData)
  if window == nil or not window.runeInputEnabled:
    return 0
  clipboardText = $text
  let previous = window.state.buttonDown
  window.state.buttonDown.excl(KeyLeftAlt)
  window.state.buttonDown.excl(KeyRightAlt)
  window.state.buttonDown.incl(KeyLeftControl)
  window.handleButtonPress(KeyV)
  window.handleButtonRelease(KeyV)
  window.state.buttonDown = previous
  return 1

proc windy_file_drop_callback(userData: pointer, fileNamePtr: cstring, fileDataPtr: pointer, fileDataLen: cint) {.exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#".} =
  ## callback to handle the file drop event.
  ## EMSCRIPTEN_KEEPALIVE is required to avoid dead code elimination.

  let window = cast[Window](userData)
  if window == nil or window.onFileDrop == nil:
    return

  # convert the js data into Nim data.
  let fileName = $fileNamePtr
  var fileData = newString(fileDataLen)
  if fileDataLen > 0:
    copyMem(fileData[0].addr, fileDataPtr, fileDataLen)

  window.onFileDrop(fileName, fileData)

proc getState(fetch: ptr emscripten_fetch_t): EmsHttpRequestState =
  cast[EmsHttpRequestState](fetch.userData)

proc onFetchSuccess(fetch: ptr emscripten_fetch_t) {.cdecl.} =
  let state = getState(fetch)
  if state == nil or state.completed:
    return
  state.completed = true
  state.fetch = nil
  var response = HttpResponse()
  response.code = int(fetch.status)
  if fetch.numBytes > 0 and fetch.data != nil:
    let len = int(fetch.numBytes)
    response.body.setLen(len)
    copyMem(response.body[0].addr, fetch.data, len)
  # Headers: responseHeaders is a raw header block; keep as empty for now
  if state.onResponse != nil:
    state.onResponse(response)
  emscripten_fetch_close(fetch)

proc onFetchError(fetch: ptr emscripten_fetch_t) {.cdecl.} =
  let state = getState(fetch)
  if state == nil or state.completed:
    return
  state.completed = true
  state.fetch = nil
  if state.onError != nil:
    var msg = $fetch.status & " "
    for c in fetch.statusText:
      if c == '\0': break
      msg &= $c
    state.onError(msg)
  emscripten_fetch_close(fetch)

proc onFetchProgress(fetch: ptr emscripten_fetch_t) {.cdecl.} =
  let state = getState(fetch)
  if state == nil or state.completed: return
  if state.onDownloadProgress != nil:
    let completed = int(fetch.dataOffset + fetch.numBytes)
    let total = (if fetch.totalBytes == 0: -1 else: int(fetch.totalBytes))
    state.onDownloadProgress(completed, total)

proc startHttpRequest*(
  url: string,
  verb = "GET",
  headers = newSeq[HttpHeader](),
  body = "",
  deadline = defaultHttpDeadline
): HttpRequestHandle {.raises: [].} =
  ## Start an HTTP request.
  init()
  var headers = headers
  headers.addDefaultHeaders()

  # Create handle and state (reuse std/http pattern: random handle)
  var handle: HttpRequestHandle
  var state = EmsHttpRequestState()
  while true:
    handle = windyRand.next().HttpRequestHandle
    if handle notin httpRequests:
      httpRequests[handle] = state
      break

  state.url = url
  state.verb = verb
  state.headers = headers
  state.requestBody = body
  state.deadline = (if deadline >= 0: epochTime() + deadline.float64 else: -1.0)
  state.startTime = epochTime()

  # Setup fetch attrs
  var attr: emscripten_fetch_attr_t
  emscripten_fetch_attr_init(addr attr)
  # Copy HTTP method
  let httpMethod = verb.toUpperAscii()
  for i in 0 ..< min(httpMethod.len, attr.requestMethod.len):
    attr.requestMethod[i] = httpMethod[i]
  if httpMethod.len < attr.requestMethod.len:
    attr.requestMethod[httpMethod.len] = '\0'

  attr.userData = cast[pointer](state)
  attr.onsuccess = onFetchSuccess
  attr.onerror = onFetchError
  attr.onprogress = onFetchProgress
  attr.attributes = EMSCRIPTEN_FETCH_LOAD_TO_MEMORY

  if state.requestBody.len > 0:
    state.bodyKeepAlive = state.requestBody
    attr.requestData = cast[ptr char](state.bodyKeepAlive.cstring)
    attr.requestDataSize = csize_t(state.requestBody.len)

  # Headers array (optional): omit for now to avoid pointer array complexities
  attr.requestHeaders = nil

  state.fetch = emscripten_fetch(addr attr, url.cstring)
  result = handle

proc cancel*(handle: HttpRequestHandle) {.raises: [].} =
  ## Cancel an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil or state.completed: return
  state.completed = true
  state.abortFetch()

proc deadline*(handle: HttpRequestHandle): float64 =
  ## Get the deadline of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.deadline

proc `deadline=`*(handle: HttpRequestHandle, deadline: float64) =
  ## Set the deadline of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.deadline = deadline

proc `onError=`*(handle: HttpRequestHandle, callback: HttpErrorCallback) =
  ## Set the error callback of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.onError = callback

proc `onResponse=`*(handle: HttpRequestHandle, callback: HttpResponseCallback) =
  ## Set the response callback of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.onResponse = callback

proc `onUploadProgress=`*(handle: HttpRequestHandle, callback: HttpProgressCallback) =
  ## Set the upload progress callback of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.onUploadProgress = callback

proc `onDownloadProgress=`*(handle: HttpRequestHandle, callback: HttpProgressCallback) =
  ## Set the download progress callback of an HTTP request.
  let state = httpRequests.getOrDefault(handle, nil)
  if state == nil: return
  state.onDownloadProgress = callback

proc copyData(data: pointer, len: int): string =
  ## Copies bytes from JavaScript into a Nim string.
  result = newString(len)
  if len > 0:
    copyMem(result[0].addr, data, len)

proc windy_websocket_open_callback(handle: cint) {.
  exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#"
.} =
  ## Handles a browser WebSocket open event.
  let state = webSockets.getOrDefault(handle.WebSocketHandle, nil)
  if state == nil or state.closed:
    return
  if state.onOpen != nil:
    state.onOpen()

proc windy_websocket_message_callback(
  handle: cint,
  data: pointer,
  len: cint,
  kind: cint
) {.exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#".} =
  ## Handles a browser WebSocket message event.
  let state = webSockets.getOrDefault(handle.WebSocketHandle, nil)
  if state == nil or state.closed or state.onMessage == nil:
    return
  let messageKind =
    case kind
    of 0:
      Utf8Message
    else:
      BinaryMessage
  state.onMessage(copyData(data, len.int), messageKind)

proc windy_websocket_error_callback(
  handle: cint,
  msg: cstring,
  constructorFailed: cint
) {.exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#".} =
  ## Handles a browser WebSocket error event.
  let
    wsHandle = handle.WebSocketHandle
    state = webSockets.getOrDefault(wsHandle, nil)
  if state == nil or state.closed:
    return
  if constructorFailed != 0:
    webSockets.del(wsHandle)
  if state.onError != nil:
    state.onError($msg)

proc windy_websocket_close_callback(handle: cint) {.
  exportc, cdecl, codegenDecl: "EMSCRIPTEN_KEEPALIVE $# $#$#"
.} =
  ## Handles a browser WebSocket close event.
  let wsHandle = handle.WebSocketHandle
  let state = webSockets.getOrDefault(wsHandle, nil)
  if state == nil:
    return
  state.closed = true
  webSockets.del(wsHandle)
  if state.onClose != nil:
    state.onClose()

proc openWebSocket*(
  url: string,
  deadline = defaultHttpDeadline,
  noDelay = false,
  protocols: openArray[string] = []
): WebSocketHandle {.raises: [].} =
  ## Opens a browser WebSocket, optionally offering the given subprotocols.
  init()
  if noDelay:
    # Browsers do not expose TCP_NODELAY for WebSocket connections.
    discard

  while true:
    result = windyRand.next().WebSocketHandle
    if result.HttpRequestHandle notin httpRequests and result notin webSockets:
      webSockets[result] = EmsWebSocketState()
      break

  let state = webSockets.getOrDefault(result, nil)
  state.url = url
  state.deadline =
    if deadline >= 0:
      epochTime() + deadline.float64
    else:
      -1
  let offeredProtocols = $(%protocols)
  windy_websocket_open(result.int.cint, url.cstring, offeredProtocols.cstring)

proc close*(handle: WebSocketHandle) {.raises: [].} =
  ## Closes a browser WebSocket.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.closed = true
  webSockets.del(handle)
  windy_websocket_close(handle.int.cint)

proc send*(
  handle: WebSocketHandle,
  msg: string,
  kind = Utf8Message
) {.raises: [].} =
  ## Sends a browser WebSocket message.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil or state.closed:
    return
  windy_websocket_send(handle.int.cint, msg.cstring, msg.len.cint, kind.ord.cint)

proc `onError=`*(
  handle: WebSocketHandle,
  callback: HttpErrorCallback
) =
  ## Sets the error callback of a WebSocket.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onError = callback

proc `onOpen=`*(
  handle: WebSocketHandle,
  callback: Callback
) =
  ## Sets the open callback of a WebSocket.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onOpen = callback

proc `onMessage=`*(
  handle: WebSocketHandle,
  callback: WebSocketMessageCallback
) =
  ## Sets the message callback of a WebSocket.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onMessage = callback

proc `onClose=`*(
  handle: WebSocketHandle,
  callback: Callback
) =
  ## Sets the close callback of a WebSocket.
  let state = webSockets.getOrDefault(handle, nil)
  if state == nil:
    return
  state.onClose = callback

proc getConfigHome*(appName: string): string =
  raise newException(Exception, "getConfigHome is not supported on emscripten")

proc getConfig*(appName: string, fileName: string): string =
  ## Returns the contents of a config file for the given app and filename from localStorage.
  ## Returns empty string if the config doesn't exist.
  let key = appName & ":" & fileName
  let length = getLocalStorageLength(key.cstring)
  if length <= 1: # Only null terminator means no content
    return ""
  var buffer = newString(length - 1) # -1 for null terminator
  discard getLocalStorageInto(buffer.cstring, length.cint, key.cstring)
  result = buffer

proc setConfig*(appName: string, fileName: string, content: string) =
  ## Saves content to a config file for the given app and filename in localStorage.
  let key = appName & ":" & fileName
  setLocalStorage(key.cstring, content.cstring)

proc openTempTextFile*(title, text: string) =
  ## Open a new tab in the browser.
  open_temp_text_file(title.cstring, text.cstring)

proc openUrl*(url: string) =
  ## Open a URL in a new browser tab.
  open_url(url.cstring)

proc openFileDialog*(
  title = "Open File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = ""
): string =
  ## File dialogs are not available on Emscripten.
  discard title
  discard filters
  discard defaultPath
  warn("openFileDialog is not supported on emscripten")
  result = ""

proc saveFileDialog*(
  title = "Save File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = "",
  defaultName = ""
): string =
  ## File dialogs are not available on Emscripten.
  discard title
  discard filters
  discard defaultPath
  discard defaultName
  warn("saveFileDialog is not supported on emscripten")
  result = ""

proc touches*(window: Window): seq[TouchContact] =
  @[]

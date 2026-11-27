import
  std/[math, monotimes, os, osproc, sequtils, sets, strformat, strutils,
    times, unicode, uri, pathnorm],
  ../../[common, internal],
  opengl, vmath, pixie,
  x11/[glx, keysym, x, xevent, xlib, xcursor],
  ./native/[pixels, waits], ./tray, ./notifications

import ../../http
export http
export tray except pollTrayEvents, trayWaitTimeout
export notifications except pollNotificationEvents, notificationWaitTimeout

import ./backends
when HasDirect:
  import ./native/state

const
  MaxClipboardBytes = 32 * 1024 * 1024
  MaxClipboardPixels = 32 * 1024 * 1024
  ClipboardTimeoutMs = 1000
  ClipboardChunkBytes = 64 * 1024

proc XkbSetDetectableAutoRepeat(display: Display, detectable: cint,
    supported: ptr cint): cint {.cdecl, importc, dynlib: libX11.}

type
  XWindow = x.Window

  Window* = ref object
    when HasDirect:
      direct*: DirectWindowState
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

    mousePos, mousePrevPos: IVec2
    buttonClicking, buttonToggle: set[Button]

    perFrame: PerFrame
    buttonPressed, buttonDown, buttonReleased: set[Button]
    lastClickTime: times.Time
    lastClickPosition: IVec2
    clickSeqLen: int

    prevSize, prevPos: IVec2

    handle: XWindow
    colormap: Colormap
    ctx: GlxContext
    gpuPixelOptIn: bool
    gpuPixelVsyncState: bool
    gc: GC
    ic: XIC
    im: XIM
    xSyncCounter: XSyncCounter
    lastSync: XSyncValue
    syncState: SyncState
    syncDeadline: float64

    closeRequested, closed: bool
    innerDecorated: bool
    innerFocused: bool
    mouseCaptured: bool
    capturePos, restorePos, warpPos: IVec2
    warpSerial, mouseSerial: culong
    warpPending: bool

    # XDnD state
    xdndSource: XWindow
    xdndVersion: int32
    xdndFormat: Atom

    state: WindowState

  WmForDecoratedKind {.pure.} = enum
    unsupported
    motiv
    kwm
    other

  SyncState = enum
    ## Where a window is in the _NET_WM_SYNC_REQUEST handshake.
    SyncIdle ## No request outstanding.
    SyncRequested ## Request received, waiting for its ConfigureNotify.
    SyncConfigured ## ConfigureNotify handled, acknowledge after the next frame.

const
  syncConfigureTimeout = 0.010
    ## Seconds to wait for the ConfigureNotify that follows a sync request.

var
  quitRequested*: bool
  onQuitRequest*: Callback
  multiClickInterval*: Duration = initDuration(milliseconds = 200)
  multiClickRadius*: float = 4

  initialized: bool
  contextError: bool
  windows: seq[Window]

  display: Display
  decoratedAtom: Atom
  wmForDecoratedKind: WmForDecoratedKind
  clipboardWindow: XWindow
  clipboardContent: string
  clipboardImage: string
  clipboardReadData: string
  clipboardReadTarget: Atom
  clipboardReadPending: bool
  clipboardReadIncremental: bool
  clipboardReadFailed: bool
  clipboardReadError: string
  xaImagePng: Atom
  xaIncremental: Atom
  xaCardinal: Atom
  xaWindyXdndTargetProperty: Atom

  # XDnD atoms
  xaXdndTypeList: Atom
  xaXdndSelection: Atom
  xaXdndEnter: Atom
  xaXdndPosition: Atom
  xaXdndStatus: Atom
  xaXdndLeave: Atom
  xaXdndDrop: Atom
  xaXdndFinished: Atom
  xaXdndActionCopy: Atom
  xaXdndActionMove: Atom
  xaXdndActionLink: Atom
  xaXdndActionAsk: Atom
  xaXdndActionPrivate: Atom
  xaTextUriList: Atom
  xaTextPlain: Atom
  xaXdndAware: Atom

proc initConstants(display: Display) =
  xaNetWMState = display.XInternAtom("_NET_WM_STATE", 0)
  xaNetWMStateMaximizedHorz = display.XInternAtom("_NET_WM_STATE_MAXIMIZED_HORZ", 0)
  xaNetWMStateMaximizedVert = display.XInternAtom("_NET_WM_STATE_MAXIMIZED_VERT", 0)
  xaWMState = display.XInternAtom("WM_STATE", 0)
  xaNetWMStateHiden = display.XInternAtom("_NET_WM_STATE_HIDDEN", 0)
  xaNetWMStateFullscreen = display.XInternAtom("_NET_WM_STATE_FULLSCREEN", 0)
  xaNetWMName = display.XInternAtom("_NET_WM_NAME", 0)
  xaUTF8String = display.XInternAtom("UTF8_STRING", 0)
  xaNetWMIcon = display.XInternAtom("_NET_WM_ICON", 0)
  xaNetWMIconName = display.XInternAtom("_NET_WM_ICON_NAME", 0)
  xaWMDeleteWindow = display.XInternAtom("WM_DELETE_WINDOW", 0)
  xaNetWMSyncRequest = display.XInternAtom("_NET_WM_SYNC_REQUEST", 0)
  xaNetWMSyncRequestCounter = display.XInternAtom("_NET_WM_SYNC_REQUEST_COUNTER", 0)
  xaClipboard = display.XInternAtom("CLIPBOARD", 0)
  xaWindyClipboardTargetProperty = display.XInternAtom("windy_clipboardTargetProperty", 0)
  xaWindyXdndTargetProperty = display.XInternAtom("windy_xdndTargetProperty", 0)
  xaTargets = display.XInternAtom("TARGETS", 0)
  xaImagePng = display.XInternAtom("image/png", 0)
  xaIncremental = display.XInternAtom("INCR", 0)
  xaText = display.XInternAtom("TEXT", 0)
  xaCardinal = display.XInternAtom("CARDINAL", 0)

  # XDnD atoms
  xaXdndTypeList = display.XInternAtom("XdndTypeList", 0)
  xaXdndSelection = display.XInternAtom("XdndSelection", 0)
  xaXdndEnter = display.XInternAtom("XdndEnter", 0)
  xaXdndPosition = display.XInternAtom("XdndPosition", 0)
  xaXdndStatus = display.XInternAtom("XdndStatus", 0)
  xaXdndLeave = display.XInternAtom("XdndLeave", 0)
  xaXdndDrop = display.XInternAtom("XdndDrop", 0)
  xaXdndFinished = display.XInternAtom("XdndFinished", 0)
  xaXdndActionCopy = display.XInternAtom("XdndActionCopy", 0)
  xaXdndActionMove = display.XInternAtom("XdndActionMove", 0)
  xaXdndActionLink = display.XInternAtom("XdndActionLink", 0)
  xaXdndActionAsk = display.XInternAtom("XdndActionAsk", 0)
  xaXdndActionPrivate = display.XInternAtom("XdndActionPrivate", 0)
  xaTextUriList = display.XInternAtom("text/uri-list", 0)
  xaTextPlain = display.XInternAtom("text/plain", 0)
  xaXdndAware = display.XInternAtom("XdndAware", 0)

proc atomIfExist(name: string): Atom =
  display.XInternAtom(name, 1)

proc handleXError(d: Display, event: ptr XErrorEvent): cint {.cdecl.} =
  ## Reports X11 errors through Windy's exception type.
  raise WindyError.newException("Error dealing with X11: " &
      $event.errorCode.Status)

proc init =
  if initialized:
    return

  XSetErrorHandler handleXError

  display = XOpenDisplay(cstring(getEnv("DISPLAY")))
  if display == nil:
    raise WindyError.newException("Error opening X11 display, make sure the DISPLAY environment variable is set correctly")

  display.initConstants()
  initEventWait()

  var detectableRepeatSupported: cint
  discard XkbSetDetectableAutoRepeat(display, 1, detectableRepeatSupported.addr)

  wmForDecoratedKind =
    if (decoratedAtom = atomIfExist"_MOTIF_WM_HINTS"; decoratedAtom != 0):
      WmForDecoratedKind.motiv
    elif (decoratedAtom = atomIfExist"KWM_WIN_DECORATION"; decoratedAtom != 0):
      WmForDecoratedKind.kwm
    elif (decoratedAtom = atomIfExist"_WIN_HINTS"; decoratedAtom != 0):
      WmForDecoratedKind.other
    else:
      WmForDecoratedKind.unsupported

  initialized = true

proc property(
  window: XWindow,
  property: Atom
): tuple[kind: Atom, data: string] =
  var
    kind: Atom
    format: cint
    length: culong
    bytesAfter: culong
    data: cstring
  display.XGetWindowProperty(
    window,
    property,
    0,
    -1,
    false,
    0,
    kind.addr,
    format.addr,
    length.addr,
    bytesAfter.addr,
    data.addr
  )

  result.kind = kind

  let len = length.int * format.int div 8
  result.data = newString(len)
  if len != 0:
    copyMem(result.data[0].addr, data, len)

proc setProperty(
  window: XWindow, property: Atom, kind: Atom, format: cint, data: string
) =
  display.XChangeProperty(
    window,
    property,
    kind,
    format,
    pmReplace,
    data,
    data.len.cint div (format div 8)
  )

proc delProperty(window: XWindow, property: Atom) =
  display.XDeleteProperty(window, property)

proc asSeq(s: string, T: type = uint8): seq[T] =
  if s.len == 0:
    return
  result = newSeq[T]((s.len + T.sizeof - 1) div T.sizeof)
  copyMem(result[0].addr, s[0].unsafeaddr, s.len)

proc asString[T](x: seq[T]|HashSet[T]): string =
  result = newStringOfCap(x.len * T.sizeof)
  for v in x:
    for v in cast[array[T.sizeof, char]](v):
      result.add v

proc invert[T](x: var set[T], v: T) =
  if x.contains v:
    x.excl v
  else:
    x.incl v

proc send(a: XWindow, e: XEvent, mask: clong = NoEventMask, propagate = false) =
  display.XSendEvent(a, propagate, mask, e.unsafeAddr)

proc newClientMessage[T](
  window: XWindow,
  messageKind: Atom,
  data: openarray[T],
  serial: int = 0,
  sendEvent: bool = false
): XEvent =
  result.kind = xeClientMessage
  result.client.messageType = messageKind
  if data.len * T.sizeof > XClientMessageData.sizeof:
    raise WindyError.newException(&"To much data in client message (>{XClientMessageData.sizeof} bytes)")
  if data.len > 0:
    copyMem(result.client.data.addr, data[0].unsafeaddr, data.len * T.sizeof)
  result.client.format = case T.sizeof
    of 1: 8
    of 2: 16
    of 4: 32
    of 8: 32
    else: 8
  result.client.window = window
  result.client.display = display
  result.client.serial = serial.culong
  result.client.sendEvent = sendEvent

proc wmState(window: XWindow): HashSet[Atom] =
  window.property(xaNetWMState).data.asSeq(Atom).toHashSet

proc wmStateSend(window: XWindow, op: int, atom: Atom) =
  # op: 2 - switch, 1 - set true, 0 - set false
  display.defaultRootWindow.send(
    window.newClientMessage(xaNetWMState, [Atom op, atom]),
    SubstructureNotifyMask or SubstructureRedirectMask
  )

proc keysymToButton(sym: KeySym): Button =
  case sym
  of xk_shiftL: KeyLeftShift
  of xk_shiftR: KeyRightShift
  of xk_controlL: KeyLeftControl
  of xk_controlR: KeyRightControl
  of xk_bracketLeft: KeyLeftBracket
  of xk_bracketRight: KeyRightBracket
  of xk_altL: KeyLeftAlt
  of xk_altR: KeyRightAlt
  of xk_superL: KeyLeftSuper
  of xk_superR: KeyRightSuper
  of xk_menu: KeyMenu
  of xk_escape: KeyEscape
  of xk_semicolon: KeySemicolon
  of xk_slash: KeySlash
  of xk_equal: KeyEqual
  of xk_minus: KeyMinus
  of xk_comma: KeyComma
  of xk_period: KeyPeriod
  of xk_apostrophe: KeyApostrophe
  of xk_backslash: KeyBackslash
  of xk_grave: KeyBacktick
  of xk_space: KeySpace
  of xk_return: KeyEnter
  of xk_kpEnter: KeyEnter
  of xk_backspace: KeyBackspace
  of xk_tab: KeyTab
  of xk_prior: KeyPage_up
  of xk_next: KeyPage_down
  of xk_end: KeyEnd
  of xk_home: KeyHome
  of xk_insert: KeyInsert
  of xk_delete: KeyDelete
  of xk_kpAdd: NumpadAdd
  of xk_kpSubtract: NumpadSubtract
  of xk_kpMultiply: NumpadMultiply
  of xk_kpDivide: NumpadDivide
  of xk_capsLock: KeyCapsLock
  of xk_numLock: KeyNumLock
  of xk_scrollLock: KeyScrollLock
  of xk_print: KeyPrintScreen
  of xk_kpSeparator: NumpadDecimal
  of xk_pause: KeyPause
  of xk_f1: KeyF1
  of xk_f2: KeyF2
  of xk_f3: KeyF3
  of xk_f4: KeyF4
  of xk_f5: KeyF5
  of xk_f6: KeyF6
  of xk_f7: KeyF7
  of xk_f8: KeyF8
  of xk_f9: KeyF9
  of xk_f10: KeyF10
  of xk_f11: KeyF11
  of xk_f12: KeyF12
  of xk_left: KeyLeft
  of xk_right: KeyRight
  of xk_up: KeyUp
  of xk_down: KeyDown
  of xk_kpInsert: Numpad0
  of xk_kpEnd: Numpad1
  of xk_kpDown: Numpad2
  of xk_kpPagedown: Numpad3
  of xk_kpLeft: Numpad4
  of xk_kpBegin: Numpad5
  of xk_kpRight: Numpad6
  of xk_kpHome: Numpad7
  of xk_kpUp: Numpad8
  of xk_kpPageup: Numpad9
  of xk_a: KeyA
  of xk_b: KeyB
  of xk_c: KeyC
  of xk_d: KeyD
  of xk_e: KeyE
  of xk_f: KeyF
  of xk_g: KeyG
  of xk_h: KeyH
  of xk_i: KeyI
  of xk_j: KeyJ
  of xk_k: KeyK
  of xk_l: KeyL
  of xk_m: KeyM
  of xk_n: KeyN
  of xk_o: KeyO
  of xk_p: KeyP
  of xk_q: KeyQ
  of xk_r: KeyR
  of xk_s: KeyS
  of xk_t: KeyT
  of xk_u: KeyU
  of xk_v: KeyV
  of xk_w: KeyW
  of xk_x: KeyX
  of xk_y: KeyY
  of xk_z: KeyZ
  of xk_0: Key0
  of xk_1: Key1
  of xk_2: Key2
  of xk_3: Key3
  of xk_4: Key4
  of xk_5: Key5
  of xk_6: Key6
  of xk_7: Key7
  of xk_8: Key8
  of xk_9: Key9
  else: ButtonUnknown

proc queryKeyboardState(): set[0..255] =
  var r: array[32, char]
  display.XQueryKeymap(r)
  return cast[ptr set[0..255]](r.addr)[]

proc warpMouse(window: Window, pos: IVec2) =
  ## Tracks warps so their motion events do not become user input.
  window.warpPos = pos
  window.warpSerial = display.XNextRequest()
  window.warpPending = true
  display.XWarpPointer(
    0,
    window.handle,
    0,
    0,
    0,
    0,
    pos.x,
    pos.y
  )
  display.XFlush()

proc releaseMouse*(window: Window) =
  ## Shows the cursor and restores normal absolute mouse tracking.
  if not window.mouseCaptured:
    return
  window.mouseCaptured = false
  display.XUngrabPointer(CurrentTime)
  window.warpMouse(window.restorePos)
  window.mouseSerial = window.warpSerial
  window.mousePos = window.restorePos
  window.mousePrevPos = window.restorePos

proc destroy(window: Window) =
  ## Releases native resources and any active pointer grab.
  if window.closed:
    return
  window.releaseMouse()
  if window.ctx != nil:
    if glXGetCurrentContext() == window.ctx:
      display.glXMakeCurrent(0.Drawable, nil)
    display.glXDestroyContext(window.ctx)
    window.ctx = nil
  if window.ic != nil:
    XDestroyIC(window.ic)
  if window.im != nil:
    XCloseIM(window.im)
  if window.gc != nil:
    display.XFreeGC(window.gc)
  if window.handle != 0:
    display.XDestroyWindow(window.handle)
  if window.colormap != 0:
    display.XFreeColormap(window.colormap)
  if window.xSyncCounter.int != 0:
    display.XSyncDestroyCounter(window.xSyncCounter)
  wasMoved window[]
  window.closed = true

proc closed*(window: Window): bool = window.closed

proc close*(window: Window) =
  window.onTextInput = nil
  window.onTextEdit = nil
  window.onFileDropPaths = nil
  window.onFileDrop = nil
  destroy window

proc hasGpuPixelContext*(window: Window): bool =
  ## True when GPU pixels were opted in, a GLX context is present, and the window is open.
  window != nil and window.gpuPixelOptIn and window.ctx != nil and not window.closed

proc gpuPixelVsync*(window: Window): bool =
  ## True only if opt-in GPU vsync was successfully configured.
  window != nil and not window.closed and window.gpuPixelVsyncState

proc makeContextCurrent*(window: Window) =
  display.glXMakeCurrent(window.handle, window.ctx)

proc swapBuffers*(window: Window) =
  display.glXSwapBuffers(window.handle)

template blockUntil(expression: untyped) {.dirty.} =
  ## In X11 many properties are async, you change them and then it takes
  ## time for them to take effect. This is different from Win/Mac. This
  ## waits till property changes before continueing to mach behavior.
  ## It will stop waiting eventually though and just return.
  let start = epochTime()
  while true:
    if expression:
      break
    if epochTime() - start > 0.500:
      # We could throw exception here, Chrome + GLFW do not though,
      # and just let it slide, giving it kind of best effort.
      break
    sleep(1)

proc visible*(window: Window): bool =
  var
    attributes: XWindowAttributes
  display.XGetWindowAttributes(window.handle, attributes.addr)
  return attributes.map_state == IsViewable

proc `visible=`*(window: Window, v: bool) =
  if v:
    display.XMapWindow(window.handle)
  else:
    window.releaseMouse()
    display.XUnmapWindow(window.handle)
  blockUntil(window.visible == v)

proc pos*(window: Window): IVec2 =
  var
    child: XWindow
  display.XTranslateCoordinates(
    window.handle,
    display.defaultRootWindow,
    0,
    0,
    result.x.addr,
    result.y.addr,
    child.addr
  )

proc borderSize(window: Window): IVec2 =
  # Figure out the chrome size of the window.
  let originalValue = window.pos
  display.XMoveWindow(window.handle, 100, 100)
  blockUntil(originalValue != window.pos)
  return window.pos - ivec2(100, 100)

proc `pos=`*(window: Window, v: IVec2) =
  let v = v - window.borderSize()
  let originalValue = window.pos
  if originalValue == v:
    return
  display.XMoveWindow(window.handle, v.x, v.y)
  blockUntil(originalValue != window.pos)

proc size*(window: Window): IVec2 =
  var
    attributes: XWindowAttributes
  display.XGetWindowAttributes(window.handle, attributes.addr)
  return attributes.size

proc framebufferSize*(window: Window): IVec2 =
  window.size

proc `size=`*(window: Window, v: IVec2) =
  let originalValue = window.size
  if originalValue == v:
    return

  # Its important to swap buffers so that openGL viewport updates.
  window.swapBuffers()
  # TODO: for some reason Chrome GLFW just do display.XFlush() and its enough?
  display.XResizeWindow(window.handle, v.x.uint32, v.y.uint32)

  blockUntil(originalValue != window.size)

proc centerWindow*(window: Window) =
  ## Calculate centered position for a window on the primary screen.
  var rootAttrs: XWindowAttributes
  display.XGetWindowAttributes(display.defaultRootWindow, rootAttrs.addr)
  let
    screenWidth = rootAttrs.size.x.int
    screenHeight = rootAttrs.size.y.int
    windowSize = window.size
    # Calculate center position.
    x = (screenWidth - windowSize.x) div 2
    y = (screenHeight - windowSize.y) div 2
  window.pos = ivec2(x.int32, y.int32)

proc maximized*(window: Window): bool =
  let wmState = window.handle.wmState
  return xaNetWMStateMaximizedHorz in wmState and
    xaNetWMStateMaximizedVert in wmState

proc `maximized=`*(window: Window, v: bool) =
  window.handle.wmStateSend(v.int, xaNetWMStateMaximizedHorz)
  window.handle.wmStateSend(v.int, xaNetWMStateMaximizedVert)
  blockUntil(window.maximized == v)

proc minimized*(window: Window): bool =
  let wState = window.handle.property(xaWMState).data.asSeq(int32)
  return wState.len >= 1 and wState[0] == 3 or
    xaNetWMStateHiden in window.handle.wmState

proc `minimized=`*(window: Window, v: bool) =
  if v:
    display.XIconifyWindow(window.handle, display.defaultScreen)
  else:
    display.XRaiseWindow(window.handle)
  blockUntil(window.minimized == v)

proc focused*(window: Window): bool =
  return window.innerFocused

proc focus*(window: Window) =
  display.XSetInputFocus(window.handle, rtNone)

proc fullscreen*(window: Window): bool =
  xaNetWMStateFullscreen in window.handle.wmState

proc `fullscreen=`*(window: Window, v: bool) =
  window.handle.wmStateSend(v.int, xaNetWMStateFullscreen)
  blockUntil(window.fullscreen == v)

proc style*(window: Window): WindowStyle =
  if window.innerDecorated:
    var hints: XSizeHints
    display.XGetNormalHints(window.handle, hints.addr)
    if (hints.flags and 0b110000) == 0b110000:
      WindowStyle.Decorated
    else:
      WindowStyle.DecoratedResizable
  else:
    WindowStyle.Undecorated

proc `style=`*(window: Window, v: WindowStyle) =
  if window.fullscreen:
    return

  let currentStyle = window.style
  if currentStyle == v:
    return

  template addDecorations() {.dirty.} =
    window.innerDecorated = true
    case wmForDecoratedKind
    of WmForDecoratedKind.motiv,
        WmForDecoratedKind.kwm,
        WmForDecoratedKind.other:
      window.handle.delProperty(decoratedAtom)

      display.XSetTransientForHint(window.handle, 0)
      if window.visible:
        # "reopen" window
        display.XUnmapWindow(window.handle)
        display.XMapWindow(window.handle)

      window.size = size # restore window size
    else:
      discard

  case v
  of WindowStyle.Undecorated, WindowStyle.Transparent:
    window.innerDecorated = false
    let size = window.size # save current window size

    case wmForDecoratedKind
    of WmForDecoratedKind.motiv:
      window.handle.setProperty(
        decoratedAtom, decoratedAtom, 32, @[1 shl 1, 0, 0, 0, 0].asString
      )
    of WmForDecoratedKind.kwm, WmForDecoratedKind.other:
      window.handle.setProperty(
        decoratedAtom, decoratedAtom, 32, @[0'i32].asString
      )
    else:
      return

    display.XSetTransientForHint(window.handle, display.defaultRootWindow)
    if window.visible:
      # "reopen" window
      display.XUnmapWindow(window.handle)
      display.XMapWindow(window.handle)

    window.size = size # restore window size

  of WindowStyle.Decorated:
    let size = window.size

    if currentStyle == WindowStyle.Undecorated:
      addDecorations()

    # make window unresizable
    var hints = XSizeHints(
      flags: 0b110000,
      minSize: size,
      maxSize: size
    )
    display.XSetNormalHints(window.handle, hints.addr)

  of WindowStyle.DecoratedResizable:
    let size = window.size

    if currentStyle == WindowStyle.Undecorated:
      addDecorations()

    # make window resizable
    var hints = XSizeHints(flags: 0)
    display.XSetNormalHints(window.handle, hints.addr)

proc title*(window: Window): string =
  window.handle.property(xaNetWMName).data

proc `title=`*(window: Window, v: string) =
  window.handle.setProperty(xaNetWMName, xaUTF8String, 8, v)
  window.handle.setProperty(xaNetWMIconName, xaUTF8String, 8, v)
  display.Xutf8SetWMProperties(window.handle, v, v, nil, 0, nil, nil, nil)

proc contentScale*(window: Window): float32 =
  const defaultScreenDpi = 96.0

  # Prefer using DPI from Xft.dpi resource for user scaling.
  let xftDpi = display.XGetDefault("Xft", "dpi")
  if xftDpi != nil:
    try:
      let dpi = parseFloat($xftDpi)
      if dpi > 0:
        return dpi / defaultScreenDpi
    except ValueError:
      discard

  # otherwise assume no scaling.
  return 1.0

proc runeInputEnabled*(window: Window): bool =
  window.state.runeInputEnabled

proc `runeInputEnabled=`*(window: Window, v: bool) =
  window.state.runeInputEnabled = v

proc cursor*(window: Window): common.Cursor =
  window.state.cursor

proc applyCursor(window: Window) =
  # Minimal mapping using Xlib font cursors.
  # Values are standard XC_* constants from cursorfont.h.
  # We inline the numeric constants to avoid adding another header.
  const
    XC_left_ptr = 68'u32
    XC_hand2 = 60'u32
    XC_xterm = 152'u32
    XC_crosshair = 34'u32
    XC_fleur = 52'u32
    XC_left_side = 70'u32
    XC_right_side = 96'u32
    XC_top_side = 138'u32
    XC_bottom_side = 16'u32
    XC_sb_h_double_arrow = 108'u32
    XC_sb_v_double_arrow = 116'u32
    XC_X_cursor = 0'u32
    XC_watch = 150'u32

  if window.state.cursor.kind == CustomCursor:
    # Create custom cursor from image using Xcursor library.
    let img = window.state.cursor.image
    let xcImage = XcursorImageCreate(img.width.cint, img.height.cint)

    if xcImage != nil:
      xcImage.xhot = window.state.cursor.hotspot.x.uint32
      xcImage.yhot = window.state.cursor.hotspot.y.uint32
      xcImage.size = max(img.width, img.height).uint32

      # Convert RGBA pixel data to ARGB format expected by Xcursor.
      for y in 0..<img.height:
        for x in 0..<img.width:
          let
            idx = y * img.width + x
            pixel = img.data[idx]
            # Xcursor uses ARGB format (alpha in high byte).
            argbPixel =
              (pixel.a.uint32 shl 24) or
              (pixel.r.uint32 shl 16) or
              (pixel.g.uint32 shl 8) or
              pixel.b.uint32
          cast[ptr UncheckedArray[XcursorPixel]](xcImage.pixels)[idx] = argbPixel

      let cursor = XcursorImageLoadCursor(display, xcImage)
      display.XDefineCursor(window.handle, cursor)
      XcursorImageDestroy(xcImage)
      display.XFlush()
      return

  # Use font cursors for standard cursor types.
  let shape: cuint = case window.state.cursor.kind
    of ArrowCursor: XC_left_ptr
    of PointerCursor: XC_hand2
    of IBeamCursor: XC_xterm
    of CrosshairCursor: XC_crosshair
    of ClosedHandCursor: XC_fleur      # approximate
    of OpenHandCursor: XC_fleur        # approximate
    of ResizeLeftCursor: XC_left_side
    of ResizeRightCursor: XC_right_side
    of ResizeLeftRightCursor: XC_sb_h_double_arrow
    of ResizeUpCursor: XC_top_side
    of ResizeDownCursor: XC_bottom_side
    of ResizeUpDownCursor: XC_sb_v_double_arrow
    of OperationNotAllowedCursor: XC_X_cursor
    of WaitCursor: XC_watch
    of CustomCursor: XC_left_ptr  # Unused, see custom cursor above.

  let c = display.XCreateFontCursor(shape)
  display.XDefineCursor(window.handle, c)
  display.XFlush()

proc `cursor=`*(window: Window, v: common.Cursor) =
  window.state.cursor = v
  window.applyCursor()

proc hasGlxExtension(name: string): bool =
  ## True when the GLX server advertises this exact extension name.
  let raw = display.glXQueryExtensionsString(display.defaultScreen)
  if raw == nil:
    return false
  for part in split($raw):
    if part == name:
      return true

proc createContext(
  style: WindowStyle,
  openglVersion: OpenGLVersion,
  msaa: MSAA,
  depthBits, stencilBits: int
): tuple[visual: XVisualInfo, context: GlxContext] =
  ## Chooses a matching visual and creates the requested OpenGL context.
  let
    extensions = strutils.splitWhitespace(
      $display.glXQueryExtensionsString(display.defaultScreen)
    )
    create = cast[GlxCreateContextAttribsProc](
      glXGetProcAddressARB("glXCreateContextAttribsARB")
    )
  if "GLX_ARB_create_context" notin extensions or create == nil:
    raise WindyError.newException("GLX_ARB_create_context is not supported")
  if openglVersion >= OpenGL3Dot2 and
    "GLX_ARB_create_context_profile" notin extensions:
      raise WindyError.newException("OpenGL core profiles are not supported")

  var
    attributes = [
      GlxXRenderable, 1,
      GlxDrawableType, GlxWindowBit,
      GlxRenderType, GlxRgbaBit,
      GlxXVisualType, GlxTrueColor,
      GlxDoublebuffer, 1,
      GlxRedSize, 8,
      GlxGreenSize, 8,
      GlxBlueSize, 8,
      GlxAlphaSize, 8,
      GlxDepthSize, depthBits.cint,
      GlxStencilSize, stencilBits.cint,
      GlxSampleBuffers, cint(msaa != msaaDisabled),
      GlxSamples, msaa.cint,
      0
    ]
    count: cint
  let configs = display.glXChooseFBConfig(
    display.defaultScreen,
    attributes[0].addr,
    count.addr
  )
  if configs == nil:
    raise WindyError.newException("No matching OpenGL framebuffer configuration")
  defer:
    XFree(configs)

  var config: GlxFbConfig
  for i in 0 ..< count:
    let visual = display.glXGetVisualFromFBConfig(configs[i])
    if visual == nil:
      continue
    let suitable = style != Transparent or visual.depth == 32
    if suitable:
      result.visual = visual[]
      config = configs[i]
    XFree(visual)
    if suitable:
      break
  if config == nil:
    raise WindyError.newException("No matching OpenGL window visual")

  var contextAttributes = @[
    GlxContextMajorVersion, openglVersion.major.cint,
    GlxContextMinorVersion, openglVersion.minor.cint
  ]
  if openglVersion >= OpenGL3Dot2:
    contextAttributes.add [GlxContextProfileMask, GlxContextCoreProfileBit]
  contextAttributes.add 0

  proc handleContextError(d: Display, event: ptr XErrorEvent): cint {.cdecl.} =
    ## Records context creation errors without unwinding through Xlib.
    contextError = true

  display.XSync()
  let previousHandler = XSetErrorHandler(handleContextError)
  defer:
    XSetErrorHandler(previousHandler)
  contextError = false
  result.context = create(
    display,
    config,
    nil,
    1,
    contextAttributes[0].addr
  )
  display.XSync()
  if contextError or result.context == nil:
    if result.context != nil:
      display.glXDestroyContext(result.context)
    raise WindyError.newException(
      "Unable to create OpenGL " & $openglVersion.major & "." &
      $openglVersion.minor & " context"
    )

proc newWindow*(
  title: string,
  size: IVec2,
  style = DecoratedResizable,
  visible = true,
  vsync = true,
  openglVersion = OpenGL4Dot1,
  msaa = msaaDisabled,
  depthBits = 24,
  stencilBits = 8,
  linuxOptions = LinuxWindowOptions()
): Window =
  ## Creates a new window and initializes Windy if needed.
  init()
  result = Window()
  result.innerDecorated = true
  result.state.runeInputEnabled = true
  result.gpuPixelOptIn = linuxOptions.gpuPixels
  try:
    let root = display.defaultRootWindow

    var vi: XVisualInfo
    if linuxOptions.gpuPixels:
      let vis =
        if style == Transparent:
          var attribList = [
            GlxRgba, GlxDoublebuffer, GlxAlphaSize, 8'i32,
            GlxRedSize, 8'i32, GlxGreenSize, 8'i32, GlxBlueSize, 8'i32,
            GlxDepthSize, 0'i32, GlxStencilSize, 0'i32,
            GlxSampleBuffers, 0'i32, 0'i32
          ]
          display.glXChooseVisual(display.defaultScreen, attribList[0].addr)
        else:
          var attribList = [
            GlxRgba, GlxDoublebuffer,
            GlxRedSize, 8'i32, GlxGreenSize, 8'i32, GlxBlueSize, 8'i32,
            GlxDepthSize, 0'i32, GlxStencilSize, 0'i32,
            GlxSampleBuffers, 0'i32, 0'i32
          ]
          display.glXChooseVisual(display.defaultScreen, attribList[0].addr)
      if vis == nil:
        if style == Transparent:
          raise WindyError.newException("Transparent GPU pixel windows are not supported")
        raise WindyError.newException("Error choosing OpenGL visual")
      vi = vis[]
      XFree(vis)
      if style == Transparent and vi.depth < 32:
        raise WindyError.newException("Transparent GPU pixel windows are not supported")
    elif not defined(useCpu):
      let graphics = createContext(style, openglVersion, msaa, depthBits, stencilBits)
      vi = graphics.visual
      result.ctx = graphics.context
    elif style == Transparent:
      display.XMatchVisualInfo(display.defaultScreen, 32, TrueColor, vi.addr)
    else:
      display.XMatchVisualInfo(display.defaultScreen, 24, TrueColor, vi.addr)
      # strangely, glx returns nil when -d:danger
      # var attribList = [GlxRgba, GlxDepthSize, 24, GlxDoublebuffer]
      # vi = display.glXChooseVisual(display.defaultScreen, attribList[0].addr)[]

    result.colormap = display.XCreateColormap(root, vi.visual, AllocNone)
    var swa = XSetWindowAttributes(colormap: result.colormap)

    result.handle = display.XCreateWindow(
      root,
      0, 0,
      size.x.cuint, size.y.cuint,
      0,
      vi.depth.cuint,
      InputOutput,
      vi.visual,
      CwColormap or CwEventMask or CwBorderPixel,
      swa.addr
    )

    display.XSelectInput(
      result.handle,
      ExposureMask or
      KeyPressMask or
      KeyReleaseMask or
      PointerMotionMask or
      ButtonPressMask or
      ButtonReleaseMask or
      StructureNotifyMask or
      EnterWindowMask or
      LeaveWindowMask or
      FocusChangeMask or
      PropertyChangeMask
    )

    var wmProtocols = [xaWMDeleteWindow, xaNetWMSyncRequest]
    display.XSetWMProtocols(
      result.handle, wmProtocols[0].addr, cint wmProtocols.len
    )

    result.im = display.XOpenIM
    result.ic = result.im.XCreateIC(
      "clientWindow",
      result.handle,
      "focusWindow",
      result.handle,
      "inputStyle",
      XimPreeditNothing or XimStatusNothing,
      nil
    )

    var gcv: XGCValues
    result.gc = display.XCreateGC(result.handle, GCForeground or GCBackground, gcv.addr)

    if linuxOptions.gpuPixels:
      # The pixel shaders use a compatibility context.
      result.ctx = display.glXCreateContext(vi.addr, nil, 1)
      if result.ctx == nil:
        raise WindyError.newException("Error creating OpenGL context")

    result.title = title

    # Set a default cursor
    result.state.cursor = common.Cursor(kind: ArrowCursor)
    result.applyCursor()

    # Enable XDnD awareness (version 5)
    const xdndVersion = 5'u32
    result.handle.setProperty(xaXdndAware, xaCardinal, 32, @[xdndVersion].asString)

    if linuxOptions.gpuPixels:
      makeContextCurrent result
      let interval = if vsync: 1'i32 else: 0'i32
      var configured = false
      if hasGlxExtension("GLX_EXT_swap_control"):
        display.glXSwapIntervalEXT(result.handle, interval)
        configured = true
      elif hasGlxExtension("GLX_MESA_swap_control"):
        if glXSwapIntervalMESA(interval.cuint) == 0:
          configured = true
      elif vsync and hasGlxExtension("GLX_SGI_swap_control"):
        if glXSwapIntervalSGI(interval) == 0:
          configured = true
      if vsync and not configured:
        raise WindyError.newException("VSync is not supported")
      result.gpuPixelVsyncState = vsync and configured
    elif not defined(useCpu):
      makeContextCurrent result
      if vsync:
        if glXSwapIntervalEXT != nil:
          display.glXSwapIntervalEXT(result.handle, 1)
        elif glXSwapIntervalMESA != nil:
          discard glXSwapIntervalMESA(1)
        elif glXSwapIntervalSGI != nil:
          discard glXSwapIntervalSGI(1)
        else:
          raise WindyError.newException("VSync is not supported")
    if visible:
      result.visible = true

    block xsync:
      var vEv, vEr: cint
      if display.XSyncQueryExtension(vEv.addr, vEr.addr):
        var vMaj, vMin: cint
        display.XSyncInitialize(vMaj.addr, vMin.addr)
        result.xSyncCounter = display.XSyncCreateCounter(XSyncValue())
        result.handle.setProperty(
          xaNetWMSyncRequestCounter,
          xaCardinal,
          32,
          @[result.xSyncCounter].asString
        )

    result.style = style

    windows.add result
  except CatchableError:
    destroy result
    raise

proc completeResize(window: Window) =
  ## Acknowledges a configured resize after its matching frame has been drawn.
  if window.syncState == SyncConfigured:
    display.XSyncSetCounter(window.xSyncCounter, window.lastSync)
    window.syncState = SyncIdle

proc pollEvents(window: Window) =

  # Clear all per-frame data
  window.perFrame = PerFrame()
  window.buttonPressed = {}
  window.buttonReleased = {}
  window.completeResize()

  var ev: XEvent

  proc checkEvent(
    d: Display,
    event: ptr XEvent,
    userData: pointer
  ): cint {.cdecl.} =
    cint(event.any.window == cast[Window](userData).handle)

  template pushButtonEvent(
    button: Button,
    press: bool = ev.kind == xeButtonPress
  ) =
    if press:
      window.buttonDown.incl button
      window.buttonPressed.incl button
      window.buttonClicking.incl button
      window.buttonToggle.invert button
      if window.onButtonPress != nil:
        window.onButtonPress(button)
    else:
      window.buttonDown.excl button
      window.buttonReleased.incl button
      if window.onButtonRelease != nil:
        window.onButtonRelease(button)

  proc handleRune(window: Window, rune: Rune) =
    handleRuneTemplate()

  while true:
    if display.XCheckIfEvent(ev.addr, checkEvent, cast[pointer](window)) == 0:
      if window.syncState == SyncRequested and
        epochTime() < window.syncDeadline:
          # The window manager sends the ConfigureNotify right after the sync
          # request. Wait for it so the next frame is already the new size.
          sleep(1)
          continue
      break

    case ev.kind

    of xeClientMessage:
      if ev.client.data.l[0] == xaWMDeleteWindow.clong:
        window.closeRequested = true
        if window.onCloseRequest != nil:
          window.onCloseRequest()
        return # end polling events immediently

      elif ev.client.data.l[0] == xaNetWMSyncRequest.clong:
        window.lastSync = XSyncValue(
          lo: cast[uint32](ev.client.data.l[2]),
          hi: cast[int32](ev.client.data.l[3])
        )
        window.syncState = SyncRequested
        window.syncDeadline = epochTime() + syncConfigureTimeout

      elif ev.client.messageType == xaXdndEnter:
        # XDnD drag entered.
        window.xdndSource = cast[XWindow](ev.client.data.l[0])
        window.xdndVersion = (ev.client.data.l[1] shr 24).int32
        window.xdndFormat = 0

        if window.xdndVersion > 5:
          continue

        var formats: seq[Atom]

        # Try to get the full type list from source window.
        let prop = window.xdndSource.property(xaXdndTypeList)
        if prop.data.len > 0:
          formats = prop.data.asSeq(Atom)
        else:
          # Fall back to formats from client message data.
          for i in 2..4:
            if ev.client.data.l[i] != 0:
              formats.add(cast[Atom](ev.client.data.l[i]))

        # Look for text/uri-list or text/plain formats.
        for fmt in formats:
          if fmt == xaTextUriList or fmt == xaTextPlain:
            window.xdndFormat = fmt
            break

        # If no standard format found, request text/uri-list anyway.
        # Many file managers respond to it even if not advertised.
        if window.xdndFormat == 0:
          window.xdndFormat = xaTextUriList

      elif ev.client.messageType == xaXdndPosition:
        # XDnD position update.
        if window.xdndVersion > 5:
          continue

        var
          child: XWindow
          position: IVec2
        let packed = ev.client.data.l[2].uint32
        display.XTranslateCoordinates(
          display.defaultRootWindow,
          window.handle,
          cast[int16](packed shr 16).int32,
          cast[int16](packed and 0xffff).int32,
          position.x.addr,
          position.y.addr,
          child.addr
        )
        window.mousePos = position
        window.mousePrevPos = position

        # Send status back to source.
        let acceptFlag: clong = if window.xdndFormat != 0: 1 else: 0
        let action: clong = if window.xdndVersion >= 2 and window.xdndFormat != 0: cast[clong](xaXdndActionCopy) else: 0
        let reply = window.xdndSource.newClientMessage(xaXdndStatus, [
          cast[clong](window.handle),
          acceptFlag,
          0.clong, 0.clong,
          action
        ])
        window.xdndSource.send(reply)
        display.XFlush()

      elif ev.client.messageType == xaXdndLeave:
        # XDnD drag left
        window.xdndSource = 0
        window.xdndVersion = 0
        window.xdndFormat = 0

      elif ev.client.messageType == xaXdndDrop:
        if window.xdndVersion > 5 or window.xdndFormat == 0:
          # Send finished message if we can't handle it.
          if window.xdndVersion >= 2:
            let reply = window.xdndSource.newClientMessage(xaXdndFinished, [
              cast[clong](window.handle),
              0.clong,
              0.clong
            ])
            window.xdndSource.send(reply)
          window.xdndSource = 0
          window.xdndVersion = 0
          window.xdndFormat = 0
          continue

        # Request the selection data.
        let time: int32 = if window.xdndVersion >= 1: ev.client.data.l[2].int32 else: CurrentTime
        display.XConvertSelection(
          xaXdndSelection,
          window.xdndFormat,
          xaWindyXdndTargetProperty,
          window.handle,
          time
        )
        display.XFlush()

    of xeFocusIn:
      if ev.focus.mode in [NotifyGrab, NotifyUngrab]:
        continue
      if window.innerFocused:
        return # was duplicated
      window.innerFocused = true

      if window.ic != nil:
        XSetICFocus window.ic

      # press currently pressed keys
      for k in queryKeyboardState().mapit(
          keysymToButton display.XKeycodeToKeysym(it.char, 0
        )):
        if k == ButtonUnknown:
          continue
        pushButtonEvent(k, true)

      if window.onFocusChange != nil:
        window.onFocusChange()

    of xeFocusOut:
      if ev.focus.mode in [NotifyGrab, NotifyUngrab]:
        continue
      window.releaseMouse()
      if not window.innerFocused:
        return # was duplicated
      window.innerFocused = false

      if window.ic != nil:
        XUnsetICFocus window.ic

      # release currently pressed keys
      let bd = window.buttonDown
      window.buttonDown = {}
      for k in bd:
        pushButtonEvent(k.Button, false)

      if window.onFocusChange != nil:
        window.onFocusChange()

    of xeConfigure:
      let pos = window.pos
      if pos != window.prevPos:
        window.prevPos = pos
        if window.onMove != nil:
          window.onMove()

      if ev.configure.size != window.prevSize:
        window.prevSize = ev.configure.size
        if window.onResize != nil:
          window.onResize()
        if window.onFrame != nil:
          window.onFrame()

      if window.syncState == SyncRequested:
        window.syncState = SyncConfigured

    of xeUnmap:
      window.releaseMouse()

    of xeMotion:
      if ev.motion.serial < window.mouseSerial:
        continue
      if window.warpPending and ev.motion.serial >= window.warpSerial:
        window.warpPending = false
        window.capturePos = window.warpPos
        if not window.mouseCaptured:
          window.mousePos = window.warpPos
          window.mousePrevPos = window.warpPos
        if ev.motion.pos == window.warpPos:
          continue
      window.mousePrevPos = window.mousePos
      if window.mouseCaptured:
        window.mousePos += ev.motion.pos - window.capturePos
        window.capturePos = ev.motion.pos
      else:
        window.mousePos = ev.motion.pos
      window.state.mouseInside = true
      window.perFrame.mouseDelta += window.mousePos - window.mousePrevPos
      if (window.mousePos - window.lastClickPosition).vec2.length > multiClickRadius:
        window.buttonClicking = {}
        window.clickSeqLen = 0
      if window.onMouseMove != nil:
        window.onMouseMove()

    of xeEnter:
      if ev.crossing.mode == 0:
        window.state.mouseInside = true
    of xeLeave:
      if ev.crossing.mode == 0:
        window.state.mouseInside = false

    of xeButtonPress, xeButtonRelease:

      template pushScrollEvent(delta: Vec2) =
        if ev.kind == xeButtonPress:
          window.perFrame.scrollDelta += delta
          if window.onScroll != nil:
            window.onScroll()

      let
        now = getTime()
        isDblclk = now - window.lastClickTime <= multiClickInterval
      window.lastClickTime = now
      window.lastClickPosition = window.mousePos

      case ev.button.button
      of 1:
        pushButtonEvent(MouseLeft)

        if ev.kind == xeButtonRelease and MouseLeft in window.buttonClicking and isDblclk:
          inc window.clickSeqLen
          if window.clickSeqLen >= 2:
            pushButtonEvent(DoubleClick, true)  # Send as press event first
            pushButtonEvent(DoubleClick, false) # Then send as release event
          if window.clickSeqLen >= 3:
            pushButtonEvent(TripleClick, true)
            pushButtonEvent(TripleClick, false)
          if window.clickSeqLen >= 4:
            pushButtonEvent(QuadrupleClick, true)
            pushButtonEvent(QuadrupleClick, false)

      of 2: pushButtonEvent(MouseMiddle)
      of 3: pushButtonEvent(MouseRight)
      of 8: pushButtonEvent(MouseButton4)
      of 9: pushButtonEvent(MouseButton5)

      of 4: pushScrollEvent(vec2(0, -10.0)) # scroll up
      of 5: pushScrollEvent(vec2(0, 10.0)) # scroll down
      of 6: pushScrollEvent(vec2(-10.0, 0)) # scroll left
      of 7: pushScrollEvent(vec2(10.0, 0)) # scroll right
      else: discard

      if not isDblclk:
        window.clickSeqLen = 0

    of xeKeyPress, xeKeyRelease:
      var key = ButtonUnknown
      var i = 0
      while i < 4 and key == ButtonUnknown:
        key = keysymToButton(XLookupKeysym(ev.key.addr, i.cint))
        inc i
      if key != ButtonUnknown:
        pushButtonEvent(key, ev.kind == xeKeyPress)

      # handle text input
      if window.state.runeInputEnabled and
        ev.kind == xeKeyPress and
        window.ic != nil and
        (ev.key.state and ControlMask) == 0:
          var
            status: cint
            s = newString(16)
          s.setLen(window.ic.Xutf8LookupString(
            ev.key.addr, s.cstring, 16, nil, status.addr
          ))
          if status == XLookupChars or status == XLookupBoth:
            for rune in s.runes:
              window.handleRune(rune)

    of xeSelection:
      # Handle XDnD selection data.
      if ev.selection.property == xaWindyXdndTargetProperty:
        let prop = window.handle.property(xaWindyXdndTargetProperty)
        var paths: seq[string]
        if prop.data.len > 0:
          # Parse URI list (files separated by newlines).
          let uriList = prop.data
          for line in uriList.splitLines():
            if line.len > 0 and line.startsWith("file://"):
              let location = parseUri(line)
              if location.hostname.len == 0 or location.hostname == "localhost":
                paths.add(decodeUrl(location.path, decodePlus = false))

        # Finish the native transfer before callbacks can close the window.
        window.handle.delProperty(xaWindyXdndTargetProperty)

        # Send finished message.
        if window.xdndVersion >= 2:
          let reply = window.xdndSource.newClientMessage(xaXdndFinished, [
            cast[clong](window.handle),
            1.clong,  # Data received successfully
            cast[clong](xaXdndActionCopy)
          ])
          window.xdndSource.send(reply)
          display.XFlush()

        # Reset XDnD state.
        window.xdndSource = 0
        window.xdndVersion = 0
        window.xdndFormat = 0

        if paths.len > 0 and window.onFileDropPaths != nil:
          window.onFileDropPaths(paths)
        elif window.onFileDrop != nil:
          for path in paths:
            if window.closed or window.onFileDrop == nil:
              break
            var content = ""
            try:
              content = readFile(path)
            except IOError, OSError:
              discard
            window.onFileDrop(path, content)
        if window.closed:
          return

    else:
      discard

  if window.mouseCaptured and not window.warpPending:
    let center = window.size div 2
    if window.capturePos != center:
      window.warpMouse(center)

proc mousePos*(window: Window): IVec2 =
  window.mousePos

proc mouseInside*(window: Window): bool =
  ## True while the cursor is over this window's content.
  window.state.mouseInside

proc mousePrevPos*(window: Window): IVec2 =
  window.mousePrevPos

proc mouseDelta*(window: Window): IVec2 =
  window.perFrame.mouseDelta

proc mouseCaptured*(window: Window): bool =
  ## Returns true when the mouse is captured for relative look.
  window.mouseCaptured

proc captureMouse*(window: Window) =
  ## Hides and confines the cursor and reports relative mouse deltas.
  if window.mouseCaptured:
    return
  if window.closed:
    raise newException(WindyError, "Cannot capture a closed window")
  for other in windows:
    if other.mouseCaptured:
      raise newException(WindyError, "Another window has captured the mouse")
  var
    root, child: XWindow
    rootPos, pos: IVec2
    mask: cuint
  if display.XQueryPointer(
    window.handle,
    root.addr,
    child.addr,
    rootPos.x.addr,
    rootPos.y.addr,
    pos.x.addr,
    pos.y.addr,
    mask.addr
  ) == 0:
    raise newException(WindyError, "Mouse is on a different X11 screen")
  let image = XcursorImageCreate(1, 1)
  if image == nil:
    raise newException(WindyError, "Unable to create an invisible cursor")
  defer:
    XcursorImageDestroy(image)
  image.pixels[] = 0
  image.xhot = 0
  image.yhot = 0
  let cursor = XcursorImageLoadCursor(display, image)
  if cursor == 0:
    raise newException(WindyError, "Unable to load an invisible cursor")
  defer:
    display.XFreeCursor(cursor)
  let status = display.XGrabPointer(
    window.handle,
    0,
    (PointerMotionMask or ButtonPressMask or ButtonReleaseMask).cuint,
    GrabModeAsync,
    GrabModeAsync,
    window.handle,
    cursor,
    CurrentTime
  )
  case status
  of GrabSuccess:
    discard
  of AlreadyGrabbed:
    raise newException(WindyError, "Mouse is grabbed by another application")
  of GrabNotViewable:
    raise newException(WindyError, "Cannot capture an unmapped window")
  of GrabFrozen:
    raise newException(WindyError, "Mouse is frozen by another application")
  else:
    raise newException(WindyError, "Unable to grab the X11 mouse pointer")
  window.mouseCaptured = true
  window.restorePos = pos
  window.capturePos = pos
  window.mousePos = pos
  window.mousePrevPos = pos
  window.warpMouse(window.size div 2)
  window.mouseSerial = window.warpSerial

proc scrollDelta*(window: Window): Vec2 =
  window.perFrame.scrollDelta

proc buttonDown*(window: Window): ButtonView =
  ButtonView window.buttonDown

proc buttonPressed*(window: Window): ButtonView =
  ButtonView window.buttonPressed

proc buttonReleased*(window: Window): ButtonView =
  ButtonView window.buttonReleased

proc buttonToggle*(window: Window): ButtonView =
  ButtonView window.buttonToggle

proc closeRequested*(window: Window): bool =
  window.closeRequested

proc `closeRequested=`*(window: Window, v: bool) =
  window.closeRequested = v
  if v:
    if window.onCloseRequest != nil:
      window.onCloseRequest()

proc initClipboard =
  ## Creates a hidden selection endpoint with property-change notifications.
  init()
  if clipboardWindow != 0:
    return
  clipboardWindow = display.XCreateSimpleWindow(
    display.defaultRootWindow, 0, 0, 1, 1, 0, 0, 0
  )
  display.XSelectInput(clipboardWindow, PropertyChangeMask)

proc clipboardProperty(): tuple[kind: Atom, format: cint, data: string] =
  ## Reads a bounded selection property and releases Xlib's allocation.
  var
    length, bytesAfter: culong
    data: cstring
  display.XGetWindowProperty(
    clipboardWindow,
    xaWindyClipboardTargetProperty,
    0,
    MaxClipboardBytes div 4,
    false,
    0,
    result.kind.addr,
    result.format.addr,
    length.addr,
    bytesAfter.addr,
    data.addr
  )
  defer:
    if data != nil:
      XFree(data)
  if bytesAfter > 0 or length > MaxClipboardBytes.culong:
    raise newException(WindyError, "The clipboard content is too large.")
  let size =
    if result.format == 32:
      length.int * sizeof(clong)
    else:
      length.int * result.format.int div 8
  if size > MaxClipboardBytes:
    raise newException(WindyError, "The clipboard content is too large.")
  result.data = newString(size)
  if size > 0 and data != nil:
    copyMem(result.data[0].addr, data, size)

proc sendClipboardData(window: XWindow, property, target: Atom, data: string) =
  ## Publishes bounded byte content using requests below X11's size limit.
  if data.len == 0:
    window.setProperty(property, target, 8, "")
    return
  var offset = 0
  while offset < data.len:
    let count = min(ClipboardChunkBytes, data.len - offset)
    display.XChangeProperty(
      window,
      property,
      target,
      8,
      if offset == 0: pmReplace else: pmAppend,
      cast[pointer](data[offset].unsafeAddr),
      count.cint
    )
    offset += count

proc processClipboardEvents() =
  ## Services selection requests and advances a pending bounded read.
  var ev: XEvent

  proc checkEvent(
    d: Display,
    event: ptr XEvent,
    userData: pointer
  ): cint {.cdecl.} =
    ## Selects only events belonging to the hidden clipboard endpoint.
    cint(event.any.window == cast[XWindow](userData))

  proc receiveProperty() =
    ## Appends one direct or incremental selection payload.
    try:
      let value = clipboardProperty()
      if value.kind == xaIncremental and not clipboardReadIncremental:
        clipboardReadIncremental = true
        clipboardReadData.setLen(0)
      else:
        let expected =
          if clipboardReadTarget == xaTargets:
            value.kind == xaAtom and value.format == 32
          else:
            value.kind == clipboardReadTarget and value.format == 8
        if value.data.len > MaxClipboardBytes - clipboardReadData.len:
          clipboardReadError = "The clipboard content is too large."
          clipboardReadFailed = true
          clipboardReadPending = false
        elif not expected:
          clipboardReadFailed = true
          clipboardReadPending = false
        else:
          clipboardReadData.add(value.data)
          if not clipboardReadIncremental or value.data.len == 0:
            clipboardReadPending = false
    except WindyError as error:
      clipboardReadError = error.msg
      clipboardReadFailed = true
      clipboardReadPending = false
    clipboardWindow.delProperty(xaWindyClipboardTargetProperty)
    display.XFlush()

  while display.XCheckIfEvent(
    ev.addr, checkEvent, cast[pointer](clipboardWindow)
  ) != 0:
    case ev.kind
    of xeSelection:
      let event = ev.selection
      if not clipboardReadPending or event.selection != xaClipboard or
        event.target != clipboardReadTarget:
          continue
      if event.property == 0:
        clipboardReadFailed = true
        clipboardReadPending = false
      elif event.property == xaWindyClipboardTargetProperty:
        receiveProperty()
    of xeProperty:
      if clipboardReadPending and clipboardReadIncremental and
        ev.property.atom == xaWindyClipboardTargetProperty and
        ev.property.state == PropertyNewValue:
          receiveProperty()
    of xeSelectionRequest:
      let
        event = ev.selectionRequest
        property =
          if event.property == 0:
            event.target
          else:
            event.property
      var response = XSelectionEvent(
        kind: xeSelection,
        requestor: event.requestor,
        selection: event.selection,
        property: property,
        target: event.target,
        time: event.time
      )
      if event.selection == xaClipboard:
        if event.target == xaTargets:
          var targets = @[xaTargets]
          if clipboardImage.len > 0:
            targets.add(xaImagePng)
          else:
            targets.add([xaText, xaString, xaUTF8String])
          display.XChangeProperty(
            event.requestor,
            property,
            xaAtom,
            32,
            pmReplace,
            cast[pointer](targets[0].addr),
            targets.len.cint
          )
        elif event.target == xaImagePng and clipboardImage.len > 0:
          event.requestor.sendClipboardData(
            property, xaImagePng, clipboardImage
          )
        elif event.target in [xaString, xaText, xaUTF8String] and
          clipboardImage.len == 0:
            event.requestor.sendClipboardData(
              property, event.target, clipboardContent
            )
        else:
          response.property = 0
      else:
        response.property = 0
      event.requestor.send(XEvent(selection: response), propagate = false)
      display.XFlush()
    else:
      discard

proc readClipboard(target: Atom): string =
  ## Requests one selection target with a finite wait and byte budget.
  initClipboard()
  if display.XGetSelectionOwner(xaClipboard) == 0:
    return
  clipboardReadTarget = target
  clipboardReadPending = true
  clipboardReadIncremental = false
  clipboardReadFailed = false
  clipboardReadError.setLen(0)
  clipboardReadData.setLen(0)
  clipboardWindow.delProperty(xaWindyClipboardTargetProperty)
  display.XConvertSelection(
    xaClipboard, target, xaWindyClipboardTargetProperty, clipboardWindow
  )
  display.XFlush()
  let started = getMonoTime()
  while clipboardReadPending:
    processClipboardEvents()
    if (getMonoTime() - started).inMilliseconds >= ClipboardTimeoutMs:
      clipboardReadFailed = true
      clipboardReadError = "The clipboard owner did not respond in time."
      break
    if clipboardReadPending:
      sleep(1)
  clipboardReadPending = false
  clipboardReadIncremental = false
  clipboardWindow.delProperty(xaWindyClipboardTargetProperty)
  if not clipboardReadFailed:
    result = move(clipboardReadData)
  clipboardReadData.setLen(0)
  if clipboardReadError.len > 0:
    raise newException(WindyError, clipboardReadError)

proc getClipboardString*(): string =
  ## Reads UTF-8 text without waiting forever on unavailable clipboard owners.
  initClipboard()
  if display.XGetSelectionOwner(xaClipboard) == clipboardWindow:
    return clipboardContent
  readClipboard(xaUTF8String)

proc setClipboardString*(text: string) =
  ## Publishes UTF-8 text and clears any previous image representation.
  initClipboard()
  if text.len > MaxClipboardBytes:
    raise newException(WindyError, "The clipboard content is too large.")
  clipboardContent = text
  clipboardImage.setLen(0)
  display.XSetSelectionOwner(xaClipboard, clipboardWindow)
  display.XFlush()

proc getClipboardContentKinds*(): set[ClipboardContentKind] =
  ## Checks advertised UTF-8 text and PNG image targets.
  initClipboard()
  if display.XGetSelectionOwner(xaClipboard) == clipboardWindow:
    if clipboardImage.len > 0:
      return {ImageContent}
    return {TextContent}
  let targets = readClipboard(xaTargets).asSeq(Atom)
  if xaUTF8String in targets:
    result.incl(TextContent)
  if xaImagePng in targets:
    result.incl(ImageContent)

proc getClipboardImage*(): Image =
  ## Decodes a bounded PNG image from the current X11 selection owner.
  initClipboard()
  let data =
    if display.XGetSelectionOwner(xaClipboard) == clipboardWindow:
      clipboardImage
    else:
      readClipboard(xaImagePng)
  if data.len == 0:
    return
  try:
    let dimensions = decodeImageDimensions(data)
    if dimensions.width <= 0 or dimensions.height <= 0 or
      dimensions.width > MaxClipboardPixels div dimensions.height:
        raise newException(WindyError, "The clipboard image is too large.")
    result = decodeImage(data)
  except PixieError as error:
    raise newException(WindyError, "Could not decode clipboard image: " & error.msg)

proc setClipboardImage*(image: Image) {.raises: [WindyError].} =
  ## Publishes a PNG image through the native X11 clipboard selection.
  if image == nil or image.width <= 0 or image.height <= 0:
    raise newException(WindyError, "Cannot copy an empty clipboard image.")
  if image.width > MaxClipboardPixels div image.height:
    raise newException(WindyError, "The clipboard image is too large.")
  var data: string
  try:
    data = image.encodeImage(PngFormat)
  except PixieError as error:
    raise newException(WindyError, "Could not encode clipboard image: " & error.msg)
  if data.len > MaxClipboardBytes:
    raise newException(WindyError, "The clipboard image is too large.")
  initClipboard()
  clipboardImage = move(data)
  clipboardContent.setLen(0)
  display.XSetSelectionOwner(xaClipboard, clipboardWindow)
  display.XFlush()

proc waitEvents*(timeoutMs: int) =
  ## Draws pending frames, then waits up to the given milliseconds for events.
  ## Zero polls without waiting. Call this on the window thread.
  pollNotificationEvents()
  pollTrayEvents()
  for window in windows:
    if window.onFrame != nil:
      window.onFrame()
    if not window.closed:
      window.completeResize()

  let ws = windows
  windows = @[]

  for window in ws:
    if window.closed:
      destroy window
    else:
      windows.add window

  var timeout = notificationWaitTimeout(trayWaitTimeout(
    httpWaitTimeout(timeoutMs)
  ))
  if display != nil:
    proc unownedEvent(
      connection: Display, event: ptr XEvent, data: pointer
    ): cint {.cdecl.} =
      ## Drops only events that no active Windy window or clipboard can read.
      if clipboardWindow != 0 and event.any.window == clipboardWindow:
        return 0
      for window in windows:
        if event.any.window == window.handle:
          return 0
      1

    var event: XEvent
    while display.XCheckIfEvent(addr event, unownedEvent, nil) != 0:
      discard
    for window in windows:
      if window.syncState == SyncRequested and
        epochTime() < window.syncDeadline:
          timeout = min(timeout, max(
            0, int(ceil((window.syncDeadline - epochTime()) * 1000))
          ))
    if display.XPending() > 0:
      timeout = 0
    waitNativeEvents(timeout, [display.fd])
  else:
    waitNativeEvents(timeout, [])

  pollNotificationEvents()
  pollTrayEvents()
  if clipboardWindow != 0:
    processClipboardEvents()

  for window in windows:
    pollEvents(window)

  pollHttp()

proc wakeEvents*() {.raises: [], gcsafe.} =
  ## Wakes native waiting from any thread after the first window is created.
  wakeNativeEvents()

proc pollEvents*() =
  ## Draws pending frames and dispatches events without waiting.
  waitEvents(0)

proc closeIme*(window: Window) =
  discard

proc imeCursorIndex*(window: Window): int =
  discard

proc imeCompositionString*(window: Window): string =
  discard

proc `icon=`*(window: Window, icon: Image) =
  var data: seq[uint64]
  data.add icon.width.uint64
  data.add icon.height.uint64
  for c in icon.data:
    data.add (cast[uint32](c)).uint64

  display.XChangeProperty(
    window.handle,
    xaNetWMIcon,
    xaCardinal,
    32,
    pmReplace,
    cast[cstring](data[0].addr),
    (data.len).cint
  )

proc url*(window: Window): string =
  ## Url cannot be gotten on linux.
  warn "Url cannot be gotten on linux"

proc getConfigHome*(appName: string): string =
  ## Returns the platform-appropriate user config directory for the given app name.
  ## For Linux: Honors XDG_CONFIG_HOME, defaults to ~/.config/<appName>.
  let xdgConfigHome = getEnv("XDG_CONFIG_HOME")
  if xdgConfigHome != "":
    result = (xdgConfigHome / appName).normalizePath
  else:
    result = (getHomeDir() / ".config" / appName).normalizePath

proc getConfig*(appName: string, fileName: string): string =
  ## Returns the contents of a config file for the given app and filename.
  ## Returns empty string if the file doesn't exist.
  let configDir = getConfigHome(appName)
  let configPath = configDir / fileName
  if fileExists(configPath):
    result = readFile(configPath)
  else:
    result = ""

proc setConfig*(appName: string, fileName: string, content: string) =
  ## Saves content to a config file for the given app and filename.
  ## Creates the config directory if it doesn't exist.
  let configDir = getConfigHome(appName)
  if not dirExists(configDir):
    createDir(configDir)
  let configPath = configDir / fileName
  writeFile(configPath, content)

proc openUrl*(url: string) =
  ## Open a URL in the default browser.
  let process = startProcess("xdg-open", args = [url],
    options = {poUsePath, poParentStreams})
  defer: process.close()
  discard process.waitForExit()

proc openTempTextFile*(title, text: string) =
  ## Open a text file in the default text editor.
  if not dirExists("tmp"):
    createDir("tmp")
  writeFile("tmp/" & title, text)
  discard execShellCmd("xdg-open tmp/" & title)

proc runZenity(args: seq[string]): string =
  ## Runs zenity and returns stdout, or "" on cancel/error.
  try:
    let output = execProcess(
      "zenity",
      args = args,
      options = {poUsePath, poStdErrToStdOut}
    )
    result = output.strip()
  except OSError, IOError:
    result = ""

proc openFileDialog*(
  title = "Open File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = ""
): string =
  ## Shows a zenity open-file dialog. Returns "" if canceled.
  var args = @["--file-selection", "--title=" & title]
  if defaultPath.len > 0:
    args.add("--filename=" & defaultPath)
  for filter in filters:
    args.add("--file-filter=" & filter.name & " | " &
      filter.extensions.replace(";", " ").replace(",", " "))
  result = runZenity(args)

proc saveFileDialog*(
  title = "Save File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = "",
  defaultName = ""
): string =
  ## Shows a zenity save-file dialog. Returns "" if canceled.
  var args = @["--file-selection", "--save", "--confirm-overwrite",
    "--title=" & title]
  let startPath =
    if defaultPath.len > 0 and defaultName.len > 0:
      defaultPath / defaultName
    elif defaultName.len > 0:
      defaultName
    else:
      defaultPath
  if startPath.len > 0:
    args.add("--filename=" & startPath)
  for filter in filters:
    args.add("--file-filter=" & filter.name & " | " &
      filter.extensions.replace(";", " ").replace(",", " "))
  result = runZenity(args)

proc touches*(window: Window): seq[TouchContact] =
  @[]
when defined(useCpu):
  const NativeByteOrder = when cpuEndian == littleEndian: 0 else: 1

  type CpuImage = object
    width, height, xoffset, format: cint
    data: cstring
    byteOrder, bitmapUnit, bitmapBitOrder, bitmapPad, depth: cint
    bytesPerLine, bitsPerPixel: cint
    redMask, greenMask, blueMask: culong
    obdata: pointer
    functions: array[6, pointer]
  proc createImage(d: Display, visual: ptr Visual, depth: cuint, format: cint,
    offset: cint, data: cstring, width, height: cuint, pad, stride: cint): ptr CpuImage
    {.cdecl, importc: "XCreateImage", dynlib: libX11.}
  proc putImage(d: Display, window: XWindow, gc: GC, image: ptr CpuImage,
    sx, sy, dx, dy: cint, width, height: cuint): cint
    {.cdecl, importc: "XPutImage", dynlib: libX11.}
  proc putPixel(image: ptr CpuImage, x, y: cint, pixel: culong): cint
    {.cdecl, importc: "XPutPixel", dynlib: libX11.}
  proc destroyImage(image: ptr CpuImage): cint
    {.cdecl, importc: "XDestroyImage", dynlib: libX11.}
  proc malloc(size: csize_t): pointer {.importc, header: "<stdlib.h>".}

  proc channel(value: uint8, mask: culong): culong =
    var bits = mask
    var shift = 0
    while bits != 0 and (bits and 1) == 0:
      bits = bits shr 1
      inc shift
    ((culong(value) * bits + 127) div 255 shl shift) and mask

  proc presentPixels*(window: Window, image: Image) =
    if window.closed:
      raise newException(WindyError, "Cannot present to a closed window")
    if image == nil or image.width <= 0 or image.height <= 0:
      raise newException(WindyError, "Invalid pixel image")
    var attributes: XWindowAttributes
    display.XGetWindowAttributes(window.handle, addr attributes)
    let native = createImage(display, attributes.visual, cuint(attributes.depth),
      2, 0, nil, cuint(image.width), cuint(image.height), 32, 0)
    if native == nil:
      raise newException(WindyError, "Cannot create X11 pixel image")
    defer: discard destroyImage(native)
    native.data = cast[cstring](malloc(csize_t(native.bytesPerLine) * csize_t(image.height)))
    if native.data == nil:
      raise newException(WindyError, "Cannot allocate X11 pixel image")
    let direct = native.bitsPerPixel == 32 and native.byteOrder == NativeByteOrder
    var channels: array[3, array[256, culong]]
    for value in 0 .. 255:
      channels[0][value] = channel(uint8(value), native.redMask)
      channels[1][value] = channel(uint8(value), native.greenMask)
      channels[2][value] = channel(uint8(value), native.blueMask)
    let destination = cast[ptr UncheckedArray[byte]](native.data)
    for y in 0 ..< image.height:
      let row = cast[ptr UncheckedArray[uint32]](addr destination[y * int(native.bytesPerLine)])
      for x in 0 ..< image.width:
        let
          pixel = image.data[y * image.width + x]
          packed = channels[0][pixel.r] or channels[1][pixel.g] or channels[2][pixel.b]
        if direct:
          row[x] = uint32(packed)
        else:
          discard putPixel(native, cint(x), cint(y), packed)
    discard putImage(display, window.handle, window.gc, native, 0, 0, 0, 0,
      cuint(image.width), cuint(image.height))
    display.XFlush()

proc hasWindows*(): bool =
  for window in windows:
    if not window.closed: return true

include x11/pixels

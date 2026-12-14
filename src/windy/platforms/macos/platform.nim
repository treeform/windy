import
  std/[os, osproc, strutils, times, unicode, pathnorm],
  pixie/fileformats/png, pixie/images, utils, vmath,
  ../../[common, internal], macdefs

from pixie/common import PixieError
from pixie import Rect

when defined(useMetal4):
  {.hint: "Using Metal backend".}
elif defined(useCpu):
  {.hint: "Using CPU backend".}
else:
  import opengl
  {.hint: "Using OpenGL backend".}

# TODO: Use macos native http client, fallback to windy http client.
import ../../http
export http

type
  FullscreenRestore = object
    frame: NSRect
    style: NSWindowStyleMask
    level: NSWindowLevel
    movable, shadow, hides, mouseMoved: bool

  MouseConfinement = object
    requested, fullWindow, active, updating: bool
    region: Rect
    cachedFrame, cachedBounds, cachedBacking: NSRect
    controlsLocked, savedMovable, savedResizable: bool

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
    imePos*: IVec2

    state: WindowState

    inner: NSWindow
    trackingArea: NSTrackingArea
    markedText: NSString
    fullscreenState, fullscreenChanging, fullscreenUpdating: bool
    fullscreenResized, fullscreenMoved: bool
    fullscreenRestore: FullscreenRestore
    confinement: MouseConfinement
    closing: bool
    minimizedState: bool
    cpuImage: NSImage
    textInput: TextInputState

const
  ActivationTurnSeconds = 0.001
  ActivationPumpSeconds = 0.25
  ActivationRescueSeconds = 2.0
  decoratedResizableWindowMask =
    NSWindowStyleMaskTitled or NSWindowStyleMaskClosable or
    NSWindowStyleMaskMiniaturizable or NSWindowStyleMaskResizable
  decoratedWindowMask =
    NSWindowStyleMaskTitled or NSWindowStyleMaskClosable or
    NSWindowStyleMaskMiniaturizable
  undecoratedWindowMask =
    NSWindowStyleMaskBorderless or NSWindowStyleMaskMiniaturizable

var
  WindyAppDelegate, WindyWindow, WindyView: Class
  windows: seq[Window]
  # App activation is process-level, not per-window. While this deadline
  # is in the future, pollEvents re-requests activation until it succeeds.
  activationRescueDeadline: float64

proc drainEvents(timeoutMs = 0)
proc pumpActivation()
proc readPasteboardImage(pboard: NSPasteboard): Image

objc:
  proc initWithFrame(self: NSView, x: NSRect): NSView

proc indexForNSWindow(windows: seq[Window], inner: NSWindow): int =
  ## Returns the window for this handle, else -1
  for i, window in windows:
    if window.inner.int == inner.int:
      return i
  -1

proc forNSWindow(windows: seq[Window], inner: NSWindow): Window =
  ## Returns the window for this window handle, else nil
  let index = windows.indexForNSWindow(inner)
  if index == -1:
    return nil
  windows[index]

proc visible*(window: Window): bool =
  window.inner.isVisible

proc style*(window: Window): WindowStyle =
  let styleMask = window.inner.styleMask
  if (styleMask and NSWindowStyleMaskTitled) != 0:
    if (styleMask and NSWindowStyleMaskResizable) != 0:
      DecoratedResizable
    else:
      Decorated
  else:
    when defined(useMetal4) or defined(useCpu):
      Undecorated
    else:
      var opaque: GLint
      window.inner.contentView.NSOpenGLView.openGLContext.getValues(
        opaque.addr,
        NSOpenGLContextParameterSurfaceOpacity
      )
      if opaque == 0:
        Transparent
      else:
        Undecorated

proc fullscreen*(window: Window): bool =
  window.fullscreenState

proc floating*(window: Window): bool =
  window.inner.level == NSFloatingWindowLevel

proc contentScale*(window: Window): float32 =
  autoreleasepool:
    let
      contentView = window.inner.contentView
      frame = contentView.frame
      backing = contentView.convertRectToBacking(frame)
    result = backing.size.width / frame.size.width

proc updateBackingScale(window: Window, scale: float32) =
  ## Keeps cached pointer pixels in the current backing scale without events.
  if not (scale > 0) or scale == window.state.contentScale:
    return
  let previous = window.state.contentScale
  window.state.contentScale = scale
  if previous <= 0:
    return
  let ratio = scale / previous
  proc rescaled(position: IVec2): IVec2 =
    ## Converts cached pixel coordinates without changing their logical point.
    ivec2(
      round(position.x.float32 * ratio).int32,
      round(position.y.float32 * ratio).int32
    )
  window.state.mousePos = rescaled(window.state.mousePos)
  window.state.mousePrevPos = rescaled(window.state.mousePrevPos)
  window.state.perFrame.mouseDelta = rescaled(window.state.perFrame.mouseDelta)
  for position in window.state.multiClickPositions.mitems:
    position = rescaled(position)

proc size*(window: Window): IVec2 =
  autoreleasepool:
    let
      contentView = window.inner.contentView
      frame = contentView.frame
      backing = contentView.convertRectToBacking(frame)
    result = ivec2(backing.size.width.int32, backing.size.height.int32)

proc primaryScreenHeight(): float64 =
  ## Cocoa's global coordinate space is anchored to the primary screen.
  let screen = NSScreen.screens.firstObject.NSScreen
  if screen.int != 0:
    result = screen.frame.size.height

proc pos*(window: Window): IVec2 =
  autoreleasepool:
    let windowFrame = window.inner.frame
    result = vec2(
      windowFrame.origin.x,
      primaryScreenHeight() - windowFrame.origin.y - windowFrame.size.height - 1
    ).ivec2

proc minimized*(window: Window): bool =
  window.minimizedState

proc maximized*(window: Window): bool =
  window.inner.isZoomed

proc focused*(window: Window): bool =
  window.inner.isKeyWindow

include confinement
include fullscreens

proc finishIme(window: Window, context: NSTextInputContext) =
  if window.markedText.int != 0:
    window.inner.contentView.NSTextInputClient.insertText(
      window.markedText.ID,
      kEmptyRange
    )

  context.discardMarkedText()

  # This should not be required but without this the Pinyin IME candidate
  # window will not close.
  context.deactivate()

proc closeIme*(window: Window) =
  if window.focused and window.state.runeInputEnabled:
    let context = window.inner.contentView.inputContext
    window.finishIme(context)
    context.activate()

proc `title=`*(window: Window, title: string) =
  autoreleasepool:
    window.state.title = title
    window.inner.setTitle(@title)

proc `icon=`*(window: Window, icon: Image) =
  window.state.icon = icon

proc runLoopTurn() =
  ## Gives AppKit a short turn to exchange messages with the window server.
  discard NSRunLoop.currentRunLoop.runMode(
    NSDefaultRunLoopMode,
    NSDate.dateWithTimeIntervalSinceNow(ActivationTurnSeconds)
  )

proc `visible=`*(window: Window, visible: bool) =
  autoreleasepool:
    if visible:
      window.inner.makeKeyAndOrderFront(0.ID)
      NSApp.activateIgnoringOtherApps(true)
      # The window server only honors this activation request while it is
      # fresh, and completing it is a handshake that needs run loop turns.
      # If we return without pumping and the app blocks (loading assets,
      # etc.), the grant expires and the process is stuck as a background
      # app: window front and clickable, but undecorated and never key.
      # So finish the handshake now, before giving control back.
      activationRescueDeadline = epochTime() + ActivationRescueSeconds
      pumpActivation()
    else:
      activationRescueDeadline = 0
      window.suspendMouseConfinement()
      if window.state.closed:
        return
      window.inner.orderOut(0.ID)
      updateFullscreenPresentation()

proc `style=`*(window: Window, windowStyle: WindowStyle) =
  if window.fullscreenState:
    return
  autoreleasepool:
    let mask = case windowStyle:
      of DecoratedResizable: decoratedResizableWindowMask
      of Decorated: decoratedWindowMask
      of Undecorated, Transparent: undecoratedWindowMask
    window.suspendMouseConfinement()
    if window.state.closed:
      return
    window.inner.setStyleMask(mask)
    if window.state.closed:
      return
    discard window.inner.makeFirstResponder(window.inner.contentView)

    when defined(useMetal4) or defined(useCpu):
      if windowStyle == Transparent:
        warn "Transparent style is not supported by this backend on macOS"
    else:
      var opaque: GLint = if windowStyle == Transparent: 0 else: 1
      autoreleasepool:
        window.inner.contentView.NSOpenGLView.openGLContext.setValues(
          opaque.addr,
          NSOpenGLContextParameterSurfaceOpacity
        )

proc `fullscreen=`*(window: Window, fullscreen: bool) =
  ## Covers the display without creating a separate macOS fullscreen Space.
  window.setFullscreen(fullscreen)

proc `floating=`*(window: Window, floating: bool) =
  if window.fullscreenState:
    window.fullscreenRestore.level =
      if floating: NSFloatingWindowLevel
      else: NSNormalWindowLevel
    return
  if window.floating == floating:
    return
  autoreleasepool:
    let level =
      if floating:
        NSFloatingWindowLevel
      else:
        NSNormalWindowLevel
    window.inner.setLevel(level)

proc `size=`*(window: Window, size: IVec2) =
  if window.fullscreenState:
    return
  window.suspendMouseConfinement()
  if window.state.closed:
    return
  autoreleasepool:
    let virtualSize = (size.vec2 / window.contentScale)

    var contentRect = window.inner.contentRectForFrameRect(window.inner.frame)
    contentRect.origin.y += contentRect.size.height - virtualSize.y
    contentRect.size = NSMakeSize(virtualSize.x, virtualSize.y)

    let frameRect = window.inner.frameRectForContentRect(contentRect)
    window.inner.setFrame(frameRect, true)

proc `pos=`*(window: Window, pos: IVec2) =
  if window.fullscreenState:
    return
  window.suspendMouseConfinement()
  if window.state.closed:
    return
  autoreleasepool:
    let
      windowFrame = window.inner.frame
      newOrigin = NSPoint(
        x: pos.x.float64,
        y: primaryScreenHeight() - windowFrame.size.height - pos.y.float64 - 1
      )
    window.inner.setFrameOrigin(newOrigin)

proc `minimized=`*(window: Window, minimized: bool) =
  autoreleasepool:
    if minimized and not window.minimized:
      window.suspendMouseConfinement()
      if window.state.closed:
        return
      window.inner.miniaturize(0.ID)
    elif not minimized and window.minimized:
      window.inner.deminiaturize(0.ID)

proc `maximized=`*(window: Window, maximized: bool) =
  if window.fullscreenState or window.maximized == maximized:
    return
  window.suspendMouseConfinement()
  if window.state.closed:
    return
  autoreleasepool:
    window.inner.zoom(0.ID)

proc `closeRequested=`*(window: Window, closeRequested: bool) =
  window.state.closeRequested = closeRequested
  if closeRequested:
    window.suspendMouseConfinement()
    updateFullscreenPresentation()
    if window.onCloseRequest != nil:
      window.onCloseRequest()

proc `runeInputEnabled=`*(window: Window, runeInputEnabled: bool) =
  ## Resets the IME once when the window stops accepting text input.
  if window.state.runeInputEnabled == runeInputEnabled:
    return
  if runeInputEnabled:
    window.state.runeInputEnabled = true
    if window.focused:
      window.inner.contentView.inputContext.activate()
  else:
    # Capture the outgoing context before the view stops offering one.
    let context = if window.focused: window.inner.contentView.inputContext
                  else: NSTextInputContext(0)
    window.state.runeInputEnabled = false
    if context.int != 0:
      window.finishIme(context)

proc `cursor=`*(window: Window, cursor: Cursor) =
  window.state.cursor = cursor
  autoreleasepool:
    window.inner.invalidateCursorRectsForView(window.inner.contentView)

proc mouseCaptured*(window: Window): bool =
  ## Returns true when the mouse is captured for relative look.
  window.state.mouseCaptured

proc warpCursorToCenter(window: Window) =
  ## Move the system cursor to the window content center.
  let scale = window.contentScale
  window.updateBackingScale(scale)
  let
    view = window.inner.contentView
    bounds = view.bounds
    local = NSMakePoint(bounds.size.width / 2, bounds.size.height / 2)
    inWindow = view.convertPoint(local, 0.NSView)
    inScreen = window.inner.convertPointToScreen(inWindow)
    # Cocoa screen space is bottom-left; CG warp is top-left.
    primary = NSScreen.screens.objectAtIndex(0).NSScreen.frame
    cgY = primary.origin.y + primary.size.height - inScreen.y
  cgWarpMouseCursorPosition(inScreen.x, cgY)
  window.state.mousePos = (vec2(local.x, local.y) * scale).ivec2
  window.state.mousePrevPos = window.state.mousePos
  window.state.hasPrevMouse = false

proc captureMouse*(window: Window) =
  ## Hide the cursor and report unbounded relative mouse deltas.
  window.releaseMouseConfinement()
  if window.state.closed:
    return
  window.confinement.requested = false
  if window.state.mouseCaptured:
    return
  window.state.mouseCaptured = true
  window.warpCursorToCenter()
  discard CGAssociateMouseAndMouseCursorPosition(false)
  NSCursor.hide()

proc releaseMouse*(window: Window) =
  ## Show the cursor and restore normal absolute mouse tracking.
  if not window.state.mouseCaptured:
    return
  window.state.mouseCaptured = false
  discard CGAssociateMouseAndMouseCursorPosition(true)
  NSCursor.unhide()
  window.state.hasPrevMouse = false

proc url*(window: Window): string =
  ## Url cannot be gotten on macOS windows.
  warn "Url cannot be gotten on macOS windows"

proc handleMouseMove(window: Window, location: NSPoint) =
  ## Updates pixel coordinates and containment from unrounded view points.
  let scale = window.contentScale
  window.updateBackingScale(scale)
  let
    bounds = window.inner.contentView.bounds
    x = location.x
    y = bounds.size.height - location.y

  window.state.mousePrevPos = window.state.mousePos
  window.state.mousePos =
    (vec2(round(x), round(y)) * scale).ivec2
  window.state.mouseInside =
    x >= 0 and x < bounds.size.width and
    y >= 0 and y < bounds.size.height

  # Prevent a jump in the mouse delta when focusing a window.
  if window.state.hasPrevMouse:
    window.state.perFrame.mouseDelta += window.state.mousePos - window.state.mousePrevPos
  else:
    window.state.perFrame.mouseDelta = ivec2(0, 0)
  window.state.hasPrevMouse = true

  if window.onMouseMove != nil:
    window.onMouseMove()

proc handleMouseDelta(window: Window, event: NSEvent) =
  ## Relative deltas while captured. NSEvent deltaY is up-positive.
  let scale = window.contentScale
  window.updateBackingScale(scale)
  window.state.perFrame.mouseDelta += ivec2(
    round(event.deltaX * scale).int32,
    round(-event.deltaY * scale).int32
  )
  if window.onMouseMove != nil:
    window.onMouseMove()

proc updateMousePosition(window: Window, event: NSEvent) =
  ## Updates button positions without changing captured pointer state.
  let scale = window.contentScale
  window.updateBackingScale(scale)
  if window.state.mouseCaptured:
    return
  let
    location = event.locationInWindow()
    height = window.inner.contentView.bounds.size.height
  window.state.mousePos = (vec2(round(location.x), round(height - location.y)) *
    scale).ivec2

proc handleButtonPress(window: Window, button: Button) =
  handleButtonPressTemplate()

proc handleButtonRelease(window: Window, button: Button) =
  handleButtonReleaseTemplate()

proc handleRune(window: Window, rune: Rune) =
  handleRuneTemplate()

proc handleTextInput(window: Window, text: string) =
  ## Delivers a complete native text insertion without synthesizing keys.
  handleTextInputTemplate(text)

proc createMenuBar() =
  let
    menuBar = NSMenu.new()
    appMenuItem = NSMenuItem.new()
  menuBar.addItem(appMenuItem)
  NSApp.setMainMenu(menuBar)

  let
    appMenu = NSMenu.new()
    processName = NSProcessInfo.processinfo.processName
    quitTitle = @("Quit " & $processName)
    quitMenuitem = NSMenuItem.alloc().initWithTitle(
      quitTitle,
      s"terminate:",
      @"q"
    )
  appMenu.addItem(quitMenuItem)
  appMenuItem.setSubmenu(appMenu)

proc applicationWillFinishLaunching(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  createMenuBar()

proc applicationDidFinishLaunching(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  NSApp.setPresentationOptions(NSApplicationPresentationDefault)

proc applicationActivityChanged(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  ## Restores desktop presentation immediately when app activity changes.
  if not NSApp.isActive:
    let pending = windows
    for window in pending:
      window.suspendMouseConfinement()
  updateFullscreenWindows()

proc windowDidResize(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil or window.closing:
    return
  window.updateBackingScale(window.contentScale)
  if window.fullscreenChanging:
    window.fullscreenResized = true
    return
  if not window.confinement.updating:
    window.suspendMouseConfinement()
  if window.state.closed:
    return
  if window.onResize != nil:
    window.onResize()
  if not window.state.closed and window.onFrame != nil:
    window.onFrame()

proc windowDidMove(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil or window.closing:
    return
  window.updateBackingScale(window.contentScale)
  if window.fullscreenChanging:
    window.fullscreenMoved = true
    return
  if not window.confinement.updating:
    window.suspendMouseConfinement()
  if window.state.closed:
    return
  if window.onMove != nil:
    window.onMove()

proc windowDidMiniaturize(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil:
    return
  window.minimizedState = true
  window.suspendMouseConfinement()
  updateFullscreenWindows()

proc windowDidDeminiaturize(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil:
    return
  window.minimizedState = false
  updateFullscreenWindows()

proc toggleWindyFullscreen(
  self: ID,
  cmd: SEL,
  sender: ID
) {.cdecl.} =
  ## Routes native fullscreen actions through Windy's borderless mode.
  let window = windows.forNSWindow(self.NSWindow)
  if window != nil:
    window.fullscreen = not window.fullscreen

proc canBecomeKeyWindow(self: ID, cmd: SEL): bool {.cdecl.} =
  true

proc canBecomeMainWindow(self: ID, cmd: SEL): bool {.cdecl.} =
  ## Allows borderless Windy windows to remain the application's main window.
  true

const
  # NSEventModifierFlags class bits.
  ModifierClassShift = 1.uint shl 17
  ModifierClassControl = 1.uint shl 18
  ModifierClassOption = 1.uint shl 19
  ModifierClassCommand = 1.uint shl 20
  # Device-dependent bits distinguishing left/right keys (IOKit NX_DEVICE*).
  DeviceLeftControl = 0x00000001.uint
  DeviceLeftShift = 0x00000002.uint
  DeviceRightShift = 0x00000004.uint
  DeviceLeftCommand = 0x00000008.uint
  DeviceRightCommand = 0x00000010.uint
  DeviceLeftOption = 0x00000020.uint
  DeviceRightOption = 0x00000040.uint
  DeviceRightControl = 0x00002000.uint

proc syncModifierButton(window: Window, button: Button, down: bool) =
  if down and button notin window.state.buttonDown:
    window.handleButtonPress(button)
  elif not down and button in window.state.buttonDown:
    window.handleButtonRelease(button)

proc syncModifierClass(
  window: Window,
  flags: uint,
  classMask, leftMask, rightMask: uint,
  leftButton, rightButton: Button,
  changed = ButtonUnknown
) =
  ## Applies the absolute modifier state carried by NSEvent modifierFlags.
  ## The class bit is authoritative for "any key of this modifier down";
  ## the device-dependent bits pick the physical side. A missed edge (a
  ## transition delivered while another window was key) can therefore never
  ## latch an inverted modifier: the next flagsChanged resynchronizes.
  if (flags and classMask) == 0:
    window.syncModifierButton(leftButton, false)
    window.syncModifierButton(rightButton, false)
  elif (flags and (leftMask or rightMask)) != 0:
    window.syncModifierButton(leftButton, (flags and leftMask) != 0)
    window.syncModifierButton(rightButton, (flags and rightMask) != 0)
  elif changed != ButtonUnknown:
    # Some virtual keyboards omit the device bits; fall back to treating the
    # changed key as the pressed one without disturbing its sibling.
    window.syncModifierButton(changed, true)
  elif leftButton notin window.state.buttonDown and
    rightButton notin window.state.buttonDown:
      # Synthetic key events may provide only the aggregate modifier bit.
      window.syncModifierButton(leftButton, true)

proc syncModifierState(window: Window, flags: uint, changed = ButtonUnknown) =
  window.syncModifierClass(
    flags, ModifierClassShift, DeviceLeftShift, DeviceRightShift,
    KeyLeftShift, KeyRightShift,
    if changed in {KeyLeftShift, KeyRightShift}: changed else: ButtonUnknown
  )
  window.syncModifierClass(
    flags, ModifierClassControl, DeviceLeftControl, DeviceRightControl,
    KeyLeftControl, KeyRightControl,
    if changed in {KeyLeftControl, KeyRightControl}: changed
    else: ButtonUnknown
  )
  window.syncModifierClass(
    flags, ModifierClassOption, DeviceLeftOption, DeviceRightOption,
    KeyLeftAlt, KeyRightAlt,
    if changed in {KeyLeftAlt, KeyRightAlt}: changed else: ButtonUnknown
  )
  window.syncModifierClass(
    flags, ModifierClassCommand, DeviceLeftCommand, DeviceRightCommand,
    KeyLeftSuper, KeyRightSuper,
    if changed in {KeyLeftSuper, KeyRightSuper}: changed else: ButtonUnknown
  )

proc windowDidBecomeKey(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil or window.closing:
    return
  clearButtonsTemplate()
  if window.state.closed:
    return
  # Seed the modifier keys from the current hardware state so a modifier held
  # across the focus gain (Cmd-Tab, focus stolen mid-chord) is tracked as
  # down and its upcoming release cannot register as a phantom press.
  window.syncModifierState(NSEvent.modifierFlags())
  if window.state.closed:
    return
  updateFullscreenWindows()
  if window.state.closed:
    return
  if window.onFocusChange != nil:
    window.onFocusChange()
  if not window.state.closed and not window.state.mouseCaptured:
    handleMouseMove(window, window.inner.mouseLocationOutsideOfEventStream)

proc windowDidResignKey(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil or window.closing:
    return
  window.suspendMouseConfinement()
  window.releaseMouse()
  updateFullscreenWindows()
  clearButtonsTemplate()
  if window.state.closed:
    return
  if window.onFocusChange != nil:
    window.onFocusChange()
  # When loosing focus, prev mouse position is not valid.
  window.state.hasPrevMouse = false

proc windowShouldClose(
  self: ID,
  cmd: SEL,
  notification: NSNotification
): bool {.cdecl.} =
  let window = windows.forNSWindow(self.NSWindow)
  if window == nil:
    return
  window.closeRequested = true
  false

proc acceptsFirstResponder(self: ID, cmd: SEL): bool {.cdecl.} =
  true

proc canBecomeKeyView(self: ID, cmd: SEL): bool {.cdecl.} =
  true

proc acceptsFirstMouse(self: ID, cmd: SEL, event: NSEvent): bool {.cdecl.} =
  true

proc viewDidChangeBackingProperties(self: ID, cmd: SEL): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSview.window)
  if window != nil and not window.closing:
    window.updateBackingScale(window.contentScale)
  callSuper(self, cmd)
  if window == nil or window.closing:
    return
  if window.fullscreenChanging:
    window.fullscreenResized = true
    return
  if not window.confinement.updating:
    window.suspendMouseConfinement()
  if window.state.closed:
    return
  if window.onResize != nil:
    window.onResize()
  if not window.state.closed and window.onFrame != nil:
    window.onFrame()

proc updateTrackingAreas(self: ID, cmd: SEL): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  if window.trackingArea.int != 0:
    self.NSView.removeTrackingArea(window.trackingArea)
    window.trackingArea.ID.release()
    window.trackingArea = 0.NSTrackingArea

  let options =
    NSTrackingMouseEnteredAndExited or
    NSTrackingMouseMoved or
    NSTrackingActiveAlways or
    NSTrackingCursorUpdate or
    NSTrackingInVisibleRect or
    NSTrackingAssumeInside

  window.trackingArea = NSTrackingArea.alloc().initWithRect(
    NSMakeRect(0, 0, 0, 0),
    options,
    self,
    0.ID
  )

  self.NSView.addTrackingArea(window.trackingArea)

  callSuper(self, cmd)

proc mouseEntered(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.state.mouseInside = true
  if not window.state.mouseCaptured:
    handleMouseMove(window, event.locationInWindow)

proc mouseExited(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.state.mouseInside = false

proc mouseMoved(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  if window.state.mouseCaptured:
    handleMouseDelta(window, event)
  else:
    handleMouseMove(window, event.locationInWindow)

proc draggingEntered(
  self: ID,
  cmd: SEL,
  sender: NSDraggingInfo
): NSDragOperation {.cdecl.} =
  ## Accepts native file drops and updates their window-relative position.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or
    (window.onFileDrop == nil and window.onFileDropPaths == nil):
      return NSDragOperationNone
  handleMouseMove(window, sender.draggingLocation())
  let
    pboard = sender.draggingPasteboard()
    types = pboard.types()
  if types.int != 0 and
    (types.containsObject(NSFilenamesPboardType.ID) or
    types.containsObject(NSPasteboardTypeFileURL.ID) or
    (window.onFileDrop != nil and
    (types.containsObject(NSPasteboardTypePNG.ID) or
    types.containsObject(NSPasteboardTypeTIFF.ID)))):
      return NSDragOperationCopy
  NSDragOperationNone

proc pasteboardFilePaths(pboard: NSPasteboard): seq[string] =
  ## Reads local file URLs with a fallback for legacy Finder pasteboards.
  let urls = pboard.readObjectsForClasses(
    NSArray.arrayWithObject(NSURL.getClass().ID),
    0.NSDictionary
  )
  for i in 0 ..< urls.count.int:
    let url = urls[i].NSURL
    if url.isFileURL():
      let path = $url.path()
      if path.len > 0:
        result.add(path)
  if result.len > 0:
    return
  let list = pboard.propertyListForType(NSFilenamesPboardType).NSArray
  for i in 0 ..< list.count.int:
    let path = $list[i].NSString
    if path.len > 0:
      result.add(path)

proc deliverFileDrop(window: Window, paths: seq[string]) =
  ## Prefers path delivery so applications can bound their own file reads.
  if window.onFileDropPaths != nil:
    window.onFileDropPaths(paths)
  elif window.onFileDrop != nil:
    for path in paths:
      if window.state.closed or window.onFileDrop == nil:
        break
      var data: string
      try:
        data = readFile(path)
      except IOError, OSError:
        discard
      window.onFileDrop(path, data)

proc deliverPasteboardDrop(window: Window, pboard: NSPasteboard): bool =
  ## Delivers local file paths or PNG bytes for pathless native image drops.
  let paths = pasteboardFilePaths(pboard)
  if paths.len > 0:
    window.deliverFileDrop(paths)
    return true
  if window.onFileDrop != nil:
    let image = readPasteboardImage(pboard)
    if image != nil:
      var encoded: string
      try:
        encoded = image.encodePng()
      except PixieError:
        return false
      window.onFileDrop("Dropped image.png", encoded)
      return true

proc performDragOperation(
  self: ID,
  cmd: SEL,
  sender: NSDraggingInfo
): bool {.cdecl.} =
  ## Updates the native drop location before invoking application callbacks.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or
    (window.onFileDrop == nil and window.onFileDropPaths == nil):
      return false
  handleMouseMove(window, sender.draggingLocation())
  window.deliverPasteboardDrop(sender.draggingPasteboard())

proc mouseDragged(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  mouseMoved(self, cmd, event)

proc rightMouseDragged(
  self: ID,
  cmd: SEL,
  event: NSEvent
): ID {.cdecl.} =
  mouseMoved(self, cmd, event)

proc otherMouseDragged(
  self: ID,
  cmd: SEL,
  event: NSEvent
): ID {.cdecl.} =
  mouseMoved(self, cmd, event)

proc scrollWheel(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  var
    deltaX = event.scrollingDeltaX
    deltaY = event.scrollingDeltaY

  if event.hasPreciseScrollingDeltas:
    deltaX *= 0.1
    deltaY *= 0.1

  if abs(deltaX) > 0 or abs(deltaY) > 0:
    window.state.perFrame.scrollDelta += vec2(deltaX, deltaY)
    if window.onScroll != nil:
      window.onScroll()

proc mouseDown(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.updateMousePosition(event)
  window.handleButtonPress(MouseLeft)

proc mouseUp(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.updateMousePosition(event)
  window.handleButtonRelease(MouseLeft)

proc rightMouseDown(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.updateMousePosition(event)
  window.handleButtonPress(MouseRight)

proc rightMouseUp(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return
  window.updateMousePosition(event)
  window.handleButtonRelease(MouseRight)

proc otherMouseDown(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  case event.buttonNumber:
  of 2:
    window.updateMousePosition(event)
    window.handleButtonPress(MouseMiddle)
  of 3:
    window.updateMousePosition(event)
    window.handleButtonPress(MouseButton4)
  of 4:
    window.updateMousePosition(event)
    window.handleButtonPress(MouseButton5)
  else:
    discard

proc otherMouseUp(self: ID, cmd: SEL, event: NSEvent): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  case event.buttonNumber:
  of 2:
    window.updateMousePosition(event)
    window.handleButtonRelease(MouseMiddle)
  of 3:
    window.updateMousePosition(event)
    window.handleButtonRelease(MouseButton4)
  of 4:
    window.updateMousePosition(event)
    window.handleButtonRelease(MouseButton5)
  else:
    discard

include accessibility

proc editorInputContext(self: ID, cmd: SEL): NSTextInputContext {.cdecl.} =
  # AppKit also queries the first responder on input-source changes, outside keyDown.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or not window.state.runeInputEnabled:
    return
  var parent = objc_super(receiver: self, super_class: WindyView.NSObject.superclass)
  let send = cast[proc(parent: ptr objc_super, cmd: SEL): NSTextInputContext {.cdecl.}](objc_msgSendSuper)
  send(addr parent, cmd)

proc hasMarkedText(self: ID, cmd: SEL): bool {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window != nil and window.markedText.int != 0:
    true
  else:
    false

proc markedRange(self: ID, cmd: SEL): NSRange {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window != nil and window.markedText.int != 0:
    result = NSMakeRange(0, window.markedText.length)
  else:
    result = kEmptyRange

proc selectedRange(self: ID, cmd: SEL): NSRange {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or not window.state.runeInputEnabled:
    kEmptyRange
  elif window.markedText.int != 0:
    NSMakeRange(window.state.imeCursorIndex.uint, 0)
  elif window.hasTextInput:
    window.selectedTextRange
  else:
    NSMakeRange(window.state.imeCursorIndex.uint, 0)

proc setMarkedText(
  self: ID,
  cmd: SEL,
  obj: ID,
  selectedRange: NSRange,
  replacementRange: NSRange
): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  var characters: NSString
  if obj.NSObject.isKindOfClass(NSAttributedString.getClass()):
    characters = obj.NSAttributedString.string()
  else:
    characters = obj.NSString

  if window.markedText.int != 0:
    window.markedText.ID.release()

  window.markedText = NSString.stringWithString(characters)
  window.markedText.ID.retain()
  window.state.imeCompositionString = $characters
  window.state.imeCursorIndex = selectedRange.location.int

  if window.onImeChange != nil:
    window.onImeChange()

proc unmarkText(self: ID, cmd: SEL): ID {.cdecl.} =
  # Should accept / commit the marked text, but I cannot get this called to test.
  discard

proc validAttributesForMarkedText(self: ID, cmd: SEL): NSArray {.cdecl.} =
  NSArray.array

proc attributedSubstringForProposedRange(
  self: ID,
  cmd: SEL,
  range: NSRange,
  actualRange: NSRangePointer
): NSAttributedString =
  discard

proc insertText2(
  self: ID,
  cmd: SEL,
  obj: ID,
  replacementRange: NSRange
): ID {.cdecl.} =
  ## Delivers committed AppKit text as one insertion, including newlines.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  var characters: NSString
  if obj.NSObject.isKindOfClass(NSAttributedString.getClass()):
    characters = obj.NSAttributedString.string()
  else:
    characters = obj.NSString

  var text: string
  for rune in ($characters).runes:
    if rune.int >= 0xf700 and rune.int <= 0xf7ff:
      continue
    text.add($rune)
  if replacementRange.location != NSNotFound.uint and
    window.hasTextInput and window.onTextEdit != nil:
      window.replaceNativeText(text, replacementRange)
  else:
    window.handleTextInput(text)

  if window.markedText.int != 0:
    window.markedText.ID.release()
    window.markedText = 0.NSString

  if window.state.imeCompositionString.len > 0:
    window.state.imeCompositionString = ""
    window.state.imeCursorIndex = 0
    if window.onImeChange != nil:
      window.onImeChange()

proc insertTextLegacy(self: ID, cmd: SEL, obj: ID): ID {.cdecl.} =
  ## Accepts the legacy NSResponder insertion selector used by text services.
  insertText2(self, cmd, obj, kEmptyRange)

proc pasteText(self: ID, cmd: SEL, sender: ID): ID {.cdecl.} =
  ## Captures the current pasteboard immediately for native paste actions.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or not window.state.runeInputEnabled:
    return
  let value = NSPasteboard.generalPasteboard().stringForType(
    NSPasteboardTypeString
  )
  if value.int != 0:
    window.handleTextInput($value)

proc characterIndexForPoint(
  self: ID,
  cmd: SEL,
  point: NSPoint
): uint {.cdecl.} =
  cast[uint](NSNotFound)

proc firstRectForCharacterRange(
  self: ID,
  cmd: SEL,
  range: NSRange,
  actualRange: NSRangePointer
): NSRect {.cdecl.} =
  ## Places the accent menu and IME candidates on the published caret.
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil or not window.state.runeInputEnabled:
    if actualRange != nil: actualRange[] = kEmptyRange
    return

  let
    caret = window.textInput.caret
    scale = window.contentScale.float64
  if caret.h > 0 and scale > 0:
    let
      view = self.NSView
      frame = NSMakeRect(
        caret.x.float64 / scale,
        view.bounds.size.height - (caret.y + caret.h).float64 / scale,
        max(caret.w.float64, 1.0) / scale,
        caret.h.float64 / scale
      )
    return NSAccessibilityFrameInView(view, frame)

  let contentRect = window.inner.contentRectForFrameRect(window.inner.frame)
  NSMakeRect(
    contentRect.origin.x + window.imePos.x.float,
    contentRect.origin.y + contentRect.size.height - 1 - window.imePos.y.float,
    0,
    0
  )

proc doCommandBySelector(self: ID, cmd: SEL, selector: SEL): ID {.cdecl.} =
  discard

proc resetCursorRects(self: ID, cmd: SEL): ID {.cdecl.} =
  let window = windows.forNSWindow(self.NSView.window)
  if window == nil:
    return

  let cursor = case window.state.cursor.kind:
    of ArrowCursor:
      NSCursor.arrowCursor()
    of PointerCursor:
      NSCursor.pointingHandCursor()
    of IBeamCursor:
      NSCursor.IBeamCursor()
    of CrosshairCursor:
      NSCursor.crosshairCursor()
    of ClosedHandCursor:
      NSCursor.closedHandCursor()
    of OpenHandCursor:
      NSCursor.openHandCursor()
    of ResizeLeftCursor:
      NSCursor.resizeLeftCursor()
    of ResizeRightCursor:
      NSCursor.resizeRightCursor()
    of ResizeLeftRightCursor:
      NSCursor.resizeLeftRightCursor()
    of ResizeUpCursor:
      NSCursor.resizeUpCursor()
    of ResizeDownCursor:
      NSCursor.resizeDownCursor()
    of ResizeUpDownCursor:
      NSCursor.resizeUpDownCursor()
    of OperationNotAllowedCursor:
      NSCursor.operationNotAllowedCursor()
    of WaitCursor:
      # MacOS doesn't have a direct wait cursor equivalent.
      NSCursor.arrowCursor()
    of CustomCursor:
      let
        encodedPng = window.state.cursor.image.encodePng()
        image = NSImage.alloc().initWithData(NSData.dataWithBytes(
          encodedPng[0].unsafeAddr,
          encodedPng.len
        ))
        hotspot = NSMakePoint(
          window.state.cursor.hotspot.x.float,
          window.state.cursor.hotspot.y.float
        )
      defer:
        image.ID.release()
      NSCursor.alloc().initWithImage(image, hotspot)

  self.NSView.addCursorRect(self.NSView.bounds, cursor)
  if window.state.cursor.kind == CustomCursor:
    cursor.ID.release()

proc drawRect(self: ID, cmd: SEL, dirtyRect: NSRect): ID {.cdecl.} =
  when defined(useCpu):
    let window = windows.forNSWindow(self.NSView.window)
    if window == nil or window.cpuImage.int == 0:
      return
    window.cpuImage.drawInRect(self.NSView.bounds)
  else:
    discard

proc init() {.raises: [].} =
  if initialized:
    return

  autoreleasepool:
    discard NSApplication.sharedApplication()

    addClass "WindyAppDelegate", "NSObject", WindyAppDelegate:
      addMethod "applicationWillFinishLaunching:", applicationWillFinishLaunching
      addMethod "applicationDidFinishLaunching:", applicationDidFinishLaunching
      addMethod "applicationDidBecomeActive:", applicationActivityChanged
      addMethod "applicationDidResignActive:", applicationActivityChanged
      addMethod "applicationDidChangeScreenParameters:", applicationActivityChanged

    addClass "WindyWindow", "NSWindow", WindyWindow:
      addMethod "windowDidResize:", windowDidResize
      addMethod "windowDidMove:", windowDidMove
      addMethod "windowDidMiniaturize:", windowDidMiniaturize
      addMethod "windowDidDeminiaturize:", windowDidDeminiaturize
      addMethod "toggleFullScreen:", toggleWindyFullscreen
      # The NSWindow key-eligibility check is the zero-argument getter
      # `canBecomeKeyWindow`; registering it with a trailing colon never
      # overrides it, which leaves borderless windows unable to become key.
      addMethod "canBecomeKeyWindow", canBecomeKeyWindow
      addMethod "canBecomeMainWindow", canBecomeMainWindow
      addMethod "windowDidBecomeKey:", windowDidBecomeKey
      addMethod "windowDidResignKey:", windowDidResignKey
      addMethod "windowShouldClose:", windowShouldClose

    when defined(useMetal4) or defined(useCpu):
      addClass "WindyView", "NSView", WindyView:
        addMethod "inputContext", editorInputContext
        addProtocol "NSTextInputClient"
        registerAccessibilityMethods(WindyView)
        addMethod "acceptsFirstResponder", acceptsFirstResponder
        addMethod "canBecomeKeyView", canBecomeKeyView
        addMethod "acceptsFirstMouse:", acceptsFirstMouse
        addMethod "viewDidChangeBackingProperties", viewDidChangeBackingProperties
        addMethod "updateTrackingAreas", updateTrackingAreas
        addMethod "mouseEntered:", mouseEntered
        addMethod "mouseExited:", mouseExited
        addMethod "mouseMoved:", mouseMoved
        addMethod "mouseDragged:", mouseDragged
        addMethod "rightMouseDragged:", rightMouseDragged
        addMethod "otherMouseDragged:", otherMouseDragged
        addMethod "scrollWheel:", scrollWheel
        addMethod "mouseDown:", mouseDown
        addMethod "mouseUp:", mouseUp
        addMethod "rightMouseDown:", rightMouseDown
        addMethod "rightMouseUp:", rightMouseUp
        addMethod "otherMouseDown:", otherMouseDown
        addMethod "otherMouseUp:", otherMouseUp
        addMethod "draggingEntered:", draggingEntered
        addMethod "draggingUpdated:", draggingEntered
        addMethod "performDragOperation:", performDragOperation
        addMethod "hasMarkedText", hasMarkedText
        addMethod "markedRange", markedRange
        addMethod "selectedRange", selectedRange
        addMethod "setMarkedText:selectedRange:replacementRange:", setMarkedText
        addMethod "unmarkText", unmarkText
        addMethod "validAttributesForMarkedText", validAttributesForMarkedText
        addMethod "attributedSubstringForProposedRange:actualRange:", attributedSubstringForProposedRange
        addMethod "insertText:replacementRange:", insertText2
        addMethod "insertText:", insertTextLegacy
        addMethod "paste:", pasteText
        addMethod "characterIndexForPoint:", characterIndexForPoint
        addMethod "firstRectForCharacterRange:actualRange:", firstRectForCharacterRange
        addMethod "doCommandBySelector:", doCommandBySelector
        addMethod "resetCursorRects", resetCursorRects
        when defined(useCpu):
          addMethod "drawRect:", drawRect
    else:
      addClass "WindyView", "NSOpenGLView", WindyView:
        addMethod "inputContext", editorInputContext
        addProtocol "NSTextInputClient"
        registerAccessibilityMethods(WindyView)
        addMethod "acceptsFirstResponder", acceptsFirstResponder
        addMethod "canBecomeKeyView", canBecomeKeyView
        addMethod "acceptsFirstMouse:", acceptsFirstMouse
        addMethod "viewDidChangeBackingProperties", viewDidChangeBackingProperties
        addMethod "updateTrackingAreas", updateTrackingAreas
        addMethod "mouseEntered:", mouseEntered
        addMethod "mouseExited:", mouseExited
        addMethod "mouseMoved:", mouseMoved
        addMethod "mouseDragged:", mouseDragged
        addMethod "rightMouseDragged:", rightMouseDragged
        addMethod "otherMouseDragged:", otherMouseDragged
        addMethod "scrollWheel:", scrollWheel
        addMethod "mouseDown:", mouseDown
        addMethod "mouseUp:", mouseUp
        addMethod "rightMouseDown:", rightMouseDown
        addMethod "rightMouseUp:", rightMouseUp
        addMethod "otherMouseDown:", otherMouseDown
        addMethod "otherMouseUp:", otherMouseUp
        addMethod "draggingEntered:", draggingEntered
        addMethod "draggingUpdated:", draggingEntered
        addMethod "performDragOperation:", performDragOperation
        addMethod "hasMarkedText", hasMarkedText
        addMethod "markedRange", markedRange
        addMethod "selectedRange", selectedRange
        addMethod "setMarkedText:selectedRange:replacementRange:", setMarkedText
        addMethod "unmarkText", unmarkText
        addMethod "validAttributesForMarkedText", validAttributesForMarkedText
        addMethod "attributedSubstringForProposedRange:actualRange:", attributedSubstringForProposedRange
        addMethod "insertText:replacementRange:", insertText2
        addMethod "insertText:", insertTextLegacy
        addMethod "paste:", pasteText
        addMethod "characterIndexForPoint:", characterIndexForPoint
        addMethod "firstRectForCharacterRange:actualRange:", firstRectForCharacterRange
        addMethod "doCommandBySelector:", doCommandBySelector
        addMethod "resetCursorRects", resetCursorRects

    # Set activation policy before finishLaunching so the window server has
    # time to promote this process to a regular GUI app before we try to
    # activate or show any windows. Setting it inside applicationDidFinish-
    # Launching is too late — the window server processes policy changes
    # asynchronously, causing intermittent failures to come to front.
    NSApp.setActivationPolicy(NSApplicationActivationPolicyRegular)

    let appDelegate = WindyAppDelegate.new()
    NSApp.setDelegate(appDelegate)

    NSApp.finishLaunching()

    # Give the window server a moment to finish promoting the process to a
    # regular GUI app before any window is created. A window created while
    # the process is still a background process comes up unmanaged: no
    # traffic light buttons and it can never become key.
    # No windows or user callbacks exist yet, so nothing here can raise.
    {.cast(raises: []).}:
      for _ in 0 ..< 10:
        drainEvents()
        runLoopTurn()

    platformDoubleClickInterval = NSEvent.doubleClickInterval

  initialized = true

proc processKeyDown(event: NSEvent) =
  ## Synchronizes modifiers before delivering physical or synthetic keys.
  let nsWindow = event.window()
  let window = windows.forNSWindow(nsWindow)
  if window == nil:
    return

  let flags = event.modifierFlags()
  window.syncModifierState(flags)
  window.handleButtonPress(keyCodeToButton[event.keyCode.int])
  if window.state.runeInputEnabled and
    (flags and ModifierClassCommand) == 0:
      discard nsWindow.contentView().inputContext.handleEvent(event)

proc processKeyUp(event: NSEvent) =
  ## Refreshes modifiers even when a synthetic sender omits flagsChanged.
  let window = windows.forNSWindow(event.window())
  if window == nil:
    return
  window.syncModifierState(event.modifierFlags())
  window.handleButtonRelease(keyCodeToButton[event.keyCode.int])

proc processFlagsChanged(event: NSEvent) =
  let window = windows.forNSWindow(event.window())
  if window == nil:
    return

  let button = keyCodeToButton[event.keyCode]
  if button in {
    KeyLeftShift, KeyRightShift, KeyLeftControl, KeyRightControl,
    KeyLeftAlt, KeyRightAlt, KeyLeftSuper, KeyRightSuper
  }:
    # Shift/Control/Option/Command carry absolute state in modifierFlags.
    # Deriving up/down from that state (instead of toggling per event)
    # self-corrects after any edge missed while the window was not key;
    # the old toggle latched such a miss as an inverted modifier for the
    # rest of the session, which silently retargeted every subsequent
    # unmodified key chord (e.g. SPACE resolving as CTRL-SPACE).
    window.syncModifierState(event.modifierFlags(), button)
  else:
    # CapsLock and other lock-style keys keep the toggle semantics.
    if button in window.state.buttonDown:
      window.handleButtonRelease(button)
    else:
      window.handleButtonPress(button)

proc drainEvents(timeoutMs: int) =
  ## Waits for the first AppKit event, then dispatches the pending batch.
  autoreleasepool:
    var deadline =
      if timeoutMs > 0:
        NSDate.dateWithTimeIntervalSinceNow(timeoutMs.float64 / 1000)
      else:
        NSDate.distantPast
    while true:
      let event = NSApp.nextEventMatchingMask(
        NSEventMaskAny,
        deadline,
        NSDefaultRunLoopMode,
        true
      )
      deadline = NSDate.distantPast
      if event.int == 0:
        break

      # NSApplication misses keyUp events when command, alt, meta, etc.
      # are held down. So we use the event polling approach. See:
      # - https://stackoverflow.com/questions/24099063/how-do-i-detect-keyup-in-my-nsview-with-the-command-key-held
      # - https://lists.apple.com/archives/cocoa-dev/2003/Oct/msg00442.html
      # - https://github.com/andlabs/ui/blob/bc848f5c4078b999dbe6ef1cd90e16290a0d1c3a/delegateuitask_darwin.m#L46
      if event.`type`() == NSEventTypeKeyDown:
        processKeyDown(event)
        continue
      elif event.`type`() == NSEventTypeKeyUp:
        processKeyUp(event)
        continue
      elif event.`type`() == NSEventTypeFlagsChanged:
        processFlagsChanged(event)
        continue

      # Forward event for app to handle.
      NSApp.sendEvent(event)

proc pumpActivation() =
  ## Services the run loop until the app-activation handshake completes,
  ## bounded by ActivationPumpSeconds. Normally finishes in a couple of
  ## milliseconds; times out when macOS declines to activate us (e.g. the
  ## user is actively working in another app).
  let deadline = epochTime() + ActivationPumpSeconds
  while not NSApp.isActive and epochTime() < deadline:
    drainEvents()
    runLoopTurn()

proc rescueActivation() =
  ## Cooperative activation (macOS 14+) drops requests made while the user
  ## is interacting with another app; a fresh request right after they stop
  ## is granted. So for a short time after showing a window, re-request
  ## activation until it succeeds. Once we are active (or the deadline
  ## passes) this never fires again, so focus is not stolen back from the
  ## user later.
  if activationRescueDeadline == 0:
    return
  if NSApp.isActive or epochTime() > activationRescueDeadline:
    activationRescueDeadline = 0
    return
  NSApp.activateIgnoringOtherApps(true)
  runLoopTurn()

proc waitEvents*(timeoutMs: int) =
  ## Runs onFrame callbacks, then waits up to timeoutMs and dispatches events.
  ## Gate drawing inside onFrame for on-demand UIs; zero polls without waiting.
  autoreleasepool:
    rescueActivation()

  # Callbacks may close or create windows while this frame is being drawn.
  let frameWindows = windows
  for window in frameWindows:
    let onFrame = window.onFrame
    if not window.state.closed and onFrame != nil:
      onFrame()

  # Clear all per-frame data
  for window in windows:
    window.state.perFrame = PerFrame()

  var timeout = httpWaitTimeout(timeoutMs)
  if activationRescueDeadline > 0:
    timeout = min(timeout, 10)
  drainEvents(timeout)

  autoreleasepool:
    updateFullscreenWindows()
    let inputWindows = windows
    for window in inputWindows:
      window.updateMouseConfinement()

  pollHttp()

proc wakeEvents*() {.raises: [], gcsafe.} =
  ## Wakes native waiting from any thread after the first window is created.
  if NSApp.int == 0:
    return
  autoreleasepool:
    let event = NSEvent.otherEventWithType(
      NSEventTypeApplicationDefined.int,
      NSMakePoint(0, 0),
      0,
      0,
      0,
      NSObject(0),
      0,
      0,
      0
    )
    NSApp.postEvent(event, false)

proc pollEvents*() =
  ## Draws pending frames and dispatches events without waiting.
  waitEvents(0)

proc centerWindow(window: Window) =
  ## Centers the native window frame using screen point coordinates.
  autoreleasepool:
    let
      screenFrame = window.inner.screen.frame
      windowFrame = window.inner.frame
      origin = NSMakePoint(
        screenFrame.origin.x +
          (screenFrame.size.width - windowFrame.size.width) / 2,
        screenFrame.origin.y +
          (screenFrame.size.height - windowFrame.size.height) / 2
      )
    window.inner.setFrameOrigin(origin)

proc makeContextCurrent*(window: Window) =
  when defined(useMetal4) or defined(useCpu):
    discard
  else:
    window.inner.contentView.NSOpenGLView.openGLContext.makeCurrentContext()

proc swapBuffers*(window: Window) =
  when defined(useMetal4) or defined(useCpu):
    discard
  else:
    window.inner.contentView.NSOpenGLView.openGLContext.flushBuffer()

when defined(useMetal4) or defined(useCpu):
  proc loadExtensions*() =
    ## Nothing to load without OpenGL. Exported so callers can call
    ## loadExtensions() on every backend, as Win32 and Emscripten already allow.
    discard

proc presentPixels*(window: Window, image: Image) =
  ## Presents a CPU-rendered Pixie image into the macOS window content view.
  when defined(useCpu):
    if window.state.closed or image == nil or
      image.width <= 0 or image.height <= 0:
        return
    autoreleasepool:
      let
        encodedPng = image.encodePng()
        nativeImage = NSImage.alloc().initWithData(NSData.dataWithBytes(
          encodedPng[0].unsafeAddr,
          encodedPng.len
        ))
      if nativeImage.int == 0:
        raise newException(WindyError, "Unable to create CPU frame image")
      window.cpuImage.ID.release()
      window.cpuImage = nativeImage
      window.inner.contentView.setNeedsDisplay(true)
  else:
    discard

proc close*(window: Window) =
  if window.state.closed or window.closing:
    return
  window.closing = true
  window.state.closeRequested = true
  defer: window.closing = false
  window.releaseMouseConfinement()
  window.releaseMouse()
  window.fullscreenState = false
  updateFullscreenPresentation()
  window.cpuImage.ID.release()
  window.cpuImage = 0.NSImage
  window.onCloseRequest = nil
  window.onFrame = nil
  window.onMove = nil
  window.onResize = nil
  window.onFocusChange = nil
  window.onMouseMove = nil
  window.onScroll = nil
  window.onButtonPress = nil
  window.onButtonRelease = nil
  window.onRune = nil
  window.onTextInput = nil
  window.onTextEdit = nil
  window.textInput = TextInputState()
  window.onImeChange = nil
  window.onFileDrop = nil
  window.onFileDropPaths = nil

  if window.inner.int != 0:
    autoreleasepool:
      window.inner.setDelegate(0.ID)
      if window.trackingArea.int != 0:
        window.inner.contentView.removeTrackingArea(window.trackingArea)
        window.trackingArea.ID.release()
        window.trackingArea = 0.NSTrackingArea
      window.markedText.ID.release()
      window.markedText = 0.NSString
      window.inner.close()

    let index = windows.indexForNSWindow(window.inner)
    if index != -1:
      windows.delete(index)
    window.inner = 0.NSWindow

  window.state.closed = true

proc newWindow*(
  title: string,
  size: IVec2,
  style = DecoratedResizable,
  visible = true,
  vsync = true,
  openglVersion = OpenGL4Dot1,
  msaa = msaaDisabled,
  depthBits = 24,
  stencilBits = 8
): Window =
  result = Window()

  init()

  when defined(useMetal4) or defined(useCpu):
    discard
  else:
    let openGlProfile: uint32 = case openglVersion:
      of OpenGL4Dot1:
        NSOpenGLProfileVersion4_1Core
      else:
        raise newException(WindyError, "Unsupported OpenGL version")

  autoreleasepool:
    result.inner = WindyWindow.alloc().NSWindow.initWithContentRect(
      NSMakeRect(0, 0, 400, 400),
      decoratedResizableWindowMask,
      NSBackingStoreBuffered,
      false
    )

    when defined(useMetal4) or defined(useCpu):
      let nativeView = WindyView.alloc().NSView.initWithFrame(
        result.inner.contentView.frame
      )
      defer:
        nativeView.ID.release()
      result.inner.setDelegate(result.inner.ID)
      result.inner.setContentView(nativeView)
      discard result.inner.makeFirstResponder(nativeView)
      nativeView.registerForDraggedTypes(
        NSArray.arrayWithObject(NSFilenamesPboardType.ID)
          .arrayByAddingObject(NSPasteboardTypeFileURL.ID)
          .arrayByAddingObject(NSPasteboardTypePNG.ID)
          .arrayByAddingObject(NSPasteboardTypeTIFF.ID)
      )
    else:
      let pixelFormatAttribs = [
        NSOpenGLPFAAccelerated,
        NSOpenGLPFADoubleBuffer,
        NSOpenGLPFASampleBuffers, if msaa != msaaDisabled: 1 else: 0,
        NSOpenGLPFASamples, msaa.uint32,
        NSOpenGLPFAColorSize, 32,
        NSOpenGLPFAAlphaSize, 8,
        NSOpenGLPFADepthSize, depthBits.uint32,
        NSOpenGLPFAStencilSize, stencilBits.uint32,
        NSOpenGLPFAOpenGLProfile, openGlProfile,
        0
      ]
      var pixelFormat = NSOpenGLPixelFormat.alloc().initWithAttributes(
        pixelFormatAttribs[0].unsafeAddr
      )
      if pixelFormat.int == 0:
        # Retry without requiring acceleration. Passing nil to NSOpenGLView
        # would silently select a legacy context on Macs without a GPU.
        pixelFormat = NSOpenGLPixelFormat.alloc().initWithAttributes(
          pixelFormatAttribs[1].unsafeAddr
        )
      if pixelFormat.int == 0:
        result.inner.close()
        raise newException(
          WindyError,
          "Unable to create an OpenGL 4.1 core pixel format."
        )
      defer:
        pixelFormat.ID.release()

      let openglView = WindyView.alloc().NSOpenGLView.initWithFrame(
        result.inner.contentView.frame,
        pixelFormat
      )
      defer:
        openglView.ID.release()
      openglView.setWantsBestResolutionOpenGLSurface(true)

      openglView.openGLContext.makeCurrentContext()

      var swapInterval: GLint = if vsync: 1 else: 0
      openglView.openGLContext.setValues(
        swapInterval.addr,
        NSOpenGLContextParameterSwapInterval
      )

      # Handle transparency for Transparent style
      if style == Transparent:
        var opaque: GLint = 0
        openglView.openGLContext.setValues(
          opaque.addr,
          NSOpenGLContextParameterSurfaceOpacity
        )

      result.inner.setDelegate(result.inner.ID)
      result.inner.setContentView(openglView.NSView)
      # Attach the drawable even if the view is never shown.
      openglView.openGLContext.setView(openglView.NSView)
      discard result.inner.makeFirstResponder(openglView.NSView)
      openglView.NSView.registerForDraggedTypes(
        NSArray.arrayWithObject(NSFilenamesPboardType.ID)
          .arrayByAddingObject(NSPasteboardTypeFileURL.ID)
          .arrayByAddingObject(NSPasteboardTypePNG.ID)
          .arrayByAddingObject(NSPasteboardTypeTIFF.ID)
      )

    result.inner.setRestorable(false)
    result.inner.setCollectionBehavior(
      (result.inner.collectionBehavior and not (
        FullScreenPrimary or FullScreenAuxiliary
      )) or FullScreenNone
    )

    result.updateBackingScale(result.contentScale)
    windows.add(result)

    result.title = title
    result.size = size
    result.style = style

    # Center window on screen by default (macOS standard behavior).
    result.centerWindow()

    result.visible = visible

    result.minimizedState = result.inner.isMiniaturized

proc title*(window: Window): string =
  window.state.title

proc icon*(window: Window): Image =
  window.state.icon

proc nativeWindow*(window: Window): NSWindow =
  ## Returns the native AppKit window handle.
  window.inner

proc nativeView*(window: Window): NSView =
  ## Returns the native AppKit content view.
  window.inner.contentView

proc mousePos*(window: Window): IVec2 =
  window.state.mousePos

proc mouseInside*(window: Window): bool =
  ## True while the cursor is over this window's content.
  window.state.mouseInside

proc mousePrevPos*(window: Window): IVec2 =
  window.state.mousePrevPos

proc mouseDelta*(window: Window): IVec2 =
  window.state.perFrame.mouseDelta

proc scrollDelta*(window: Window): Vec2 =
  window.state.perFrame.scrollDelta * 10

proc runeInputEnabled*(window: Window): bool =
  window.state.runeInputEnabled

proc cursor*(window: Window): Cursor =
  window.state.cursor

proc imeCursorIndex*(window: Window): int =
  window.state.imeCursorIndex

proc imeCompositionString*(window: Window): string =
  window.state.imeCompositionString

proc closeRequested*(window: Window): bool =
  window.state.closeRequested

proc closed*(window: Window): bool =
  window.state.closed

proc buttonDown*(window: Window): ButtonView =
  window.state.buttonDown.ButtonView

proc buttonPressed*(window: Window): ButtonView =
  window.state.perFrame.buttonPressed.ButtonView

proc buttonReleased*(window: Window): ButtonView =
  window.state.perFrame.buttonReleased.ButtonView

proc buttonToggle*(window: Window): ButtonView =
  window.state.buttonToggle.ButtonView

proc getClipboardContentKinds*(): set[ClipboardContentKind] =
  init()
  autoreleasepool:
    let
      pboard = NSPasteboard.generalPasteboard()
      types = pboard.types

    if types.int == 0:
      return

    if types.containsObject(NSPasteboardTypeString.ID):
      result.incl TextContent
    if types.containsObject(NSPasteboardTypePNG.ID) or
        types.containsObject(NSPasteboardTypeTIFF.ID):
      result.incl ImageContent

proc readPasteboardImage(pboard: NSPasteboard): Image =
  ## Decodes a PNG or TIFF supplied by clipboard or native image dragging.
  autoreleasepool:
    let types = pboard.types

    if types.int == 0:
      return

    if types.containsObject(NSPasteboardTypePNG.ID):
      let data = pboard.dataForType(NSPasteboardTypePNG)
      if data.int != 0:
        try:
          return decodePng(data.bytes, data.length.int).convertToImage()
        except PixieError:
          discard

    if not types.containsObject(NSPasteboardTypeTIFF.ID):
      return

    let data = pboard.dataForType(NSPasteboardTypeTIFF)
    if data.int == 0:
      return

    let bitmap = NSBitmapImageRep.alloc().initWithData(data)
    if bitmap.int == 0:
      return
    defer:
      bitmap.ID.release()

    let pngData = bitmap.representationUsingType(
      NSBitmapImageFileTypePNG,
      0.NSDictionary
    )
    if pngData.int == 0:
      return

    try:
      result = decodePng(pngData.bytes, pngData.length.int).convertToImage()
    except PixieError:
      return

proc getClipboardImage*(): Image =
  ## Reads a PNG or TIFF image from the system pasteboard.
  init()
  readPasteboardImage(NSPasteboard.generalPasteboard())

proc getClipboardString*(): string =
  ## Gets the clipboard content as a string.
  init()
  autoreleasepool:
    let
      pboard = NSPasteboard.generalPasteboard()
      types = pboard.types

    if types.int == 0:
      return

    if not types.containsObject(NSPasteboardTypeString.ID):
      return

    let value = pboard.stringForType(NSPasteboardTypeString)
    if value.int == 0:
      return

    result = $value

proc setClipboardImage*(image: Image) {.raises: [WindyError].} =
  ## Copies lossless image pixels to the native pasteboard as PNG.
  if image == nil or image.width <= 0 or image.height <= 0:
    raise newException(WindyError, "Cannot copy an empty clipboard image")
  var encoded: string
  try:
    encoded = image.encodePng()
  except PixieError as error:
    raise newException(WindyError, "Could not encode clipboard image: " &
      error.msg)
  init()
  autoreleasepool:
    let
      pboard = NSPasteboard.generalPasteboard()
      data = NSData.dataWithBytes(encoded[0].addr, encoded.len)
    pboard.clearContents()
    if not pboard.setData(data, NSPasteboardTypePNG):
      raise newException(WindyError, "Could not write clipboard image")


proc setClipboardString*(value: string) =
  ## Sets the clipboard content to the given string.
  init()
  autoreleasepool:
    let pboard = NSPasteboard.generalPasteboard
    pboard.clearContents()
    pboard.setString(@value, NSPasteboardTypeString)

proc getScreens*(): seq[Screen] =
  ## Queries and returns the currently connected screens.
  init()
  autoreleasepool:
    let screensArray = NSScreen.screens
    for i in 0 ..< screensArray.count.int:
      let
        screen = screensArray[i].NSScreen
        frame = screen.frame
      result.add Screen(
        left: frame.origin.x.int,
        right: frame.origin.x.int + frame.size.width.int,
        top: frame.origin.y.int,
        bottom: frame.origin.y.int + frame.size.height.int,
        primary: i == 0
      )

proc getConfigHome*(appName: string): string =
  ## Returns the platform-appropriate user config directory for the given app name.
  ## For macOS: Returns ~/Library/Application Support/<appName>.
  result = (getHomeDir() / "Library" / "Application Support" / appName).normalizePath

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

proc openTempTextFile*(title, text: string) =
  ## Open a text file in the default text editor.
  try:
    createDir("tmp")
    let path = "tmp" / title
    writeFile(path, text)
    let process = startProcess(
      "open",
      args = ["-a", "TextEdit", "--", path],
      options = {poUsePath, poParentStreams}
    )
    defer:
      process.close()
    if process.waitForExit() != 0:
      raise newException(WindyError, "Unable to open temporary text file")
  except IOError, OSError:
    raise newException(WindyError, getCurrentExceptionMsg())

proc openUrl*(url: string) =
  ## Open a URL in the default web browser.
  let process = startProcess("open", args = ["--", url],
    options = {poUsePath, poParentStreams})
  defer: process.close()
  discard process.waitForExit()

proc fileDialogExtensions(filters: seq[FileDialogFilter]): seq[string] =
  ## Collects unique file extensions without wildcards or dots.
  for filter in filters:
    for part in filter.extensions.split({';', ','}):
      var ext = part.strip()
      while ext.startsWith("*"):
        ext.removePrefix("*")
      while ext.startsWith("."):
        ext.removePrefix(".")
      if ext.len > 0 and ext != "*" and ext notin result:
        result.add(ext)

proc directoryURLForDialog(path: string): NSURL =
  ## Returns a directory URL for dialogs, using the parent if needed.
  if path.len == 0:
    return 0.NSURL
  var dirPath = path
  var isDir = false
  let exists = NSFileManager.defaultManager().fileExistsAtPath(
    @dirPath,
    isDir.addr
  )
  if exists and not isDir:
    dirPath = $((@dirPath).stringByDeletingLastPathComponent())
  result = NSURL.fileURLWithPath(@dirPath, true)

proc allowedFileTypes(filters: seq[FileDialogFilter]): NSArray =
  ## Builds an NSArray of allowed file extensions for panels.
  let exts = fileDialogExtensions(filters)
  if exts.len == 0:
    return 0.NSArray
  result = (@(exts.join(","))).componentsSeparatedByString(@",")

proc alertDialog*(title, message: string) =
  ## Pops a blocking alert dialog.
  init()
  autoreleasepool:
    let alert = NSAlert.new()
    alert.setMessageText(@title)
    alert.setInformativeText(@message)
    discard alert.runModal()

proc unsavedChangesDialog*(documentName: string): ConfirmKind =
  ## Ask whether to save, discard, or cancel before losing edits.
  init()
  result = ConfirmCancel
  autoreleasepool:
    let alert = NSAlert.new()
    alert.setMessageText(@"Do you want to save your changes?")
    alert.setInformativeText(
      @("Your changes to \"" & documentName &
        "\" will be lost if you don't save them.")
    )
    discard alert.addButtonWithTitle(@"Save")
    discard alert.addButtonWithTitle(@"Don't Save")
    discard alert.addButtonWithTitle(@"Cancel")
    case alert.runModal()
    of NSAlertFirstButtonReturn:
      result = ConfirmYes
    of NSAlertSecondButtonReturn:
      result = ConfirmNo
    else:
      result = ConfirmCancel

proc openFileDialog*(
  title = "Open File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = ""
): string =
  ## Shows a native open-file dialog. Returns "" if canceled.
  init()
  result = ""
  autoreleasepool:
    let panel = NSOpenPanel.openPanel()
    panel.setCanChooseFiles(true)
    panel.setCanChooseDirectories(false)
    panel.setAllowsMultipleSelection(false)
    panel.setTitle(@title)
    let dirUrl = directoryURLForDialog(defaultPath)
    if dirUrl.int != 0:
      panel.setDirectoryURL(dirUrl)
    let types = allowedFileTypes(filters)
    if types.int != 0:
      panel.setAllowedFileTypes(types)
    if panel.runModal() == NSModalResponseOK:
      let urls = panel.URLs()
      if urls.int != 0 and urls.count > 0:
        let url = urls.firstObject().NSURL
        if url.int != 0:
          result = $url.path()

proc saveFileDialog*(
  title = "Save File",
  filters: seq[FileDialogFilter] = @[],
  defaultPath = "",
  defaultName = ""
): string =
  ## Shows a native save-file dialog. Returns "" if canceled.
  init()
  result = ""
  autoreleasepool:
    let panel = NSSavePanel.savePanel()
    panel.setCanCreateDirectories(true)
    panel.setTitle(@title)
    if defaultName.len > 0:
      panel.setNameFieldStringValue(@defaultName)
    let dirUrl = directoryURLForDialog(defaultPath)
    if dirUrl.int != 0:
      panel.setDirectoryURL(dirUrl)
    let types = allowedFileTypes(filters)
    if types.int != 0:
      panel.setAllowedFileTypes(types)
    if panel.runModal() == NSModalResponseOK:
      let url = panel.URL()
      if url.int != 0:
        result = $url.path()

proc touches*(window: Window): seq[TouchContact] =
  @[]

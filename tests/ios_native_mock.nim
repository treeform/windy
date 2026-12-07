import
  pixie,
  ../src/windy/common, ../src/windy/platforms/ios/events
export events

var
  callbacks*: NativeCallbacks
  nativeReady*: bool
  keyboardVisible*: bool
  renderingStopped*: bool
  textInput*: TextInputState
  keyboardOcclusion*: float32
  eventWakeCount*: int
  frameRequestCount*: int
  frameDelay*: int
  continuousFrames* = true
  textMenuBounds*: Rect
  textMenuActions*: set[TextEditAction]
  textMenuCallback*: TextEditActionCallback
  clipboard: string
  clipboardImage: Image

proc runNativeApplication*(
  argc: cint, argv: ptr cstring, handlers: NativeCallbacks
): cint =
  ## Initializes a deterministic host without loading UIKit on the Mac.
  callbacks = handlers
  nativeReady = true
  callbacks.onInitialize()
  callbacks.onResize(640, 480, 2)
  callbacks.onFocus(true)

proc nativeMetalView*(): pointer =
  ## Returns a sentinel handle once the host creates its view.
  if nativeReady:
    cast[pointer](1)
  else:
    nil

proc nativeViewController*(): pointer =
  ## Returns a sentinel controller handle.
  cast[pointer](2)

proc nativeSize*(): tuple[width, height: int32] =
  ## Returns the initial mock drawable size.
  (640'i32, 480'i32)

proc nativeScale*(): float32 =
  ## Returns a Retina display scale for unit tests.
  2

proc nativeSafeAreaInsets*(): tuple[top, right, bottom, left: float32] =
  ## Returns distinct pixel insets so field ordering can be checked.
  (10'f, 20'f, 30'f, 40'f)

proc nativeKeyboardOcclusionHeight*(): float32 =
  ## Returns the mock keyboard overlap in framebuffer pixels.
  keyboardOcclusion

proc setNativeTextInputState*(state: TextInputState) =
  ## Records the editor published for native keyboard and IME services.
  textInput = state

proc pasteNativeTextInput*(): bool =
  ## Replaces the active selection with the mock clipboard string.
  if not keyboardVisible or textInput.id.len == 0 or clipboard.len == 0:
    return false
  callbacks.onTextEdit(TextInputEdit(
    kind: ReplaceText, start: textInput.selectionStart,
    length: textInput.selectionEnd - textInput.selectionStart, text: clipboard
  ))
  true

proc dismissNativeTextEditMenu*() =
  ## Invalidates the simulated native menu without changing keyboard state.
  textMenuCallback = nil
  textMenuActions = {}

proc showNativeTextEditMenu*(
  bounds: Rect, actions: set[TextEditAction], callback: TextEditActionCallback
): bool =
  ## Records editing menu requests for lifecycle and action tests.
  textMenuBounds = bounds
  textMenuActions = actions
  textMenuCallback = callback
  true

proc wakeNativeEvents*() {.raises: [], gcsafe.} =
  ## Records event wakes without starting an application event loop.
  inc eventWakeCount

proc nativeContinuousRendering*(): bool =
  ## Reports the configured callback policy without a display link.
  continuousFrames

proc setNativeContinuousRendering*(enabled: bool) =
  ## Stores the application's selected native frame policy.
  continuousFrames = enabled

proc requestNativeFrame*(delayMs = 0) {.raises: [], gcsafe.} =
  ## Observes automatic input wakes and explicit application deadlines.
  inc frameRequestCount
  frameDelay = delayMs

proc setNativeKeyboardVisible*(visible: bool) =
  ## Records software keyboard visibility requests.
  keyboardVisible = visible

proc stopNativeRendering*() =
  ## Records that drawing has been stopped after close or an error.
  renderingStopped = true
  dismissNativeTextEditMenu()

proc nativeClipboardText*(): string =
  ## Returns the mock clipboard contents.
  clipboard

proc setNativeClipboardText*(text: string) =
  ## Stores clipboard text without touching the user's pasteboard.
  clipboard = text
  clipboardImage = nil

proc nativeHasClipboardText*(): bool =
  ## Reports whether the mock clipboard contains text.
  clipboard.len > 0

proc nativeClipboardImage*(): Image =
  ## Returns the mock clipboard image.
  clipboardImage

proc setNativeClipboardImage*(image: Image) =
  ## Stores clipboard pixels without accessing the user's pasteboard.
  clipboardImage = image
  clipboard.setLen(0)

proc nativeHasClipboardImage*(): bool =
  ## Reports whether the mock clipboard contains an image.
  clipboardImage != nil

import ../apple/foundation

type
  FrameCallback = proc() {.cdecl.}
  NSTimeInterval = distinct float64
  NSProcessInfo = distinct int

var
  frameTarget: ID
  frameTimer: NSTimer
  frameDeadline = Inf
  nextFrame: float64
  frameCallback: FrameCallback
  framesEnabled: bool

objc:
  proc processInfo(class: typedesc[NSProcessInfo]): NSProcessInfo
  proc systemUptime(self: NSProcessInfo): NSTimeInterval
  proc timerWithTimeInterval(
    class: typedesc[NSTimer],
    x: float64,
    target: ID,
    selector: SEL,
    userInfo: ID,
    repeats: bool
  ): NSTimer
  proc setTolerance(self: NSTimer, x: float64)

proc frameFired(self: ID, cmd: SEL, timer: NSTimer) {.cdecl.} =
  ## Runs the current one-shot callback and preserves the 60 Hz limit.
  if timer.int != frameTimer.int:
    return
  frameTimer = NSTimer(0)
  frameDeadline = Inf
  if framesEnabled and frameCallback != nil:
    nextFrame = NSProcessInfo.processInfo.systemUptime.float64 + 1.0 / 60.0
    frameCallback()

proc scheduleFrame(delayMs: cint) {.raises: [], gcsafe.} =
  ## Keeps the earliest requested frame using a one-shot main run loop timer.
  if not framesEnabled or frameCallback == nil:
    return
  let
    now = NSProcessInfo.processInfo.systemUptime.float64
    deadline = max(now + max(0, delayMs).float64 / 1000.0, nextFrame)
    delay = max(0.0, deadline - now)
  if frameTimer.int != 0 and deadline >= frameDeadline:
    return
  frameTimer.invalidate()
  frameDeadline = deadline
  frameTimer = NSTimer.timerWithTimeInterval(
    delay,
    frameTarget,
    s"windyFrameFired:",
    ID(0),
    false
  )
  frameTimer.setTolerance(min(0.01, delay * 0.1))
  # The run loop retains the timer until it fires or is invalidated.
  NSRunLoop.mainRunLoop.addTimer(frameTimer, NSRunLoopCommonModes)

proc scheduleFrameOnMain(context: pointer) {.cdecl, raises: [], gcsafe.} =
  ## Schedules a frame requested by a background thread.
  scheduleFrame(cast[int](context).cint)

proc windyIosRequestFrame*(delayMs: cint) {.raises: [], gcsafe.} =
  ## Schedules the earliest requested frame from the main or a worker thread.
  if NSThread.isMainThread:
    scheduleFrame(delayMs)
  else:
    dispatchAsyncMain(cast[pointer](delayMs.int), scheduleFrameOnMain)

proc windyIosConfigureFrames*(callback: FrameCallback, enabled: cint) =
  ## Starts one-shot callbacks on activation and cancels them on deactivation.
  doAssert NSThread.isMainThread, "Frame configuration requires the main thread"
  frameCallback = callback
  let changed = framesEnabled != (enabled != 0)
  framesEnabled = enabled != 0
  if not framesEnabled:
    frameTimer.invalidate()
    frameTimer = NSTimer(0)
    frameDeadline = Inf
    nextFrame = 0
  elif changed:
    if frameTarget.int == 0:
      let cls = objc_allocateClassPair(
        objc_getClass("NSObject"),
        "WindyIosFrameTarget"
      )
      discard class_addMethod(
        cls, s"windyFrameFired:", cast[IMP](frameFired), "v@:@"
      )
      objc_registerClassPair(cls)
      frameTarget = cls.new()
    scheduleFrame(0)

import
  std/[math, monotimes, times],
  windy/platforms/apple/objc,
  windy/platforms/ios/frames

{.passL: "-framework CoreFoundation".}

type
  CFRunLoop = distinct pointer
  CFRunLoopTimer = distinct pointer
  CFString = distinct pointer
  CFRunLoopTimerCallback = proc(timer: CFRunLoopTimer, info: pointer) {.cdecl.}

var
  kCFRunLoopDefaultMode {.importc.}: CFString
  framesDrawn, remaining: int
  renewing: bool
  lastRenewal: MonoTime
  shortestRenewal: float64

proc CFRunLoopGetMain(): CFRunLoop {.importc.}
proc CFAbsoluteTimeGetCurrent(): float64 {.importc.}
proc CFRunLoopTimerCreate(
  allocator: pointer,
  fireDate, interval: float64,
  flags: uint,
  order: int,
  callback: CFRunLoopTimerCallback,
  context: pointer
): CFRunLoopTimer {.importc.}
proc CFRunLoopAddTimer(
  runLoop: CFRunLoop,
  timer: CFRunLoopTimer,
  mode: CFString
) {.importc.}
proc CFRunLoopRunInMode(
  mode: CFString, seconds: float64, returnAfterSourceHandled: bool
): int32 {.importc.}
proc CFRelease(value: pointer) {.importc.}

proc secondsSince(start: MonoTime): float64 =
  ## Measures elapsed time independently of the system clock.
  (getMonoTime() - start).inNanoseconds.float64 / 1_000_000_000

proc frame() {.cdecl.} =
  ## Counts one-shot callbacks and optionally requests the next frame.
  inc framesDrawn
  if remaining > 0:
    dec remaining
    windyIosRequestFrame(20)
  if renewing:
    if lastRenewal.ticks > 0:
      shortestRenewal = min(shortestRenewal, secondsSince(lastRenewal))
    lastRenewal = getMonoTime()
    windyIosRequestFrame(0)

proc timerSentinel(timer: CFRunLoopTimer, info: pointer) {.cdecl.} =
  ## Keeps the main run loop alive for the duration of an idle check.
  discard

proc waitFor(seconds: float64) =
  ## Lets the main run loop process native frame timers for the given interval.
  let sentinel = CFRunLoopTimerCreate(
    nil,
    CFAbsoluteTimeGetCurrent() + seconds,
    0,
    0,
    0,
    timerSentinel,
    nil
  )
  CFRunLoopAddTimer(CFRunLoopGetMain(), sentinel, kCFRunLoopDefaultMode)
  discard CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false)
  CFRelease(cast[pointer](sentinel))

proc requestFromWorker() {.thread.} =
  ## Requests one frame from a background thread.
  windyIosRequestFrame(0)

proc main() =
  ## Verifies activation, coalescing, renewal, wakeup, and deactivation.
  echo "Testing an on-demand activation draws once then sleeps."
  windyIosConfigureFrames(frame, 1)
  waitFor(0.05)
  doAssert framesDrawn == 1
  var before = framesDrawn
  waitFor(1.0)
  doAssert framesDrawn == before
  echo "Idle callback count over one second: 0"

  echo "Testing later requests do not postpone an existing deadline."
  windyIosRequestFrame(100)
  windyIosRequestFrame(1000)
  waitFor(0.03)
  doAssert framesDrawn == before
  waitFor(0.15)
  doAssert framesDrawn == before + 1

  echo "Testing callbacks may renew animation and later return to sleep."
  before = framesDrawn
  remaining = 2
  windyIosRequestFrame(0)
  waitFor(0.15)
  doAssert framesDrawn == before + 3
  waitFor(0.1)
  doAssert framesDrawn == before + 3

  echo "Testing immediate requests coalesce and replace delayed work."
  before = framesDrawn
  windyIosRequestFrame(1000)
  for _ in 0 ..< 100:
    windyIosRequestFrame(0)
  waitFor(0.05)
  doAssert framesDrawn == before + 1
  waitFor(0.1)
  doAssert framesDrawn == before + 1

  echo "Testing worker completions wake the main application callback."
  before = framesDrawn
  var worker: Thread[void]
  createThread(worker, requestFromWorker)
  joinThread(worker)
  waitFor(0.1)
  doAssert framesDrawn == before + 1

  echo "Testing deactivation cancels pending callbacks until reactivation."
  before = framesDrawn
  windyIosRequestFrame(40)
  windyIosConfigureFrames(frame, 0)
  windyIosRequestFrame(0)
  waitFor(0.1)
  doAssert framesDrawn == before
  windyIosConfigureFrames(frame, 1)
  waitFor(0.05)
  doAssert framesDrawn == before + 1

  echo "Testing immediate animation renewals retain the 60 Hz frame bound."
  before = framesDrawn
  renewing = true
  shortestRenewal = Inf
  let start = getMonoTime()
  windyIosRequestFrame(0)
  waitFor(0.5)
  let elapsed = secondsSince(start)
  renewing = false
  let animationFrames = framesDrawn - before
  echo "Immediate animation callbacks in ", elapsed, " seconds: ",
    animationFrames
  doAssert animationFrames >= 5 and animationFrames <= ceil(elapsed * 60).int + 1
  doAssert shortestRenewal >= 0.015
  windyIosConfigureFrames(nil, 0)
  before = framesDrawn
  waitFor(0.05)
  doAssert framesDrawn == before
  echo "Native iOS frame scheduling checks passed."

autoreleasepool:
  main()

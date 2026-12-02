import
  std/[math, monotimes, times],
  windy,
  windy/platforms/ios/uidefs

type
  Phase = enum
    ContinuousStart, ContinuousDone, IdleStart, IdleDone, DelayDone, WakeDone,
    Deactivated, Reactivated, AnimationDone
  DispatchCallback = proc(context: pointer) {.cdecl.}

var
  window: Window
  frames, baseline: int
  renewing: bool
  animationStart: MonoTime
  worker: Thread[void]

proc dispatchGetMainQueue(): pointer {.
  importc: "dispatch_get_main_queue", header: "<dispatch/dispatch.h>".}
  ## Retrieves the queue used by UIKit's main loop.

proc dispatchTime(whenValue: uint64, delayNs: int64): uint64 {.
  importc: "dispatch_time", header: "<dispatch/dispatch.h>".}
  ## Creates a deadline expressed in the native dispatch clock.

proc dispatchAfter(
  deadline: uint64, queue, context: pointer, callback: DispatchCallback
) {.importc: "dispatch_after_f", header: "<dispatch/dispatch.h>".}
  ## Schedules a check without blocking MetalKit or the timer being tested.

objc:
  proc delegate(self: UIScene): ID
  proc sceneWillResignActive(self: ID, x: UIScene)
  proc sceneDidBecomeActive(self: ID, x: UIScene)

proc setSceneActive(active: bool) =
  ## Exercises the backend's actual UIKit lifecycle handlers.
  let
    view = MTKView(cast[int](window.metalView()))
    scene = view.asView().window().windowScene().asScene()
    delegate = scene.delegate()
  doAssert delegate.int != 0
  if active:
    delegate.sceneDidBecomeActive(scene)
  else:
    delegate.sceneWillResignActive(scene)

proc workerWake() {.thread.} =
  ## Requests an application frame from a background thread.
  wakeEvents()

proc measure(context: pointer) {.cdecl.}
  ## Advances the checks while UIKit continues to own the event loop.

proc measureAfter(delayMs: int, phase: Phase) =
  ## Schedules the next callback check while leaving the event loop idle.
  dispatchAfter(
    dispatchTime(0, delayMs.int64 * 1_000_000),
    dispatchGetMainQueue(),
    cast[pointer](phase.ord),
    measure
  )

proc measure(context: pointer) {.cdecl.} =
  ## Checks each stage against the count delivered by the actual MetalKit view.
  try:
    let phase = Phase(cast[int](context))
    case phase
    of ContinuousStart:
      baseline = frames
      measureAfter(1000, ContinuousDone)
    of ContinuousDone:
      let count = frames - baseline
      echo "Continuous idle MetalKit callbacks in 1 second: ", count
      doAssert count >= 10
      window.continuousRendering = false
      measureAfter(150, IdleStart)
    of IdleStart:
      baseline = frames
      measureAfter(1000, IdleDone)
    of IdleDone:
      echo "On-demand idle MetalKit callbacks in 1 second: ", frames - baseline
      doAssert frames == baseline
      window.requestFrame(100)
      window.requestFrame(1000)
      measureAfter(250, DelayDone)
    of DelayDone:
      doAssert frames == baseline + 1
      echo "Delayed request delivered one MetalKit callback"
      createThread(worker, workerWake)
      measureAfter(200, WakeDone)
    of WakeDone:
      joinThread(worker)
      doAssert frames == baseline + 2
      echo "Worker wake delivered one MetalKit callback"
      window.requestFrame(40)
      setSceneActive(false)
      measureAfter(150, Deactivated)
    of Deactivated:
      doAssert frames == baseline + 2
      echo "Deactivation cancelled the pending MetalKit callback"
      setSceneActive(true)
      measureAfter(150, Reactivated)
    of Reactivated:
      doAssert frames == baseline + 3
      baseline = frames
      animationStart = getMonoTime()
      renewing = true
      window.requestFrame()
      measureAfter(500, AnimationDone)
    of AnimationDone:
      renewing = false
      let
        elapsed = (getMonoTime() - animationStart).inNanoseconds.float64 / 1e9
        count = frames - baseline
      echo "Immediate animation callbacks in ", elapsed, " seconds: ", count
      doAssert count >= 5 and count <= ceil(elapsed * 60).int + 1
      window.close()
      echo "Actual MetalKit on-demand callback checks passed."
      quit(0)
  except Exception as error:
    # Never unwind a Nim exception through the dispatch queue.
    quit(error.msg, 1)

runApplication(proc() =
  window = newWindow("Frame Checks", ivec2(640, 480))
  doAssert window.continuousRendering
  window.onFrame = proc() =
    # Count the application's callback without presenting a GPU drawable.
    inc frames
    if renewing:
      window.requestFrame()
  measureAfter(300, ContinuousStart)
)

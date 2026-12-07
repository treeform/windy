import std/[monotimes, times]

include "../src/windy/platforms/ios/textservices.nim"

{.passL: "-framework CoreFoundation".}

type
  ResponderState = object
    responder, retainResponder: bool
    rejectedAcquisitions, acquisitions, resignations: int
  ObservedTextEdit = tuple[kind: cint, replacement: string, start, length: int]
  ObservedTextKey = tuple[usage, pressed: cint, modifiers: uint]

var
  simulatedResponder: ResponderState
  observedTextEdits: seq[ObservedTextEdit]
  observedTextKeys: seq[ObservedTextKey]
  queueDrained: bool
  testRunLoopDefaultMode {.importc: "kCFRunLoopDefaultMode",
    header: "<CoreFoundation/CoreFoundation.h>".}: pointer

proc testMainQueue(): pointer {.importc: "dispatch_get_main_queue", cdecl,
    header: "<dispatch/dispatch.h>".}
  ## Returns the queue that processes UIKit retry callbacks.

proc testDispatchAsync(
  queue, context: pointer,
  callback: proc(context: pointer) {.cdecl.}
) {.importc: "dispatch_async_f", cdecl, header: "<dispatch/dispatch.h>".}
  ## Posts a sentinel to the dispatch main queue.

proc testRunLoopInMode(
  mode: pointer,
  seconds: cdouble,
  returnAfterSourceHandled: bool
): cint {.importc: "CFRunLoopRunInMode", cdecl,
    header: "<CoreFoundation/CoreFoundation.h>".}
  ## Lets Foundation service UIKit and the dispatch main queue.

objc:
  proc insertText(self: UITextView, x: NSString)
    ## Exercises the native Objective-C insertion entry point.
  proc deleteBackward(self: UITextView)
    ## Exercises the native Objective-C deletion entry point.

proc mockIsFirstResponder(self: ID, selector: SEL): bool {.cdecl.} =
  ## Simulates UIKit retaining its responder flag across scene suspension.
  simulatedResponder.responder

proc mockBecomeFirstResponder(self: ID, selector: SEL): bool {.cdecl.} =
  ## Rejects a controlled number of requests without opening a real keyboard.
  inc simulatedResponder.acquisitions
  if simulatedResponder.rejectedAcquisitions > 0:
    dec simulatedResponder.rejectedAcquisitions
    return false
  simulatedResponder.responder = true
  true

proc mockResignFirstResponder(self: ID, selector: SEL): bool {.cdecl.} =
  ## Keeps stale ownership when modeling an interrupted transition.
  inc simulatedResponder.resignations
  if simulatedResponder.retainResponder:
    return false
  simulatedResponder.responder = false
  true

proc installTestClass(): Class =
  ## Builds a UIKit text-view subclass with simulated responder transitions.
  result = objc_allocateClassPair(
    registerTextViewClass(), "WindyIosTestTextView", 0
  )
  doAssert result.int != 0
  when defined(arm64):
    const BoolMethod = "B@:"
  else:
    const BoolMethod = "c@:"
  doAssert class_addMethod(
    result, s"isFirstResponder", cast[IMP](mockIsFirstResponder), BoolMethod
  )
  doAssert class_addMethod(
    result,
    s"becomeFirstResponder",
    cast[IMP](mockBecomeFirstResponder),
    BoolMethod
  )
  doAssert class_addMethod(
    result,
    s"resignFirstResponder",
    cast[IMP](mockResignFirstResponder),
    BoolMethod
  )
  objc_registerClassPair(result)

proc newEditor(cls: Class): UITextView =
  ## Replaces the editor so an old retry cannot follow a new responder.
  result = newTextView(cls)
  simulatedResponder = ResponderState()
  editor.fieldIdentity.setString(@"composer")
  result.setText(@"café draft")
  result.setSelectedRange(NSRange(location: 2, length: 3))
  windyIosSetTextInputActive(1)

proc finishDraining(context: pointer) {.cdecl.} =
  ## Marks the main-queue sentinel as executed.
  queueDrained = true

proc drainMainQueue() =
  ## Services every retry posted before the sentinel.
  queueDrained = false
  testDispatchAsync(testMainQueue(), nil, finishDraining)
  let deadline = getMonoTime() + initDuration(seconds = 1)
  while not queueDrained and getMonoTime() < deadline:
    discard testRunLoopInMode(testRunLoopDefaultMode, 0.01, false)
  doAssert queueDrained

proc publishEditor(host: UIView, identity: string) =
  ## Exercises field replacement and clearing through the native bridge.
  windyIosSetTextInputState(
    cast[pointer](host.int),
    identity.cstring,
    "draft",
    5,
    1,
    3,
    0,
    0,
    100,
    40,
    1,
    0,
    nil,
    nil
  )

proc recordEdit(
  kind: cint, replacement: cstring, byteLength: csize_t, start, length: int
) {.cdecl.} =
  ## Copies the callback's byte slice and scalar range into the test log.
  var value = newString(byteLength.int)
  if value.len > 0:
    copyMem(value[0].addr, replacement, value.len)
  observedTextEdits.add((kind, value, start, length))

proc recordKey(usage, pressed: cint, modifiers: uint) {.cdecl.} =
  ## Records a software-keyboard command sent to Windy.
  observedTextKeys.add((usage, pressed, modifiers))

proc checkNativeEdits(cls: Class) =
  ## Exercises UIKit insertion, deletion, and Return through the Nim bridge.
  const Source = "a😀b"
  let
    host = UIView.new()
    view = newEditor(cls)
  defer: host.ID.release()
  windyIosSetTextInputState(
    cast[pointer](host.int),
    "composer",
    Source,
    Source.len.csize_t,
    1,
    2,
    0,
    0,
    100,
    40,
    1,
    0,
    recordEdit,
    recordKey
  )
  doAssert windyIosSetTextKeyboardVisible(1) == 1

  view.insertText(@"🧪")
  doAssert view.text.isEqualToString(@"a🧪b")
  doAssert observedTextEdits == @[
    (0.cint, "🧪", 1, 1), (1.cint, "", 2, 0)
  ]

  observedTextEdits.setLen(0)
  view.deleteBackward()
  doAssert view.text.isEqualToString(@"ab")
  doAssert observedTextEdits == @[(0.cint, "", 1, 1), (1.cint, "", 1, 0)]

  observedTextEdits.setLen(0)
  view.insertText(@"\n")
  doAssert view.text.isEqualToString(@"ab")
  doAssert observedTextEdits.len == 0
  doAssert observedTextKeys == @[(0x28.cint, 1.cint, uint.high),
    (0x28.cint, 0.cint, uint.high)]

autoreleasepool:
  let cls = installTestClass()

  echo "Testing that a rejected acquisition retries once."
  discard newEditor(cls)
  simulatedResponder.rejectedAcquisitions = 1
  doAssert windyIosSetTextKeyboardVisible(1) == 1
  doAssert simulatedResponder.acquisitions == 1
  doAssert not simulatedResponder.responder
  for _ in 0 ..< 10:
    discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 1
  drainMainQueue()
  doAssert simulatedResponder.acquisitions == 2
  doAssert simulatedResponder.responder
  for _ in 0 ..< 10:
    discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 2

  echo "Testing that a later request can recover after both attempts fail."
  discard newEditor(cls)
  simulatedResponder.rejectedAcquisitions = 3
  discard windyIosSetTextKeyboardVisible(1)
  drainMainQueue()
  doAssert simulatedResponder.acquisitions == 2
  doAssert not simulatedResponder.responder
  discard windyIosSetTextKeyboardVisible(1)
  drainMainQueue()
  doAssert simulatedResponder.acquisitions == 3
  doAssert not simulatedResponder.responder
  discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 4
  doAssert simulatedResponder.responder

  echo "Testing that activation recovers stale ownership and preserves selection."
  let selectionView = newEditor(cls)
  discard windyIosSetTextKeyboardVisible(1)
  simulatedResponder.retainResponder = true
  editor.keyboardFrame = CGRect(
    origin: CGPoint(x: 0, y: 200),
    size: CGSize(width: 400, height: 300)
  )
  windyIosSetTextInputActive(0)
  doAssert simulatedResponder.responder
  doAssert editor.keyboardFrame.size.height == 0
  discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 1
  windyIosSetTextInputActive(1)
  discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 2
  doAssert simulatedResponder.resignations == 2
  doAssert selectionView.text.isEqualToString(@"café draft")
  doAssert selectionView.selectedRange == NSRange(location: 2, length: 3)
  for _ in 0 ..< 10:
    discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 2
  doAssert simulatedResponder.resignations == 2

  echo "Testing that stale ownership survives two failed attempts and can recover."
  discard newEditor(cls)
  discard windyIosSetTextKeyboardVisible(1)
  simulatedResponder.retainResponder = true
  simulatedResponder.rejectedAcquisitions = 2
  windyIosSetTextInputActive(0)
  windyIosSetTextInputActive(1)
  discard windyIosSetTextKeyboardVisible(1)
  drainMainQueue()
  doAssert simulatedResponder.acquisitions == 3
  doAssert simulatedResponder.responder
  doAssert editor.keyboardAcquisitionFailed
  doAssert simulatedResponder.resignations == 3
  discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 4
  doAssert not editor.keyboardAcquisitionFailed
  doAssert simulatedResponder.resignations == 3

  echo "Testing that hidden and inactive editors cancel queued retries."
  for inactive in [false, true]:
    discard newEditor(cls)
    simulatedResponder.rejectedAcquisitions = 1
    discard windyIosSetTextKeyboardVisible(1)
    if inactive:
      windyIosSetTextInputActive(0)
    else:
      discard windyIosSetTextKeyboardVisible(0)
    drainMainQueue()
    doAssert simulatedResponder.acquisitions == 1
    doAssert not simulatedResponder.responder

  echo "Testing that changing or clearing a field cancels the old retry."
  let host = UIView.new()
  host.setFrame(CGRect(size: CGSize(width: 300, height: 400)))
  for clear in [false, true]:
    let view = newEditor(cls)
    host.addSubview(view.UIView)
    simulatedResponder.rejectedAcquisitions = 1
    discard windyIosSetTextKeyboardVisible(1)
    publishEditor(host, if clear: "" else: "replacement")
    drainMainQueue()
    doAssert simulatedResponder.acquisitions == 1
    doAssert not simulatedResponder.responder
    if clear:
      doAssert editor.fieldIdentity.length == 0
      doAssert not editor.keyboardWanted
    else:
      doAssert editor.fieldIdentity.isEqualToString(@"replacement")
      discard windyIosSetTextKeyboardVisible(1)
      doAssert simulatedResponder.acquisitions == 2
      doAssert simulatedResponder.responder
  host.ID.release()

  echo "Testing that a new scene invalidates a retry queued before suspension."
  discard newEditor(cls)
  simulatedResponder.rejectedAcquisitions = 1
  discard windyIosSetTextKeyboardVisible(1)
  windyIosSetTextInputActive(0)
  windyIosSetTextInputActive(1)
  discard windyIosSetTextKeyboardVisible(1)
  doAssert simulatedResponder.acquisitions == 2
  drainMainQueue()
  doAssert simulatedResponder.acquisitions == 2

  echo "Testing that a delayed paste cannot follow focus to another field."
  for clear in [false, true]:
    let
      host = UIView.new()
      previous = newEditor(cls).retain()
    defer:
      previous.release()
      host.release()
    host.addSubview(previous.UIView)
    discard windyIosSetTextKeyboardVisible(1)
    doAssert windyIosPasteResponder(cast[pointer](host)) == cast[pointer](previous)
    editor.receivedPaste = true
    if clear:
      publishEditor(host, "")
      doAssert windyIosPasteResponder(cast[pointer](host)) == nil
    publishEditor(host, if clear: "composer" else: "another")
    doAssert textView.int != previous.int
    previous.insertText(@"late clipboard")
    doAssert textView.text.isEqualToString(@"draft")
    doAssert observedTextEdits.len == 0

  echo "Testing native text edits and software keyboard commands."
  checkNativeEdits(cls)

echo "Native iOS keyboard recovery checks passed."

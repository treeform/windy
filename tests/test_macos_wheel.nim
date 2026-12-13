## Compare the same wheel events in Windy and a stock AppKit scroll view.
when defined(macosx):
  import std/[monotimes, times], windy, windy/platforms/macos/macdefs

  type
    NSScrollView = distinct NSView
    CATransaction = distinct NSObject

  objc:
    proc initWithFrame(self: NSView, x: NSRect): NSView
    proc eventWithCGEvent(class: typedesc[NSEvent], x: pointer): NSEvent
    proc scrollWheel(self: NSView, x: NSEvent)
    proc setHasVerticalScroller(self: NSScrollView, x: bool)
    proc setHasHorizontalScroller(self: NSScrollView, x: bool)
    proc setDocumentView(self: NSScrollView, x: NSView)
    proc lineScroll(self: NSScrollView): float64
    proc documentVisibleRect(self: NSScrollView): NSRect
    proc addSubview(self: NSView, x: NSView)
    proc scrollPoint(self: NSView, x: NSPoint)
    proc layoutSubtreeIfNeeded(self: NSView)
    proc flush(class: typedesc[CATransaction])
    proc runUntilDate(self: NSRunLoop, x: NSDate)

  proc CGEventCreateScrollWheelEvent2(source: pointer, units, axes: uint32,
    y, x, z: int32): pointer {.importc, header: "<CoreGraphics/CoreGraphics.h>".}
  proc CFRelease(value: pointer) {.importc, nodecl.}

  proc main() =
    let
      window = newWindow("Windy wheel benchmark", ivec2(320, 200), visible = false)
      view = window.nativeView
      scroller = NSScrollView.alloc().NSView.initWithFrame(view.bounds).NSScrollView
      document = NSView.alloc().initWithFrame(NSMakeRect(0, 0, 2000, 2000))
    defer:
      document.ID.release()
      scroller.ID.release()
      window.close()
    view.addSubview(scroller.NSView)
    scroller.setHasVerticalScroller(true)
    scroller.setHasHorizontalScroller(true)
    scroller.setDocumentView(document)
    view.layoutSubtreeIfNeeded()
    document.scrollPoint(NSMakePoint(500, 500))

    # Commit the clip view layout before measuring its first wheel event.
    CATransaction.flush()
    var calls = 0
    window.onScroll = proc() = inc calls
    # AppKit can lock a diagonal wheel gesture to its predominant axis.
    const samples = [
      (false, 1, 0), (false, -1, 0), (false, 0, -1), (false, 0, 1),
      (true, 12, 0), (true, -12, 0), (true, 0, -4), (true, 0, 4)
    ]
    for (precise, y, x) in samples:
      autoreleasepool:
        let
          # CGScrollEventUnit uses zero for pixels and one for lines.
          cg = CGEventCreateScrollWheelEvent2(nil, uint32(not precise), 2, y.int32, x.int32, 0)
          event = NSEvent.eventWithCGEvent(cg)
          origin = scroller.documentVisibleRect.origin
          previous = window.scrollDelta
          points = if precise: 1'f32 else: scroller.lineScroll.float32
          expected = vec2(x.float32, y.float32) * points
        defer: CFRelease(cg)
        doAssert event.hasPreciseScrollingDeltas == precise
        view.scrollWheel(event)
        scroller.NSView.scrollWheel(event)
        doAssert window.scrollDelta - previous == expected
        # NSView document coordinates have a bottom-left origin.
        let deadline = getMonoTime() + initDuration(seconds = 3)
        while true:
          let current = scroller.documentVisibleRect.origin
          let stock = vec2(origin.x - current.x, current.y - origin.y)
          if stock == expected:
            echo "AppKit=", stock, " Windy=", window.scrollDelta - previous,
              " precise=", precise
            break
          doAssert getMonoTime() < deadline, "AppKit moved " & $stock & ", expected " & $expected
          NSRunLoop.currentRunLoop.runUntilDate(NSDate.dateWithTimeIntervalSinceNow(0.01))
    doAssert calls == samples.len

  main()

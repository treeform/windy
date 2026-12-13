## Dispatches DOM wheel events to Windy's registered canvas listener in Chromium.
import windy

{.passL: "--pre-js tests/browser_wheel_profiles.js".}
{.emit: """
#include <emscripten.h>
EM_JS(int, wheelTestHost, (), {
  return wheelHosts.indexOf(wheelProfile);
});
EM_JS(int, wheelTestDispatch, (int mode, double x, double y), {
  const event = new WheelEvent('wheel', {
    deltaMode: mode, deltaX: x, deltaY: y, bubbles: true, cancelable: true
  });
  // Firefox can choose its compatibility units on the first property read.
  let firstRead;
  if (mode === WheelEvent.DOM_DELTA_LINE) {
    for (const [key, value] of Object.entries({ deltaMode: mode, deltaX: x, deltaY: y })) {
      Object.defineProperty(event, key, { get() {
        if (!firstRead) firstRead = key;
        return value;
      }});
    }
  }
  Module.canvas.dispatchEvent(event);
  return event.defaultPrevented && (mode !== WheelEvent.DOM_DELTA_LINE || firstRead === 'deltaMode');
});
EM_JS(void, wheelTestNext, (), {
  const index = wheelHosts.indexOf(wheelProfile);
  if (index + 1 < wheelHosts.length) {
    const url = new URL(location.href);
    url.searchParams.set('host', wheelHosts[index + 1]);
    location.replace(url);
  } else {
    fetch('/wheel-test-passed');
  }
});
""".}

proc host(): cint {.importc: "wheelTestHost", nodecl.}
proc dispatch(mode: cint, x, y: cdouble): cint {.importc: "wheelTestDispatch", nodecl.}
proc nextHost() {.importc: "wheelTestNext", nodecl.}

var calls: int

proc run() =
  let window = newWindow("Windy browser wheel")
  window.onScroll = proc() = inc calls
  doAssert window.contentScale == 2
  let page = window.size.vec2 / window.contentScale
  let (pixels, lines, pages) = case host()
    of 0: (vec2(3, 1.5), vec2(-3, -1), vec2(page.x / 8, -page.y / 16))
    of 1: (vec2(-100, 50), vec2(30, -10), -page)
    of 2: (vec2(20, -10), vec2(-9.6, 3.2), page * 0.2)
    else: raise newException(ValueError, "Unknown test host")

  proc check(expected: Vec2) =
    let actual = window.scrollDelta
    doAssert abs(actual.x - expected.x) < 0.001 and abs(actual.y - expected.y) < 0.001,
      "host=" & $host() & " expected " & $expected & " got " & $actual

  # Four high-resolution quarter steps in the same frame must sum to one.
  for step in 1 .. 4:
    doAssert dispatch(0, 25.0, -12.5) != 0
    check(pixels * (step.float32 / 4))
  doAssert calls == 4
  pollEvents()
  check(vec2(0))
  doAssert dispatch(1, -3, 1) != 0
  check(lines)
  pollEvents()
  doAssert dispatch(2, 1, 1) != 0
  check(pages)
  doAssert calls == 6
  nextHost()

run()

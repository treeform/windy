## Run with nim r -d:useCpu tests/test_windows_wheel.nim on Windows.
when defined(windows):
  import std/[strutils, widestrs], windy, windy/platforms/win32/windefs

  const
    EmSetSel = 0x00b1
    EmScrollCaret = 0x00b7
    EmGetLineCount = 0x00ba
    EmLineIndex = 0x00bb
    EmGetFirstVisibleLine = 0x00ce
    EsMultiline = 0x0004
    EsAutoVscroll = 0x0040

  proc wheelSetting(action: UINT): UINT =
    doAssert SystemParametersInfoW(action, 0, result.addr, 0) != 0

  proc sendWheel(handle: HWND, message: UINT, delta: int16) =
    let wparam = cast[uint16](delta).WPARAM shl 16
    discard SendMessageW(handle, message, wparam, 0)

  proc firstLine(edit: HWND): int =
    SendMessageW(edit, EmGetFirstVisibleLine, 0, 0).int

  proc main() =
    let
      window = newWindow("Windy wheel benchmark", ivec2(320, 240),
        vsync = false)
      lines = wheelSetting(SPI_GETWHEELSCROLLLINES)
      chars = wheelSetting(SPI_GETWHEELSCROLLCHARS)
    defer: window.close()

    # Use the normal child-control setup so USER32 lays out and scrolls the text.
    let
      editClass = newWideCString("EDIT")
      edit = CreateWindowExW(0, cast[LPCWSTR](editClass[0].addr), nil,
        WS_CHILD or WS_VISIBLE or WS_VSCROLL or EsMultiline or EsAutoVscroll,
        0, 0, 320, 240, window.getHWND, 0, GetModuleHandleW(nil), nil)
    doAssert edit != 0
    defer: discard DestroyWindow(edit)
    let content = newWideCString("line\r\n".repeat(240))
    doAssert SetWindowTextW(edit, cast[LPWSTR](content[0].addr)) != 0
    let
      rowCount = SendMessageW(edit, EmGetLineCount, 0, 0)
      middle = SendMessageW(edit, EmLineIndex, rowCount div 2, 0)
    doAssert rowCount >= 240 and middle > 0, "EDIT row count=" & $rowCount
    discard SetFocus(edit)
    discard SendMessageW(edit, EmSetSel, middle, middle)
    discard SendMessageW(edit, EmScrollCaret, 0, 0)
    pollEvents()
    let first = firstLine(edit)
    echo "EDIT fixture: ", rowCount, " rows, first visible row=", first
    doAssert first in 10 .. rowCount.int - 30, "EDIT needs room to scroll both ways"

    var observed: seq[Vec2]
    window.onScroll = proc() =
      observed.add(window.scrollDelta)
    echo "Windows wheel settings: lines/notch=", lines, ", characters/notch=", chars
    for (delta, count) in [(120'i16, 1), (-120'i16, 1), (30'i16, 4), (-30'i16, 4)]:
      pollEvents()
      observed.setLen(0)
      let start = firstLine(edit)
      for _ in 0 ..< count:
        edit.sendWheel(WM_MOUSEWHEEL, delta)
        window.getHWND.sendWheel(WM_MOUSEWHEEL, delta)
      let
        stock = start - firstLine(edit) # Positive means scrolling toward line zero.
        actual = window.scrollDelta.y
      echo "WM_MOUSEWHEEL ", count, " x ", delta, ": EDIT=", stock, " Windy=", actual
      # For normal line settings the viewport has room for the entire notch.
      # The stock EDIT chooses its own page size for unusually large settings.
      if lines <= 10:
        doAssert actual == stock.float32
        doAssert actual == delta.float32 * count.float32 * lines.float32 / 120
        if lines > 0:
          doAssert observed.len == count
          for i, value in observed:
            doAssert value == vec2(0, delta.float32 * (i + 1).float32 * lines.float32 / 120)

    if chars != WHEEL_PAGESCROLL:
      for delta in [-30'i16, 120'i16]:
        pollEvents()
        window.getHWND.sendWheel(WM_MOUSEHWHEEL, delta)
        doAssert window.scrollDelta == vec2(delta.float32 * chars.float32 / 120, 0)

    pollEvents()
    doAssert window.scrollDelta == vec2(0, 0)

  main()

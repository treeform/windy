## Run with nim r -d:useCpu tests/test_windows_wheel.nim on Windows.
when defined(windows):
  import std/strutils, windy, windy/platforms/win32/[utils, windefs]

  const
    EmLineScroll = 0x00b6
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
        visible = false, vsync = false)
      lines = wheelSetting(SPI_GETWHEELSCROLLLINES)
      chars = wheelSetting(SPI_GETWHEELSCROLLCHARS)
    defer: window.close()

    # A separate, stock multiline EDIT processes its own WM_MOUSEWHEEL messages.
    let
      editClass = "EDIT".wstr()
      edit = CreateWindowExW(0, cast[LPCWSTR](editClass[0].unsafeAddr), nil,
        WS_POPUP or WS_VSCROLL or EsMultiline or EsAutoVscroll, 0, 0, 320, 480,
        0, 0, GetModuleHandleW(nil), nil)
    doAssert edit != 0
    defer: discard DestroyWindow(edit)
    let content = "line\r\n".repeat(240).wstr()
    doAssert SetWindowTextW(edit, cast[LPWSTR](content[0].unsafeAddr)) != 0
    discard SendMessageW(edit, EmLineScroll, 0, 120)
    doAssert firstLine(edit) == 120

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

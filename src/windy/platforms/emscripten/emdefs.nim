# Allow Emscripten to do odd things with function pointers.
{.passC: "-Wno-incompatible-function-pointer-types".}

# Emscripten specific definitions

proc emscripten_set_main_loop*(f: proc() {.cdecl.}, a: cint, b: bool) {.importc.}

# Additional Emscripten functions that might be needed
proc emscripten_cancel_main_loop*() {.importc.}
proc emscripten_get_now*(): cdouble {.importc.}
proc emscripten_request_animation_frame_loop*(f: proc(time: cdouble): cint {.cdecl.}, userData: pointer): cint {.importc.}
proc emscripten_sleep*(ms: cuint) {.importc.}

# WebGL bindings
{.emit: """
#include <emscripten.h>
#include <emscripten/html5.h>
#include <GLES2/gl2.h>

EM_JS(int, get_window_width, (), {
  var canvas = (typeof Module !== 'undefined' && Module.canvas)
    ? Module.canvas
    : document.getElementById('canvas');
  if (canvas && canvas.clientWidth > 0) {
    return canvas.clientWidth;
  }
  return window.innerWidth;
});

EM_JS(int, get_window_height, (), {
  var canvas = (typeof Module !== 'undefined' && Module.canvas)
    ? Module.canvas
    : document.getElementById('canvas');
  if (canvas && canvas.clientHeight > 0) {
    return canvas.clientHeight;
  }
  return window.innerHeight;
});

EM_JS(int, get_canvas_width, (), {
  return Module.canvas.width;
});

EM_JS(int, get_canvas_height, (), {
  return Module.canvas.height;
});

EM_JS(void, setup_windy_runtime, (), {
  if (Module.canvas && !Module.canvas.windyContextHandlerAdded) {
    Module.canvas.addEventListener("webglcontextlost", function(e) {
      console.error("WebGL context lost. You will need to reload the page.");
      e.preventDefault();
    }, false);
    Module.canvas.windyContextHandlerAdded = true;
  }

  if (Module.canvas && !Module.canvas.windyResizeObserverAdded &&
      typeof ResizeObserver !== 'undefined') {
    var observer = new ResizeObserver(function() {
      window.dispatchEvent(new Event('resize'));
    });
    observer.observe(Module.canvas);
    Module.canvas.windyResizeObserverAdded = true;
  }

  if (!window.windyErrorHandlerAdded) {
    window.addEventListener("error", function() {
      console.info("Exception thrown, see JavaScript console");
    });
    window.windyErrorHandlerAdded = true;
  }
});

EM_JS(void, set_canvas_size, (int width, int height), {
  Module.canvas.width = width;
  Module.canvas.height = height;
  Module.canvas.style.width = "100%";
  Module.canvas.style.height = "100%";
});

EM_JS(void, make_canvas_focusable, (), {
  // Make canvas focusable by setting tabindex
  Module.canvas.tabIndex = 1;
  // Focus the canvas initially
  Module.canvas.focus();
});

EM_JS(void, request_pointer_lock, (), {
  // Browsers reject pointer lock outside a user gesture and for a moment
  // after the user exits it, so a refused request retries on later input.
  var canvas = Module.canvas;
  Module.windyWantsPointerLock = true;
  function attempt() {
    if (!Module.windyWantsPointerLock ||
      document.pointerLockElement === canvas) return;
    try {
      var request = canvas.requestPointerLock();
      if (request && request.catch) request.catch(function() {});
    } catch (error) {}
  }
  if (!Module.windyPointerLockRetry) {
    Module.windyPointerLockRetry = true;
    canvas.addEventListener('mousedown', attempt);
    canvas.addEventListener('mouseup', attempt);
    document.addEventListener('keydown', attempt);
  }
  attempt();
});

EM_JS(void, cancel_pointer_lock, (), {
  Module.windyWantsPointerLock = false;
});

EM_JS(void, set_document_title, (const char* title), {
  document.title = UTF8ToString(title);
});

EM_JS(int, get_window_url_length, (), {
  if (typeof location === 'undefined' || typeof location.href === 'undefined') return 1;
  var s = location.href;
  return lengthBytesUTF8(s) + 1; // include null terminator
});

EM_JS(int, get_window_url_into, (char* output, int maxLen), {
  var s = (typeof location !== 'undefined' && typeof location.href !== 'undefined') ? location.href : "";
  return stringToUTF8(s, output, maxLen);
});

EM_JS(double, get_device_pixel_ratio, (), {
  return window.devicePixelRatio || 1.0;
});

EM_JS(void, open_temp_text_file, (const char* title, const char* text), {
  const win = window.open('', '_blank');
  if (!win) {
    console.error("Popup blocked");
    return;
  }
  const titleUtf8 = UTF8ToString(title);
  const textUtf8 = UTF8ToString(text);
  win.document.title = titleUtf8;
  const pre = win.document.createElement('pre');
  pre.innerText = textUtf8;
  win.document.body.appendChild(pre);
});

EM_JS(void, open_url, (const char* url), {
  const urlUtf8 = UTF8ToString(url);
  window.open(urlUtf8, '_blank');
});

EM_JS(void, write_clipboard_text, (const char* text), {
  const clipboard = typeof navigator !== 'undefined' && navigator.clipboard;
  if (!clipboard || typeof clipboard.writeText !== 'function') {
    console.warn("Windy: The Clipboard API is unavailable. Use HTTPS or localhost.");
    return;
  }
  clipboard.writeText(UTF8ToString(text)).catch(function(error) {
    console.warn("Windy: Could not write to the clipboard.", error);
  });
});

EM_JS(void, setup_paste_handler, (const char* target, void* userData), {
  var canvas = document.querySelector(UTF8ToString(target));
  canvas.addEventListener('paste', function(event) {
    if (!event.clipboardData) return;
    var text = event.clipboardData.getData('text/plain');
    var size = lengthBytesUTF8(text) + 1;
    var pointer = _malloc(size);
    stringToUTF8(text, pointer, size);
    try {
      if (Module._windy_paste_callback(userData, pointer)) {
        event.preventDefault();
      }
    } finally {
      _free(pointer);
    }
  });
});

EM_JS(void, setup_drag_drop_handlers_internal, (const char* target, void* userData), {
  const canvas = target ? document.querySelector(UTF8ToString(target)) : Module.canvas;
  if (!canvas) {
    console.error("Canvas not found for drag and drop setup");
    return;
  }

  // Prevent default drag behaviors on the canvas.
  // https://developer.mozilla.org/en-US/docs/Web/API/HTML_Drag_and_Drop_API
  // elements do not support drop by default, you have to prevent default and stop propagation to enable drop.
  canvas.addEventListener('dragenter', function(e) {
    e.preventDefault();
    e.stopPropagation();
  }, false);

  canvas.addEventListener('dragover', function(e) {
    e.preventDefault();
    e.stopPropagation();
  }, false);

  canvas.addEventListener('dragleave', function(e) {
    e.preventDefault();
    e.stopPropagation();
  }, false);

  // Handle the drop event.
  canvas.addEventListener('drop', function(e) {
    e.preventDefault();
    e.stopPropagation();

    if (!e.dataTransfer || !e.dataTransfer.files || e.dataTransfer.files.length === 0) {
      return;
    }

    // Process each dropped file.
    for (let i = 0; i < e.dataTransfer.files.length; i++) {
      const file = e.dataTransfer.files[i];
      const reader = new FileReader();

      reader.onload = function(evt) {
        if (evt.target.readyState !== FileReader.DONE) return;

        const arrayBuffer = evt.target.result;
        const uint8Array = new Uint8Array(arrayBuffer);

        // read the raw data from the drop event into javascript.
        // Allocate and copy filename.
        const fileNameLen = lengthBytesUTF8(file.name) + 1;
        const fileNamePtr = _malloc(fileNameLen);
        stringToUTF8(file.name, fileNamePtr, fileNameLen);

        // Allocate memory for file data.
        const fileDataLen = uint8Array.length;
        const fileDataPtr = _malloc(fileDataLen);
        HEAPU8.set(uint8Array, fileDataPtr);

        // Call the C helper function. It copies the data into Nim structures.
        Module._windy_file_drop_callback(userData, fileNamePtr, fileDataPtr, fileDataLen);

        // Free allocated memory.
        _free(fileNamePtr);
        _free(fileDataPtr);
      };

      reader.readAsArrayBuffer(file);
    }
  }, false);
});

EM_JS(void, set_cursor, (const char* cursor), {
  const cursorUtf8 = UTF8ToString(cursor);
  Module.canvas.style.cursor = cursorUtf8;
});

EM_JS(int, get_local_storage_length, (const char* key), {
  const keyUtf8 = UTF8ToString(key);
  const value = localStorage.getItem(keyUtf8);
  if (value === null) return 1; // Only null terminator if not found
  return lengthBytesUTF8(value) + 1; // Include null terminator
});

EM_JS(int, get_local_storage_into, (char* output, int maxLen, const char* key), {
  const keyUtf8 = UTF8ToString(key);
  const value = localStorage.getItem(keyUtf8);
  if (value === null) {
    if (maxLen > 0) output[0] = 0; // Null terminator only
    return 1;
  }
  return stringToUTF8(value, output, maxLen);
});

EM_JS(void, set_local_storage, (const char* key, const char* value), {
  const keyUtf8 = UTF8ToString(key);
  const valueUtf8 = UTF8ToString(value);
  localStorage.setItem(keyUtf8, valueUtf8);
});

EM_JS(const char*, get_platform, (), {
  var s = navigator.platform || "";
  var len = lengthBytesUTF8(s) + 1;
  var buf = _malloc(len);
  stringToUTF8(s, buf, len);
  return buf;
});

EM_JS(void, windy_websocket_open, (int handle, const char* url, const char* protocols, const char* refusal), {
  if (!Module.windyWebSockets) Module.windyWebSockets = {};

  // Reported after the caller has had the chance to set its callbacks.
  const refusalUtf8 = UTF8ToString(refusal);
  if (refusalUtf8) {
    setTimeout(function() {
      const len = lengthBytesUTF8(refusalUtf8) + 1;
      const ptr = _malloc(len);
      stringToUTF8(refusalUtf8, ptr, len);
      Module._windy_websocket_error_callback(handle, ptr);
      _free(ptr);
    }, 0);
    return;
  }

  const urlUtf8 = UTF8ToString(url);
  const protocolsUtf8 = UTF8ToString(protocols);
  let ws;
  try {
    ws = protocolsUtf8 ? new WebSocket(urlUtf8, protocolsUtf8.split(",")) : new WebSocket(urlUtf8);
  } catch (err) {
    const msg = String(err && err.message ? err.message : err);
    const len = lengthBytesUTF8(msg) + 1;
    const ptr = _malloc(len);
    stringToUTF8(msg, ptr, len);
    Module._windy_websocket_error_callback(handle, ptr);
    _free(ptr);
    return;
  }

  ws.binaryType = "arraybuffer";
  Module.windyWebSockets[handle] = ws;

  ws.onopen = function() {
    Module._windy_websocket_open_callback(handle);
  };

  ws.onmessage = function(event) {
    if (typeof event.data === "string") {
      const len = lengthBytesUTF8(event.data);
      const ptr = _malloc(len + 1);
      stringToUTF8(event.data, ptr, len + 1);
      Module._windy_websocket_message_callback(handle, ptr, len, 0);
      _free(ptr);
      return;
    }

    const sendBytes = function(bytes) {
      const len = bytes.length;
      const ptr = _malloc(len);
      HEAPU8.set(bytes, ptr);
      Module._windy_websocket_message_callback(handle, ptr, len, 1);
      _free(ptr);
    };

    if (event.data instanceof ArrayBuffer) {
      sendBytes(new Uint8Array(event.data));
    } else if (event.data instanceof Blob) {
      event.data.arrayBuffer().then(function(buffer) {
        sendBytes(new Uint8Array(buffer));
      });
    }
  };

  ws.onerror = function() {
    const msg = "WebSocket error";
    const len = lengthBytesUTF8(msg) + 1;
    const ptr = _malloc(len);
    stringToUTF8(msg, ptr, len);
    Module._windy_websocket_error_callback(handle, ptr);
    _free(ptr);
  };

  ws.onclose = function() {
    delete Module.windyWebSockets[handle];
    Module._windy_websocket_close_callback(handle);
  };
});

EM_JS(void, windy_websocket_send, (int handle, const char* data, int len, int kind), {
  const ws = Module.windyWebSockets && Module.windyWebSockets[handle];
  if (!ws || ws.readyState !== WebSocket.OPEN) return;

  if (kind === 0) {
    ws.send(UTF8ToString(data, len));
  } else {
    const bytes = HEAPU8.slice(data, data + len);
    ws.send(bytes);
  }
});

EM_JS(void, windy_websocket_close, (int handle), {
  const ws = Module.windyWebSockets && Module.windyWebSockets[handle];
  if (!ws) return;
  delete Module.windyWebSockets[handle];
  ws.close();
});
""".}

proc get_window_width*(): cint {.importc.}
proc get_window_height*(): cint {.importc.}
proc get_canvas_width*(): cint {.importc.}
proc get_canvas_height*(): cint {.importc.}
proc setup_windy_runtime*() {.importc.}
proc set_canvas_size*(width, height: cint) {.importc.}
proc make_canvas_focusable*() {.importc.}
proc request_pointer_lock*() {.importc.}
proc cancel_pointer_lock*() {.importc.}
proc setup_file_drop_handler*(userData: pointer) {.importc.}
proc set_document_title*(title: cstring) {.importc.}
proc get_window_url_length*(): cint {.importc.}
proc get_window_url_into*(output: cstring, maxLen: cint): cint {.importc.}
proc get_device_pixel_ratio*(): cdouble {.importc.}
proc open_temp_text_file*(title, text: cstring) {.importc.}
proc open_url*(url: cstring) {.importc.}
proc write_clipboard_text*(text: cstring) {.importc.}
proc setup_drag_drop_handlers_internal*(target: cstring, userData: pointer) {.importc.}
proc setup_paste_handler*(target: cstring, userData: pointer) {.importc.}
proc set_cursor*(cursor: cstring) {.importc.}
proc getLocalStorageLength*(key: cstring): cint {.importc: "get_local_storage_length".}
proc getLocalStorageInto*(output: cstring, maxLen: cint, key: cstring): cint {.importc: "get_local_storage_into".}
proc setLocalStorage*(key: cstring, value: cstring) {.importc: "set_local_storage".}
proc get_platform*(): cstring {.importc.}
proc windy_websocket_open*(
  handle: cint, url, protocols, refusal: cstring
) {.importc.}
proc windy_websocket_send*(
  handle: cint,
  data: cstring,
  len: cint,
  kind: cint
) {.importc.}
proc windy_websocket_close*(handle: cint) {.importc.}

type
  EMSCRIPTEN_RESULT* = cint
  EMSCRIPTEN_WEBGL_CONTEXT_HANDLE* = cint

  EmscriptenWebGLContextAttributes* {.importc: "EmscriptenWebGLContextAttributes", header: "<emscripten/html5.h>".} = object
    alpha*: bool
    depth*: bool
    stencil*: bool
    antialias*: bool
    premultipliedAlpha*: bool
    preserveDrawingBuffer*: bool
    powerPreference*: cint
    failIfMajorPerformanceCaveat*: bool
    majorVersion*: cint
    minorVersion*: cint
    enableExtensionsByDefault*: bool
    explicitSwapControl*: bool
    proxyContextToMainThread*: cint
    renderViaOffscreenBackBuffer*: bool

# Emscripten WebGL context functions - use header definitions
proc emscripten_webgl_init_context_attributes*(attrs: ptr EmscriptenWebGLContextAttributes) {.importc, header: "<emscripten/html5.h>".}
proc emscripten_webgl_create_context*(target: cstring, attrs: ptr EmscriptenWebGLContextAttributes): EMSCRIPTEN_WEBGL_CONTEXT_HANDLE {.importc, header: "<emscripten/html5.h>".}
proc emscripten_webgl_make_context_current*(context: EMSCRIPTEN_WEBGL_CONTEXT_HANDLE): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}

# Mouse event handling
type
  EmscriptenMouseEvent* {.importc: "EmscriptenMouseEvent", header: "<emscripten/html5.h>".} = object
    timestamp*: cdouble
    screenX*, screenY*: clong
    clientX*, clientY*: clong
    ctrlKey*, shiftKey*, altKey*, metaKey*: bool
    button*: cushort
    buttons*: cushort
    movementX*, movementY*: clong
    targetX*, targetY*: clong
    canvasX*, canvasY*: clong
    padding*: clong

  EmscriptenWheelEvent* {.importc: "EmscriptenWheelEvent", header: "<emscripten/html5.h>".} = object
    mouse*: EmscriptenMouseEvent
    deltaX*, deltaY*, deltaZ*: cdouble
    deltaMode*: culong

  EmscriptenKeyboardEvent* {.importc: "EmscriptenKeyboardEvent", header: "<emscripten/html5.h>".} = object
    key*: array[32, char]
    code*: array[32, char]
    location*: culong
    ctrlKey*, shiftKey*, altKey*, metaKey*: bool
    repeat*: bool
    locale*: array[32, char]
    charValue*: array[32, char]
    charCode*: culong
    keyCode*: culong
    which*: culong

  EmscriptenFocusEvent* {.importc: "EmscriptenFocusEvent", header: "<emscripten/html5.h>".} = object
    nodeName*: array[128, char]
    id*: array[128, char]

  EmscriptenUiEvent* {.importc: "EmscriptenUiEvent", header: "<emscripten/html5.h>".} = object
    detail*: clong
    documentBodyClientWidth*: cint
    documentBodyClientHeight*: cint
    windowInnerWidth*: cint
    windowInnerHeight*: cint
    windowOuterWidth*: cint
    windowOuterHeight*: cint
    scrollTop*: cint
    scrollLeft*: cint

type
  EM_BOOL* = cint
  EmscriptenMouseEventCallback* = proc(eventType: cint, mouseEvent: ptr EmscriptenMouseEvent, userData: pointer): EM_BOOL {.cdecl.}
  EmscriptenWheelEventCallback* = proc(eventType: cint, wheelEvent: ptr EmscriptenWheelEvent, userData: pointer): EM_BOOL {.cdecl.}
  EmscriptenKeyboardEventCallback* = proc(eventType: cint, keyEvent: ptr EmscriptenKeyboardEvent, userData: pointer): EM_BOOL {.cdecl.}
  EmscriptenFocusEventCallback* = proc(eventType: cint, focusEvent: ptr EmscriptenFocusEvent, userData: pointer): EM_BOOL {.cdecl.}
  EmscriptenUiEventCallback* = proc(eventType: cint, uiEvent: ptr EmscriptenUiEvent, userData: pointer): EM_BOOL {.cdecl.}

proc emscripten_set_mousedown_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenMouseEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_mouseup_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenMouseEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_mousemove_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenMouseEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_mouseenter_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenMouseEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_mouseleave_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenMouseEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_wheel_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenWheelEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
type
  EmscriptenPointerlockChangeEvent* {.importc: "EmscriptenPointerlockChangeEvent", header: "<emscripten/html5.h>".} = object
    isActive*: EM_BOOL

  EmscriptenPointerlockChangeCallback* = proc(eventType: cint, event: ptr EmscriptenPointerlockChangeEvent, userData: pointer): EM_BOOL {.cdecl.}

proc emscripten_request_pointerlock*(target: cstring, deferUntilInEventHandler: EM_BOOL): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_exit_pointerlock*(): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_pointerlockchange_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenPointerlockChangeCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}

proc emscripten_set_keydown_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenKeyboardEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_keyup_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenKeyboardEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_keypress_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenKeyboardEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_blur_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenFocusEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_focus_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenFocusEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}
proc emscripten_set_resize_callback_on_thread*(target: cstring, userData: pointer, useCapture: EM_BOOL, callback: EmscriptenUiEventCallback, targetThread: pointer): EMSCRIPTEN_RESULT {.importc, header: "<emscripten/html5.h>".}

const
  EMSCRIPTEN_EVENT_KEYPRESS* = 1
  EMSCRIPTEN_EVENT_KEYDOWN* = 2
  EMSCRIPTEN_EVENT_KEYUP* = 3
  EMSCRIPTEN_EVENT_CLICK* = 4
  EMSCRIPTEN_EVENT_MOUSEDOWN* = 5
  EMSCRIPTEN_EVENT_MOUSEUP* = 6
  EMSCRIPTEN_EVENT_DBLCLICK* = 7
  EMSCRIPTEN_EVENT_MOUSEMOVE* = 8
  EMSCRIPTEN_EVENT_WHEEL* = 9
  EMSCRIPTEN_EVENT_RESIZE* = 10
  EMSCRIPTEN_EVENT_SCROLL* = 11
  EMSCRIPTEN_EVENT_BLUR* = 12
  EMSCRIPTEN_EVENT_FOCUS* = 13
  EMSCRIPTEN_EVENT_FOCUSIN* = 14
  EMSCRIPTEN_EVENT_FOCUSOUT* = 15

# Thread constants for event callbacks
# Using cast[pointer](1) for the main thread context
const EM_CALLBACK_THREAD_CONTEXT* = cast[pointer](1)

# Event target constants (match html5.h sentinel pointers)
const EMSCRIPTEN_EVENT_TARGET_INVALID* = cast[cstring](0)
const EMSCRIPTEN_EVENT_TARGET_DOCUMENT* = cast[cstring](1)
const EMSCRIPTEN_EVENT_TARGET_WINDOW* = cast[cstring](2)
const EMSCRIPTEN_EVENT_TARGET_SCREEN* = cast[cstring](3)

# Fetch API bindings
type
  emscripten_fetch_t* {.importc: "emscripten_fetch_t", header: "<emscripten/fetch.h>".} = object
    id*: cuint
    userData*: pointer
    url*: cstring
    data*: pointer
    numBytes*: culonglong
    dataOffset*: culonglong
    totalBytes*: culonglong
    readyState*: cushort
    status*: cushort
    statusText*: array[64, char]
    responseHeaders*: cstring

  emscripten_fetch_attr_t* {.importc: "emscripten_fetch_attr_t", header: "<emscripten/fetch.h>".} = object
    requestMethod*: array[32, char]
    userData*: pointer
    onsuccess*: proc(fetch: ptr emscripten_fetch_t) {.cdecl.}
    onerror*: proc(fetch: ptr emscripten_fetch_t) {.cdecl.}
    onprogress*: proc(fetch: ptr emscripten_fetch_t) {.cdecl.}
    onreadystatechange*: proc(fetch: ptr emscripten_fetch_t) {.cdecl.}
    attributes*: cuint
    timeoutMSecs*: culong
    withCredentials*: EM_BOOL
    requestData*: pointer
    requestDataSize*: csize_t
    requestHeaders*: ptr cstring
    overriddenMimeType*: cstring
    userName*: cstring
    password*: cstring

const
  EMSCRIPTEN_FETCH_LOAD_TO_MEMORY* = 1.cuint
  EMSCRIPTEN_FETCH_STREAM_DATA* = 2.cuint
  EMSCRIPTEN_FETCH_PERSIST_FILE* = 4.cuint
  EMSCRIPTEN_FETCH_APPEND* = 8.cuint
  EMSCRIPTEN_FETCH_REPLACE* = 16.cuint
  EMSCRIPTEN_FETCH_NO_DOWNLOAD* = 32.cuint
  EMSCRIPTEN_FETCH_SYNCHRONOUS* = 64.cuint
  EMSCRIPTEN_FETCH_WAITABLE* = 128.cuint

proc emscripten_fetch_attr_init*(attr: ptr emscripten_fetch_attr_t) {.importc, header: "<emscripten/fetch.h>".}
proc emscripten_fetch*(attr: ptr emscripten_fetch_attr_t, url: cstring): ptr emscripten_fetch_t {.importc, header: "<emscripten/fetch.h>".}
proc emscripten_fetch_close*(fetch: ptr emscripten_fetch_t) {.importc, header: "<emscripten/fetch.h>".}

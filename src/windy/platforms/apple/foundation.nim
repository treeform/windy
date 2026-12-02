import objc
export objc

{.passL: "-framework Foundation".}

type
  NSData* = distinct int
  NSMutableArray* = distinct int
  NSRunLoop* = distinct int
  NSThread* = distinct int
  NSTimer* = distinct int

const NSUTF8StringEncoding* = 4'u

var NSRunLoopCommonModes* {.importc.}: NSString

objc:
  proc dataWithBytes*(
    class: typedesc[NSData], x: pointer, length: csize_t
  ): NSData
    ## Copies bytes into an autoreleased data object.
  proc bytes*(self: NSData): pointer
    ## Borrows the data's buffer.
  proc length*(self: NSData): csize_t
    ## Returns the data's byte count.
  proc dataUsingEncoding*(self: NSString, x: uint): NSData
    ## Encodes the whole string, including embedded nulls.
  proc initWithBytes*(
    self: NSString, x: pointer, length: csize_t, encoding: uint
  ): NSString
    ## Decodes the supplied bytes into a native string.
  proc arrayWithCapacity*(
    class: typedesc[NSMutableArray], x: uint
  ): NSMutableArray
    ## Creates an autoreleased mutable array.
  proc addObject*(self: NSMutableArray, x: ID)
    ## Appends and retains an object.
  proc isMainThread*(class: typedesc[NSThread]): bool
    ## Reports whether the caller is running on the main thread.
  proc mainRunLoop*(class: typedesc[NSRunLoop]): NSRunLoop
    ## Returns the run loop owned by the main thread.
  proc addTimer*(self: NSRunLoop, x: NSTimer, forMode: NSString)
    ## Registers a timer in the given run-loop mode.
  proc invalidate*(self: NSTimer)
    ## Stops a timer and releases its run-loop registration.

proc dispatch_get_main_queue(): pointer {.
  importc, cdecl, header: "<dispatch/dispatch.h>", raises: [], gcsafe
.}
  ## Returns the system queue serviced by the main thread.

proc dispatch_async_f(
  queue, context: pointer, invoke: proc(context: pointer) {.cdecl.}
) {.importc, cdecl, header: "<dispatch/dispatch.h>", raises: [], gcsafe.}
  ## Enqueues a C callback on the supplied queue.

proc dispatchAsyncMain*(
  context: pointer, invoke: proc(context: pointer) {.cdecl.}
) {.raises: [], gcsafe.} =
  ## Enqueues a C callback on the main thread without a managed closure.
  dispatch_async_f(dispatch_get_main_queue(), context, invoke)

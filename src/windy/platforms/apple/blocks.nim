import std/typetraits

type
  BlockDescriptor = object
    reserved, size: culong

  ObjcBlock*[T] = object
    ## A stack block whose capture can be copied byte for byte by Apple APIs.
    isa: pointer
    flags, reserved: cint
    invoke: pointer
    descriptor: ptr BlockDescriptor
    capture*: T

var concreteStackBlock {.
  importc: "_NSConcreteStackBlock", header: "<Block.h>"
.}: array[32, pointer]

proc initBlock*[T](
  storage: var ObjcBlock[T], invoke: pointer, capture: T
) {.inline, raises: [], gcsafe.} =
  ## Initializes a block for a native API that copies it before returning.
  ## Pass a C callback taking a pointer to the block before its native args.
  ## Copying the capture does not retain any pointers it contains.
  static:
    doAssert supportsCopyMem(T), "Objective-C block captures must be unmanaged"
  let descriptor {.global.} = BlockDescriptor(size: sizeof(ObjcBlock[T]).culong)
  storage = ObjcBlock[T](
    isa: concreteStackBlock.addr,
    invoke: invoke,
    descriptor: descriptor.unsafeAddr,
    capture: capture
  )

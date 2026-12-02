import ../apple/foundation, uidefs

const
  ClipboardByteLimit = 64 * 1024 * 1024
  ClipboardPixelLimit = 16 * 1024 * 1024

type UIImage = distinct int

objc:
  proc image(self: UIPasteboard): UIImage
    ## Borrows the first image on the pasteboard.
  proc setImage(self: UIPasteboard, x: UIImage)
    ## Copies the image to the pasteboard.
  proc hasImages(self: UIPasteboard): bool
    ## Checks available types without reading image contents.
  proc size(self: UIImage): CGSize
    ## Returns the image size in points.
  proc scale(self: UIImage): float64
    ## Returns the image's pixels per point.
  proc imageWithData(class: typedesc[UIImage], x: NSData): UIImage
    ## Decodes an image from Foundation data.

proc UIImagePNGRepresentation(image: UIImage): NSData {.
  importc, cdecl, raises: []
.}
  ## Encodes a UIKit image as PNG data.

proc malloc(size: csize_t): pointer {.
  importc, cdecl, header: "<stdlib.h>", raises: []
.}
  ## Allocates a buffer owned by the clipboard caller.

proc free(buffer: pointer) {.
  importc, cdecl, header: "<stdlib.h>", raises: []
.}
  ## Releases the clipboard buffer allocation.

proc windyIosClipboardImage*(
  bytes: ptr pointer, length: ptr csize_t
): cint {.raises: [].} =
  ## Copies clipboard PNG data into a caller-owned allocation.
  bytes[] = nil
  length[] = 0
  autoreleasepool:
    let image = UIPasteboard.generalPasteboard().image()
    if image.int == 0:
      return 0
    let
      size = image.size()
      scale = image.scale()
    if size.width * scale * size.height * scale > ClipboardPixelLimit.float64:
      return -1

    let
      data = UIImagePNGRepresentation(image)
      byteCount = data.length()
    if data.int == 0 or byteCount > ClipboardByteLimit.csize_t:
      return -1
    let copy = malloc(byteCount)
    if copy == nil:
      return -1
    copyMem(copy, data.bytes(), byteCount.int)
    bytes[] = copy
    length[] = byteCount
    return 1

proc windyIosSetClipboardImage*(
  bytes: pointer, length: csize_t
): cint {.raises: [].} =
  ## Decodes PNG data and copies the image into the native clipboard.
  if bytes == nil or length == 0 or length > ClipboardByteLimit.csize_t:
    return 0
  autoreleasepool:
    let image = UIImage.imageWithData(NSData.dataWithBytes(bytes, length))
    if image.int == 0:
      return 0
    UIPasteboard.generalPasteboard().setImage(image)
    return 1

proc windyIosHasClipboardImage*(): cint {.raises: [].} =
  ## Checks pasteboard types without reading protected contents.
  cint(UIPasteboard.generalPasteboard().hasImages())

proc windyIosFreeClipboardImage*(bytes: pointer) {.raises: [].} =
  ## Releases the clipboard PNG allocation.
  free(bytes)

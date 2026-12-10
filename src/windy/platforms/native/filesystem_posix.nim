import std/[os, posix]

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}

proc lockFile*(path: string): File =
  ## An exclusive advisory lock shared by processes. Closing releases it.
  let file = open(path, fmAppend)
  while flock(file.getOsFileHandle().cint, 2) != 0: # LOCK_EX
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      file.close()
      raiseOSError(error, path)
  file

proc unlockFile*(file: File) =
  file.close()

proc syncFile*(file: File) =
  while fsync(file.getOsFileHandle().cint) != 0:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      raiseOSError(error)

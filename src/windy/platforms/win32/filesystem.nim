import std/[os, winlean]

type Overlapped {.pure.} = object
  internal, internalHigh: uint
  offset, offsetHigh: DWORD
  event: Handle

proc lockFileEx(file: Handle, flags, reserved, lengthLow, lengthHigh: DWORD,
    overlapped: ptr Overlapped): WINBOOL {.stdcall, dynlib: "kernel32.dll",
    importc: "LockFileEx".}

proc lockFile*(path: string): Handle =
  ## An exclusive byte-range lock shared by processes. Closing releases it.
  let file = createFileW(newWideCString(path), GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_ALWAYS, 0, 0)
  if file == INVALID_HANDLE_VALUE:
    raiseOSError(osLastError(), path)
  var operation: Overlapped
  if lockFileEx(file, 2, 0, 1, 0, operation.addr) == 0: # LOCKFILE_EXCLUSIVE_LOCK
    let error = osLastError()
    discard closeHandle(file)
    raiseOSError(error, path)
  file

proc unlockFile*(file: Handle) =
  discard closeHandle(file)

proc syncFile*(file: File) =
  if flushFileBuffers(Handle(file.getOsFileHandle())) == 0:
    raiseOSError(osLastError())

proc fileStoreDataDir*(): string =
  let localAppData = getEnv("LOCALAPPDATA")
  if localAppData.isAbsolute:
    return localAppData
  let appData = getEnv("APPDATA")
  if appData.isAbsolute:
    return appData
  raise newException(IOError, "Windows application data directory is unavailable")

import std/os
import ../native/filesystem_posix

export filesystem_posix

proc fileStoreDataDir*(): string =
  let dataDir = getEnv("XDG_DATA_HOME")
  if dataDir.isAbsolute:
    dataDir
  else:
    getHomeDir() / ".local" / "share"

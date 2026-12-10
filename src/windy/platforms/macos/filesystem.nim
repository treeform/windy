import std/os
import ../native/filesystem_posix

export filesystem_posix

proc fileStoreDataDir*(): string =
  getHomeDir() / "Library" / "Application Support"

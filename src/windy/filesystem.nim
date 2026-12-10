## Windy's persistent file API. Storage operations use the platform backend.
import filesystemtypes
export FileStore, FileStoreLimits, FileStoreEntry, FileStoreRequest,
  FileStoreResponse, pending

when defined(emscripten):
  import platforms/emscripten/filesystem as backend
  export backend.downloadBrowserFile
elif not defined(ios) and (defined(windows) or defined(macosx) or defined(linux)):
  import platforms/native/filesystem as backend

when declared(backend.beginFileWrite):
  export backend.beginFileWrite, backend.beginFileList, backend.beginFileRead,
    backend.beginFileRemove, backend.pollFileRequest, backend.discardFileRequest

type
  # Aliases keep callers of the original browser API source-compatible.
  BrowserFileStore* = FileStore
  BrowserFileLimits* = FileStoreLimits
  BrowserFileEntry* = FileStoreEntry
  BrowserFileRequest* = FileStoreRequest
  BrowserFileResponse* = FileStoreResponse

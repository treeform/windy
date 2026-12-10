## Shared types and input validation for Windy's persistent file stores.
import std/unicode

type
  FileStore* = object
    database*: string
      ## Application-selected name for the store.

  FileStoreLimits* = object
    maxFiles*, maxBytes*: int
      ## Directory-wide limits. Zero leaves the corresponding dimension uncapped.
    evictOldestOnQuota*: bool
      ## Retry a browser quota failure by making room in this directory.

  FileStoreEntry* = object
    name*, metadata*: string
    modifiedMs*, size*: int64
      ## Milliseconds since the Unix epoch and byte length, respectively.

  FileStoreRequest* = distinct int32

  FileStoreResponse* = object
    ready*: bool
    data*, error*: string
      ## Read returns the file bytes. Write returns the stored name.
    entries*: seq[FileStoreEntry]

proc pending*(request: FileStoreRequest): bool =
  ## Returns whether the caller still holds a request to poll or discard.
  int32(request) != 0

proc validateFileStoreText*(value, label: string) =
  if '\0' in value or value.validateUtf8() >= 0:
    raise newException(ValueError, label & " must be UTF-8 text without NUL bytes")

proc validateFileStoreRequest*(store: FileStore, directory, name, metadata: string,
    limits: FileStoreLimits, requireName = false) =
  if store.database.len == 0:
    raise newException(ValueError, "The file database name is empty")
  if limits.maxFiles < 0 or limits.maxBytes < 0:
    raise newException(ValueError, "File limits must be nonnegative")
  if requireName and name.len == 0:
    raise newException(ValueError, "The file name is empty")
  validateFileStoreText(store.database, "Database name")
  validateFileStoreText(directory, "Directory name")
  validateFileStoreText(name, "File name")
  validateFileStoreText(metadata, "File metadata")

## Desktop implementation shared by the Windows, macOS and Linux backends.
import std/[os, sets, sha1, strutils, tables, tempfiles, times]
import windy/filesystemtypes

when defined(windows):
  import ../win32/filesystem as platform
elif defined(macosx):
  import ../macos/filesystem as platform
else:
  import ../linux/filesystem as platform

type
  FileOperation = enum
    Write, List, Read, Remove

  FileTask = object
    operation: FileOperation
    root, database, directory, name, bytes, metadata: string
    limits: FileStoreLimits

  StoredFile = object
    entry: FileStoreEntry
    blob: string

const
  catalogueHeader = "WINDYFS\x01"
  catalogueName = "catalogue"
  blobPrefix = "blob-"
  blobSuffix = ".bin"
  stagePrefix = "catalogue-"
  stageSuffix = ".tmp"

proc storeDirectory(task: FileTask): string =
  let root =
    if task.root.len == 0:
      platform.fileStoreDataDir() / "Windy Files"
    elif task.root.isAbsolute:
      task.root
    else:
      raise newException(IOError, "WINDY_FILE_STORE_DIR must be absolute")
  root / $secureHash(task.database) / $secureHash(task.directory)

proc addNumber(bytes: var string, number: uint64) =
  for shift in countup(0, 56, 8):
    bytes.add char((number shr shift) and 0xff)

proc addString(bytes: var string, value: string) =
  bytes.addNumber(value.len.uint64)
  bytes.add value

proc invalidCatalogue(): ref IOError =
  newException(IOError, "The file directory catalogue is invalid")

proc takeNumber(bytes: string, offset: var int): uint64 =
  if bytes.len - offset < 8:
    raise invalidCatalogue()
  for shift in countup(0, 56, 8):
    result = result or (bytes[offset].uint64 shl shift)
    inc offset

proc takeString(bytes: string, offset: var int): string =
  let size = bytes.takeNumber(offset)
  if size > (bytes.len - offset).uint64:
    raise invalidCatalogue()
  result = bytes[offset ..< offset + size.int]
  offset += size.int

proc managedName(name, prefix, suffix: string): bool =
  name.len > prefix.len + suffix.len and name.startsWith(prefix) and
    name.endsWith(suffix) and
    name[prefix.len ..< name.len - suffix.len].allCharsInSet(
      {'a'..'z', 'A'..'Z', '0'..'9'})

proc loadCatalogue(path: string): seq[StoredFile] =
  if not fileExists(path):
    return
  let bytes = readFile(path)
  if not bytes.startsWith(catalogueHeader):
    raise invalidCatalogue()
  var offset = catalogueHeader.len
  let count = bytes.takeNumber(offset)
  if count > ((bytes.len - offset) div 40).uint64:
    raise invalidCatalogue()
  for i in 0 ..< count.int:
    let name = bytes.takeString(offset)
    let metadata = bytes.takeString(offset)
    let blob = bytes.takeString(offset)
    let modifiedMs = cast[int64](bytes.takeNumber(offset))
    let size = cast[int64](bytes.takeNumber(offset))
    if size < 0 or not managedName(blob, blobPrefix, blobSuffix):
      raise invalidCatalogue()
    result.add StoredFile(
      entry: FileStoreEntry(name: name, metadata: metadata,
        modifiedMs: modifiedMs, size: size),
      blob: blob)
  if offset != bytes.len:
    raise invalidCatalogue()

proc removeQuietly(path: string) =
  try:
    removeFile(path)
  except OSError:
    discard # The next mutation can retry cleanup.

proc cleanup(directory: string, files: openArray[StoredFile]) =
  var referenced: HashSet[string]
  for file in files:
    referenced.incl file.blob
  for kind, name in walkDir(directory, relative = true):
    if kind == pcFile and (managedName(name, stagePrefix, stageSuffix) or
        (managedName(name, blobPrefix, blobSuffix) and name notin referenced)):
      removeQuietly(directory / name)

proc flushStream(file: File): cint {.importc: "fflush", header: "<stdio.h>".}

proc writeBytes(file: File, bytes: string) =
  when defined(windows):
    platform.setFileBinary(file)
  if bytes.len > 0 and file.writeBuffer(unsafeAddr bytes[0], bytes.len) != bytes.len:
    raise newException(IOError, "Could not write the entire file")
  if flushStream(file) != 0:
    raiseOSError(osLastError())
  platform.syncFile(file)

proc saveCatalogue(directory: string, files: openArray[StoredFile]) =
  var bytes = catalogueHeader
  bytes.addNumber(files.len.uint64)
  for file in files:
    bytes.addString(file.entry.name)
    bytes.addString(file.entry.metadata)
    bytes.addString(file.blob)
    bytes.addNumber(cast[uint64](file.entry.modifiedMs))
    bytes.addNumber(cast[uint64](file.entry.size))
  let (file, staged) = createTempFile(stagePrefix, stageSuffix, directory)
  defer: removeQuietly(staged)
  try:
    writeBytes(file, bytes)
  finally:
    file.close()
  moveFile(staged, directory / catalogueName)

proc findFile(files: openArray[StoredFile], name: string): int =
  for i, file in files:
    if file.entry.name == name:
      return i
  -1

proc storeFile(task: FileTask, directory: string, files: var seq[StoredFile]): string =
  if task.limits.maxBytes > 0 and task.bytes.len > task.limits.maxBytes:
    raise newException(IOError, "This file exceeds the directory size limit")
  cleanup(directory, files)
  var name = task.name
  var file: File
  var staged: string
  while true:
    (file, staged) = createTempFile(blobPrefix, blobSuffix, directory)
    if task.name.len > 0:
      break
    name = staged.extractFilename()
    if files.findFile(name) < 0:
      break
    file.close()
    removeFile(staged)
  var committed = false
  defer:
    if not committed:
      removeQuietly(staged)
  try:
    writeBytes(file, task.bytes)
  finally:
    file.close()

  let previous = files.findFile(name)
  if previous >= 0:
    files.delete(previous)
  # The catalogue records insertion order even when timestamps tie or the
  # system clock changes. Iterate in reverse to enforce newest-first limits.
  let now = getTime()
  var remainingFiles = task.limits.maxFiles
  var remainingBytes = task.limits.maxBytes.int64 - task.bytes.len.int64
  var keepFrom = files.len
  for i in countdown(files.high, 0):
    if (task.limits.maxFiles > 0 and remainingFiles <= 1) or
        (task.limits.maxBytes > 0 and remainingBytes < files[i].entry.size):
      break
    dec remainingFiles
    remainingBytes -= files[i].entry.size
    keepFrom = i
  if keepFrom > 0:
    files = files[keepFrom .. ^1]
  files.add StoredFile(
    entry: FileStoreEntry(name: name, metadata: task.metadata,
      modifiedMs: now.toUnix * 1000 + now.nanosecond.int64 div 1_000_000,
      size: task.bytes.len.int64),
    blob: staged.extractFilename())
  saveCatalogue(directory, files)
  committed = true
  cleanup(directory, files)
  name

proc processTask(task: FileTask): FileStoreResponse =
  result.ready = true
  try:
    let directory = storeDirectory(task)
    createDir(directory)
    let lock = platform.lockFile(directory / "lock")
    defer: platform.unlockFile(lock)
    var files = loadCatalogue(directory / catalogueName)
    case task.operation
    of Write:
      result.data = storeFile(task, directory, files)
    of List:
      for i in countdown(files.high, 0):
        result.entries.add files[i].entry
    of Read:
      let index = files.findFile(task.name)
      if index < 0:
        raise newException(IOError, "This file no longer exists")
      let file = files[index]
      if (task.limits.maxBytes > 0 and file.entry.size > task.limits.maxBytes.int64) or
          getFileSize(directory / file.blob) != file.entry.size:
        raise newException(IOError, "This file has an invalid size")
      result.data = readFile(directory / file.blob)
    of Remove:
      let index = files.findFile(task.name)
      if index >= 0:
        files.delete(index)
        saveCatalogue(directory, files)
      cleanup(directory, files)
  except CatchableError as error:
    result.error = error.msg

when compileOption("threads"):
  import std/[atomics, locks]

  type
    RequestSlot = object
      references: Atomic[int]
      reply: Channel[FileStoreResponse]
    PendingTask = object
      task: FileTask
      slot: ptr RequestSlot

  var
    workerLock: Lock
    worker: Thread[void]
    queue: Channel[PendingTask]
    workerStarted: bool
    nextTicket: Atomic[uint32]
    requests {.threadvar.}: Table[int32, ptr RequestSlot]

  initLock(workerLock)

  proc release(slot: ptr RequestSlot) =
    if slot.references.fetchSub(1) == 1:
      discard slot.reply.tryRecv()
      slot.reply.close()
      deallocShared(slot)

  proc processRequests() {.thread.} =
    while true:
      let pending = queue.recv()
      var response = processTask(pending.task)
      if pending.slot.references.load() > 1:
        pending.slot.reply.send(move response)
      pending.slot.release()

  proc submit(task: sink FileTask): int32 =
    withLock workerLock:
      if not workerStarted:
        queue.open()
        try:
          createThread(worker, processRequests)
        except CatchableError:
          queue.close()
          raise
        workerStarted = true
    while true:
      result = cast[int32](nextTicket.fetchAdd(1) + 1)
      if result != 0 and not requests.hasKey(result):
        break
    let slot = cast[ptr RequestSlot](allocShared0(sizeof(RequestSlot)))
    slot.references.store(2)
    slot.reply.open(1)
    requests[result] = slot
    queue.send(PendingTask(task: move task, slot: slot))

  proc takeResponse(id: int32): FileStoreResponse =
    let slot = requests.getOrDefault(id)
    if slot == nil:
      return FileStoreResponse(ready: true, error: "This file request has been released.")
    let (available, response) = slot.reply.tryRecv()
    if available:
      requests.del(id)
      slot.release()
      result = response

  proc discardResponse(id: int32) =
    let slot = requests.getOrDefault(id)
    if slot != nil:
      requests.del(id)
      slot.release()
else:
  var
    nextTicket: int32
    requests: Table[int32, FileStoreResponse]

  proc submit(task: sink FileTask): int32 =
    while true:
      nextTicket = if nextTicket == high(int32): 1 else: nextTicket + 1
      if not requests.hasKey(nextTicket):
        break
    requests[nextTicket] = processTask(task)
    nextTicket

  proc takeResponse(id: int32): FileStoreResponse =
    if not requests.pop(id, result):
      return FileStoreResponse(ready: true, error: "This file request has been released.")

  proc discardResponse(id: int32) =
    requests.del(id)

proc beginRequest(operation: FileOperation, store: FileStore, directory, name,
    bytes, metadata: string, limits: FileStoreLimits): FileStoreRequest =
  validateFileStoreRequest(store, directory, name, metadata, limits,
    operation in {Read, Remove})
  FileStoreRequest(submit(FileTask(operation: operation,
    root: getEnv("WINDY_FILE_STORE_DIR"), database: store.database,
    directory: directory, name: name, bytes: bytes, metadata: metadata,
    limits: limits)))

proc beginFileWrite*(store: FileStore, directory, name, bytes: string,
    metadata = "", limits = FileStoreLimits()): FileStoreRequest =
  beginRequest(Write, store, directory, name, bytes, metadata, limits)

proc beginFileList*(store: FileStore, directory: string): FileStoreRequest =
  beginRequest(List, store, directory, "", "", "", FileStoreLimits())

proc beginFileRead*(store: FileStore, directory, name: string,
    maxBytes = 0): FileStoreRequest =
  beginRequest(Read, store, directory, name, "", "", FileStoreLimits(maxBytes: maxBytes))

proc beginFileRemove*(store: FileStore, directory, name: string): FileStoreRequest =
  beginRequest(Remove, store, directory, name, "", "", FileStoreLimits())

proc pollFileRequest*(request: var FileStoreRequest): FileStoreResponse =
  if request.pending:
    result = takeResponse(int32(request))
    if result.ready:
      request = FileStoreRequest(0)

proc discardFileRequest*(request: var FileStoreRequest) =
  if request.pending:
    discardResponse(int32(request))
    request = FileStoreRequest(0)

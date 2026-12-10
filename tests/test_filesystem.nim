## Native persistent file store tests for Windows, macOS, and Linux.
import std/[os, osproc, tempfiles]
import windy/filesystem

const
  Store = FileStore(database: "windy-native-files")
  OtherStore = FileStore(database: "windy-native-files-other")
  Directory = "records"
  Binary = "\x00\xff\x00Windy\x80\x0a\x0d\x1a"
  Metadata = "Binary file 雪"
  PortableName = "../CON\\replay:🐊.bin"

proc finish(request: FileStoreRequest): FileStoreResponse =
  doAssert request.pending
  var pending = request
  for attempt in 0 ..< 2000:
    result = pending.pollFileRequest()
    if result.ready:
      doAssert not pending.pending
      doAssert not pending.pollFileRequest().ready
      return
    sleep(5)
  raise newException(IOError, "File store request timed out")

proc succeed(request: FileStoreRequest): FileStoreResponse =
  result = finish(request)
  doAssert result.error.len == 0, result.error

proc names(directory: string): seq[string] =
  for entry in Store.beginFileList(directory).succeed().entries:
    result.add entry.name

proc write(directory, name, bytes: string, limits = FileStoreLimits()): string =
  Store.beginFileWrite(directory, name, bytes, limits = limits).succeed().data

proc startChild(mode: string): Process =
  startProcess(getAppFilename(), args = [mode], options = {poParentStreams})

proc waitForChild(child: Process, mode: string) =
  let exitCode = child.waitForExit(30000)
  doAssert exitCode == 0, "File store child " & mode & " exited with " & $exitCode

proc runChild(mode: string) =
  let child = startChild(mode)
  defer: child.close()
  child.waitForChild(mode)

proc checkContents() =
  let entries = Store.beginFileList(Directory).succeed().entries
  doAssert entries.len == 2
  doAssert entries[0].name == "empty.bin" and entries[0].size == 0
  let entry = entries[1]
  doAssert entry.name == PortableName and entry.size == Binary.len
  doAssert entry.metadata == Metadata and entry.modifiedMs > 0
  doAssert Store.beginFileRead(Directory, PortableName).succeed().data == Binary
  doAssert Store.beginFileRead(Directory, "empty.bin").succeed().data == ""

proc checkTrimming() =
  let countLimit = FileStoreLimits(maxFiles: 2)
  discard write("by-count", "first", "1234", countLimit)
  discard write("by-count", "second", "5678", countLimit)
  discard write("by-count", "first", "abcd", countLimit)
  doAssert names("by-count") == @["first", "second"]
  doAssert Store.beginFileRead("by-count", "first").succeed().data == "abcd"
  discard write("by-count", "third", "xyz", countLimit)
  doAssert names("by-count") == @["third", "first"]
  doAssert Store.beginFileRead("by-count", "second").finish().error.len > 0

  let byteLimit = FileStoreLimits(maxBytes: 6)
  let first = write("by-size", "", "1234", byteLimit)
  let second = write("by-size", "", "5678", byteLimit)
  doAssert first.len > 0 and second.len > 0 and first != second
  doAssert names("by-size") == @[second]
  doAssert Store.beginFileWrite("by-size", second, "oversized", limits = byteLimit)
    .finish().error.len > 0
  doAssert names("by-size") == @[second]
  doAssert Store.beginFileRead("by-size", second).succeed().data == "5678"

proc checkConcurrentWrites() =
  let first = startChild("writer-a")
  defer: first.close()
  let second = startChild("writer-b")
  defer: second.close()
  first.waitForChild("writer-a")
  second.waitForChild("writer-b")
  doAssert names("concurrent").len == 8
  for writer in ["writer-a", "writer-b"]:
    for index in 0 ..< 4:
      let name = writer & "-" & $index
      doAssert Store.beginFileRead("concurrent", name).succeed().data == name

proc run() =
  let sandbox = createTempDir("windy-filesystem-", "")
  defer: removeDir(sandbox)
  let marker = sandbox / "escape-marker"
  writeFile(marker, "outside the store")
  putEnv("WINDY_FILE_STORE_DIR", sandbox / "store")

  doAssert names(Directory).len == 0
  runChild("write")
  runChild("read")
  checkContents()

  doAssert Store.beginFileRead(Directory, PortableName, maxBytes = 2).finish().error.len > 0
  doAssert Store.beginFileRead(Directory, "absent.bin").finish().error.len > 0
  doAssert OtherStore.beginFileList(Directory).succeed().entries.len == 0
  doAssert names("other-directory").len == 0
  discard Store.beginFileRemove(Directory, "absent.bin").succeed()
  discard Store.beginFileRemove(Directory, "empty.bin").succeed()
  doAssert names(Directory) == @[PortableName]

  let pathStore = FileStore(database: "../")
  let directory = "../../"
  let name = "../escape-marker"
  doAssert pathStore.beginFileWrite(directory, name, "inside the store").succeed().data == name
  doAssert pathStore.beginFileRead(directory, name).succeed().data == "inside the store"
  doAssert readFile(marker) == "outside the store"
  doAssert names(directory).len == 0
  discard write("case", "Replay", "uppercase")
  discard write("case", "replay", "lowercase")
  doAssert names("case") == @["replay", "Replay"]
  doAssert Store.beginFileRead("case", "Replay").succeed().data == "uppercase"

  var request = Store.beginFileList(Directory)
  var copied = request
  request.discardFileRequest()
  doAssert not request.pending and not request.pollFileRequest().ready
  let released = copied.pollFileRequest()
  doAssert released.ready and released.error.len > 0 and not copied.pending

  checkTrimming()
  checkConcurrentWrites()
  doAssert names(Directory) == @[PortableName]
  echo "Native file store tests passed"

case paramCount()
of 0:
  run()
of 1:
  case paramStr(1)
  of "write":
    var bytes = Binary
    let request = Store.beginFileWrite(Directory, PortableName, bytes, Metadata)
    bytes[0] = 'x'
    doAssert request.succeed().data == PortableName
    doAssert write(Directory, "empty.bin", "") == "empty.bin"
  of "read":
    checkContents()
  of "writer-a", "writer-b":
    for index in 0 ..< 4:
      let name = paramStr(1) & "-" & $index
      doAssert write("concurrent", name, name) == name
  else:
    quit("Unknown file store test mode")
else:
  quit("Expected at most one file store test mode")

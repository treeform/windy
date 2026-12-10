## Runs in Chromium through run_all_emscripten --filesystem-test.
import windy/filesystem

{.emit: """
#include <emscripten.h>
EM_JS(int, filesystemTestReloaded, (), {
  return new URLSearchParams(location.search).has('reloaded');
});
EM_JS(void, filesystemTestReload, (), {
  const url = new URL(location.href);
  url.searchParams.set('reloaded', '1');
  location.replace(url);
});
EM_JS(void, filesystemTestFailWrites, (int budget), {
  if (!Module['filesystemTestWriteFailure']) {
    Module['filesystemTestWriteFailure'] = { budget: 0 };
    for (const operation of ['add', 'put']) {
      const write = IDBObjectStore.prototype[operation];
      IDBObjectStore.prototype[operation] = function (value, ...args) {
        const failure = Module['filesystemTestWriteFailure'];
        if (value instanceof Blob && failure.budget !== 0) {
          if (failure.budget > 0) failure.budget--;
          throw new DOMException('Injected write quota', 'QuotaExceededError');
        }
        return write.call(this, value, ...args);
      };
    }
  }
  Module['filesystemTestWriteFailure'].budget = budget;
});
EM_ASYNC_JS(int, filesystemTestSeedLegacy, (), {
  try {
    const db = await new Promise((resolve, reject) => {
      const request = indexedDB.open('windy-filesystem-test-legacy', 1);
      request.onupgradeneeded = () => {
        request.result.createObjectStore('entries', {keyPath: ['game', 'id']})
          .createIndex('game', 'game');
        request.result.createObjectStore('tapes');
      };
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    });
    try {
      await new Promise((resolve, reject) => {
        const tx = db.transaction(['entries', 'tapes'], 'readwrite');
        const id = 'old-' + String.fromCodePoint(0x1f40a) + '.bin';
        const metadata = '{"label":"' + String.fromCodePoint(0x96ea) + '"}';
        const blob = new Blob([new Uint8Array([0, 255, 128])]);
        tx.objectStore('entries').put({
          game: 'documents', id, order: 1, savedAt: 1700000000123,
          size: blob.size, metadata
        });
        tx.objectStore('tapes').put(blob, ['documents', id]);
        tx.oncomplete = resolve;
        tx.onabort = () => reject(tx.error);
      });
    } finally {
      db.close();
    }
    return 1;
  } catch (error) {
    console.error(error);
    return 0;
  }
});
EM_JS(void, filesystemTestPassed, (), {
  fetch('/filesystem-test-passed');
});
""".}

proc pageReloaded(): cint {.importc: "filesystemTestReloaded", nodecl.}
proc reloadPage() {.importc: "filesystemTestReload", nodecl.}
proc failWrites(budget: cint) {.importc: "filesystemTestFailWrites", nodecl.}
proc seedLegacy(): cint {.importc: "filesystemTestSeedLegacy", nodecl.}
proc reportPassed() {.importc: "filesystemTestPassed", nodecl.}
proc sleep(ms: cint) {.importc: "emscripten_sleep", header: "<emscripten.h>".}

const
  Store = FileStore(database: "windy-filesystem-test")
  OtherStore = FileStore(database: "windy-filesystem-test-isolated")
  LegacyStore = FileStore(database: "windy-filesystem-test-legacy")
  LegacyName = "old-🐊.bin"
  LegacyMetadata = "{\"label\":\"雪\"}"
  Binary = "\x00\xff\x00Windy\x80"
  Metadata = "Binary file \xe2\x98\x83"

proc finish(request: FileStoreRequest): FileStoreResponse =
  ## Waits for Chromium to finish the IndexedDB transaction.
  doAssert request.pending
  var pending = request
  for attempt in 0 ..< 1000:
    result = pending.pollFileRequest()
    if result.ready:
      doAssert not pending.pending
      return
    sleep(5)
  raise newException(IOError, "Browser file request timed out")

proc succeed(request: FileStoreRequest): FileStoreResponse =
  result = finish(request)
  doAssert result.error.len == 0, result.error

proc names(directory: string): seq[string] =
  for entry in Store.beginFileList(directory).succeed().entries:
    result.add entry.name

proc write(directory, name, bytes: string, limits = FileStoreLimits()): string =
  Store.beginFileWrite(directory, name, bytes, limits = limits).succeed().data

proc run() =
  if pageReloaded() == 0:
    doAssert names("documents").len == 0
    doAssert seedLegacy() == 1
    var source = Binary
    let request = Store.beginFileWrite("documents", "data.bin", source, Metadata)
    source[0] = 'x'
    doAssert request.succeed().data == "data.bin"
    doAssert write("documents", "empty.bin", "") == "empty.bin"
    reloadPage()
    return

  let entries = Store.beginFileList("documents").succeed().entries
  doAssert entries.len == 2
  doAssert entries[0].name == "empty.bin" and entries[0].size == 0
  doAssert entries[1].name == "data.bin" and entries[1].size == Binary.len
  doAssert entries[1].metadata == Metadata and entries[1].modifiedMs > 0
  doAssert Store.beginFileRead("documents", "data.bin").succeed().data == Binary
  doAssert Store.beginFileRead("documents", "empty.bin").succeed().data == ""
  doAssert Store.beginFileRead("documents", "data.bin", maxBytes = 2).finish().error.len > 0
  let legacy = LegacyStore.beginFileList("documents").succeed().entries
  doAssert legacy == @[FileStoreEntry(name: LegacyName, metadata: LegacyMetadata,
    modifiedMs: 1700000000123'i64, size: 3)]
  doAssert LegacyStore.beginFileRead("documents", LegacyName).succeed().data == "\x00\xff\x80"
  doAssert LegacyStore.beginFileWrite("documents", LegacyName, Binary, Metadata)
    .succeed().data == LegacyName
  doAssert LegacyStore.beginFileRead("documents", LegacyName).succeed().data == Binary
  doAssert OtherStore.beginFileList("documents").succeed().entries.len == 0
  doAssert names("another-folder").len == 0
  discard Store.beginFileRemove("documents", "empty.bin").succeed()
  doAssert names("documents") == @["data.bin"]

  let limits = FileStoreLimits(maxFiles: 2, maxBytes: 8)
  discard write("bounded", "first", "1234", limits)
  discard write("bounded", "second", "5678", limits)
  discard write("bounded", "first", "abcd", limits)
  doAssert names("bounded") == @["first", "second"]
  doAssert Store.beginFileRead("bounded", "first").succeed().data == "abcd"
  discard write("bounded", "third", "xyz", limits)
  doAssert names("bounded") == @["third", "first"]

  let byteLimits = FileStoreLimits(maxBytes: 6)
  let first = write("by-size", "", "1234", byteLimits)
  let second = write("by-size", "", "5678", byteLimits)
  doAssert first.len > 0 and second.len > 0 and first != second
  doAssert names("by-size") == @[second]
  doAssert Store.beginFileWrite("by-size", first, "oversized", limits = byteLimits)
    .finish().error.len > 0
  doAssert names("by-size") == @[second]

  let quotaLimits = FileStoreLimits(evictOldestOnQuota: true)
  discard write("quota", "oldest", "one", quotaLimits)
  discard write("quota", "newest", "two", quotaLimits)
  failWrites(-1)
  doAssert Store.beginFileWrite("quota", "failed", "three", limits = quotaLimits)
    .finish().error.len > 0
  doAssert names("quota") == @["newest", "oldest"]
  failWrites(1)
  discard write("quota", "recovered", "four", quotaLimits)
  doAssert names("quota") == @["recovered", "newest"]
  doAssert names("documents") == @["data.bin"]
  reportPassed()

run()

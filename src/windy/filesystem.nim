## Asynchronous, origin-local files for Emscripten applications.
##
## Each database contains flat directories of named binary files. Directory
## and file names are storage keys. The browser manages quota and persistence.

type
  BrowserFileStore* = object
    database*: string

  BrowserFileLimits* = object
    maxFiles*, maxBytes*: int
      ## Directory-wide file count and content bytes. A zero limit is uncapped.
    evictOldestOnQuota*: bool
      ## Retry a quota failure by making room in this directory.

  BrowserFileEntry* = object
    name*, metadata*: string
    modifiedMs*, size*: int64
      ## Milliseconds since the Unix epoch and byte length, respectively.

  BrowserFileRequest* = distinct int32

  BrowserFileResponse* = object
    ready*: bool
    data*, error*: string
    entries*: seq[BrowserFileEntry]

proc pending*(request: BrowserFileRequest): bool =
  int32(request) != 0

when defined(emscripten):
  import std/[json, unicode]

  type FileOperation = enum
    FileWrite, FileList, FileRead, FileRemove

  {.emit: """
  #include <emscripten.h>
  EM_JS(int, windy_file_request, (int operation, const char* databaseText,
      const char* directoryText, const char* nameText, const char* metadataText,
      const char* bytes, int length, int maxFiles, int maxBytes, int evictOnQuota), {
    const database = UTF8ToString(databaseText);
    const directory = UTF8ToString(directoryText);
    const name = UTF8ToString(nameText);
    const metadata = UTF8ToString(metadataText);
    const state = Module['windyFileStore'] ||
      (Module['windyFileStore'] = {next: 0, requests: new Map(), databases: new Map()});
    do {
      state.next = (state.next % 2147483647) + 1;
    } while (state.requests.has(state.next));
    const token = state.next;
    const response = {};
    state.requests.set(token, response);
    const encoder = new TextEncoder();

    // The version-one storage layout uses these legacy store and key names.
    // Keep them private so existing databases can be opened in place.
    const entryStore = 'entries';
    const contentStore = 'tapes';
    const directoryIndex = 'game';

    function open() {
      if (!state.databases.has(database)) {
        const pending = new Promise((resolve, reject) => {
          if (!globalThis.indexedDB) {
            return reject(new Error('Browser file storage is unavailable.'));
          }
          const request = globalThis.indexedDB.open(database, 1);
          let blocked = false;
          request.onblocked = () => {
            blocked = true;
            reject(new Error('Close older tabs to open browser file storage.'));
          };
          request.onupgradeneeded = () => {
            const db = request.result;
            db.createObjectStore(entryStore, {keyPath: ['game', 'id']})
              .createIndex(directoryIndex, 'game');
            db.createObjectStore(contentStore);
          };
          request.onerror = () => reject(request.error);
          request.onsuccess = () => {
            const db = request.result;
            if (blocked) return db.close();
            function forget() {
              if (state.databases.get(database) === pending) {
                state.databases.delete(database);
              }
            }
            db.onversionchange = () => { db.close(); forget(); };
            db.onclose = forget;
            resolve(db);
          };
        }).catch(error => {
          if (state.databases.get(database) === pending) {
            state.databases.delete(database);
          }
          throw error;
        });
        state.databases.set(database, pending);
      }
      return state.databases.get(database);
    }

    function newestFirst(a, b) {
      return b.order - a.order;
    }

    function read(db, store, query) {
      return new Promise((resolve, reject) => {
        const tx = db.transaction(store);
        const request = query(tx.objectStore(store));
        tx.oncomplete = () => resolve(request.result);
        tx.onabort = () => reject(tx.error || request.error);
      });
    }

    function write(db, fileName, blob, trim) {
      return new Promise((resolve, reject) => {
        const tx = db.transaction([entryStore, contentStore], 'readwrite');
        const entries = tx.objectStore(entryStore);
        const contents = tx.objectStore(contentStore);
        const request = entries.index(directoryIndex).getAll(directory);
        let error;
        let remaining = 0;
        tx.oncomplete = () => resolve(fileName);
        tx.onerror = event => { if (!error) error = event.target.error; };
        tx.onabort = () => reject({error: error || tx.error, canTrim: remaining > 0});
        request.onsuccess = () => {
          try {
            const rows = request.result.sort(newestFirst);
            const order = rows.length ? rows[0].order + 1 : 1;
            const existing = name ? rows.findIndex(row => row.id === fileName) : -1;
            if (existing >= 0) rows.splice(existing, 1);
            let total = rows.reduce((sum, row) => sum + row.size, blob.size);
            for (let i = 0; rows.length &&
                (i < trim || (maxFiles > 0 && rows.length >= maxFiles) ||
                  (maxBytes > 0 && total > maxBytes)); i++) {
              const oldest = rows.pop();
              total -= oldest.size;
              entries.delete([directory, oldest.id]);
              contents.delete([directory, oldest.id]);
            }
            remaining = rows.length;
            const entry = {game: directory, id: fileName, order,
              savedAt: Date.now(), size: blob.size, metadata};
            if (name) {
              contents.put(blob, [directory, fileName]);
              entries.put(entry);
            } else {
              contents.add(blob, [directory, fileName]);
              entries.add(entry);
            }
          } catch (cause) {
            error = cause;
            tx.abort();
          }
        };
      });
    }

    async function perform() {
      if (operation === 0) {
        if (maxBytes > 0 && length > maxBytes) {
          throw new Error('This file exceeds the directory size limit.');
        }
        // Blob copies its input, but it cannot read a shared WASM heap view.
        const view = HEAPU8.subarray(bytes, bytes + length);
        const contents = typeof SharedArrayBuffer !== 'undefined' &&
          view.buffer instanceof SharedArrayBuffer ? view.slice() : view;
        const blob = new Blob([contents],
          {type: 'application/octet-stream'});
        const fileName = name || Array.from(
          globalThis.crypto.getRandomValues(new Uint8Array(16)),
          byte => byte.toString(16).padStart(2, '0')).join('');
        const db = await open();
        for (let trim = 0; ; trim = trim ? trim * 2 : 1) {
          try {
            return encoder.encode(await write(db, fileName, blob, trim));
          } catch (failure) {
            if (!evictOnQuota || !failure.canTrim ||
                failure.error?.name !== 'QuotaExceededError') {
              throw failure.error || failure;
            }
          }
        }
      }
      const db = await open();
      if (operation === 1) {
        const rows = await read(db, entryStore, store => store.index(directoryIndex).getAll(directory));
        return encoder.encode(JSON.stringify(rows.sort(newestFirst)
          .map(({id, savedAt, size, metadata}) =>
            ({name: id, modifiedMs: savedAt, size, metadata}))));
      }
      if (operation === 2) {
        const blob = await read(db, contentStore, store => store.get([directory, name]));
        if (!blob) throw new Error('This file no longer exists.');
        if (!(blob instanceof Blob) || blob.size > 2147483647 ||
            (maxBytes > 0 && blob.size > maxBytes)) {
          throw new Error('This file has an invalid size.');
        }
        return new Uint8Array(await blob.arrayBuffer());
      }
      return await new Promise((resolve, reject) => {
        const tx = db.transaction([entryStore, contentStore], 'readwrite');
        tx.oncomplete = () => resolve(new Uint8Array());
        tx.onabort = () => reject(tx.error);
        tx.objectStore(entryStore).delete([directory, name]);
        tx.objectStore(contentStore).delete([directory, name]);
      });
    }

    perform().then(data => {
      response.bytes = data;
      response.status = operation === 1 ? 3 : 1;
    }, error => {
      const message = error?.name === 'QuotaExceededError' ?
        'Browser file storage is full.' :
        (error?.message || 'Browser file storage is unavailable.');
      response.bytes = encoder.encode(message);
      response.status = 2;
    });
    return token;
  });
  EM_JS(int, windy_file_status, (int token), {
    const response = Module['windyFileStore']?.requests.get(token);
    return response ? response.status || 0 : -1;
  });
  EM_JS(int, windy_file_length, (int token), {
    return Module['windyFileStore'].requests.get(token).bytes.length;
  });
  EM_JS(void, windy_file_copy, (int token, char* output), {
    HEAPU8.set(Module['windyFileStore'].requests.get(token).bytes, output);
  });
  EM_JS(void, windy_file_release, (int token), {
    Module['windyFileStore']?.requests.delete(token);
  });
  EM_JS(int, windy_file_download, (const char* name, const char* bytes, int length), {
    try {
      const view = HEAPU8.subarray(bytes, bytes + length);
      const contents = typeof SharedArrayBuffer !== 'undefined' &&
        view.buffer instanceof SharedArrayBuffer ? view.slice() : view;
      const blob = new Blob([contents],
        {type: 'application/octet-stream'});
      const url = URL.createObjectURL(blob);
      setTimeout(() => URL.revokeObjectURL(url), 10000);
      const link = document.createElement('a');
      link.href = url;
      link.download = UTF8ToString(name);
      document.body.appendChild(link);
      try {
        link.click();
      } finally {
        link.remove();
      }
      return 1;
    } catch (_) {
      return 0;
    }
  });
  """.}

  proc windy_file_request(operation: cint, database, directory, name, metadata,
    bytes: cstring, length, maxFiles, maxBytes, evictOnQuota: cint): cint {.importc, nodecl.}
  proc windy_file_status(token: cint): cint {.importc, nodecl.}
  proc windy_file_length(token: cint): cint {.importc, nodecl.}
  proc windy_file_copy(token: cint, output: cstring) {.importc, nodecl.}
  proc windy_file_release(token: cint) {.importc, nodecl.}
  proc windy_file_download(name, bytes: cstring, length: cint): cint {.importc, nodecl.}

  proc checkText(value, label: string) =
    if '\0' in value or value.validateUtf8() >= 0:
      raise newException(ValueError, label & " must be UTF-8 text without NUL bytes")

  proc beginRequest(operation: FileOperation, store: BrowserFileStore,
      directory: string, name = "", bytes = "", metadata = "",
      limits = BrowserFileLimits()): BrowserFileRequest =
    if store.database.len == 0:
      raise newException(ValueError, "The browser file database name is empty")
    if limits.maxFiles < 0 or limits.maxBytes < 0:
      raise newException(ValueError, "Browser file limits must be nonnegative")
    if operation in {FileRead, FileRemove} and name.len == 0:
      raise newException(ValueError, "The browser file name is empty")
    checkText(store.database, "Database name")
    checkText(directory, "Directory name")
    checkText(name, "File name")
    checkText(metadata, "File metadata")
    BrowserFileRequest(windy_file_request(cint(operation), store.database.cstring,
      directory.cstring, name.cstring, metadata.cstring, bytes.cstring, cint(bytes.len),
      cint(limits.maxFiles), cint(limits.maxBytes), cint(limits.evictOldestOnQuota)))

  proc beginFileWrite*(store: BrowserFileStore, directory, name, bytes: string,
      metadata = "", limits = BrowserFileLimits()): BrowserFileRequest =
    ## Stores bytes and metadata together, replacing an existing named file.
    ## An empty name allocates a unique name. A successful response contains
    ## the written name. Limit enforcement evicts the oldest files in this
    ## directory as part of the same transaction.
    beginRequest(FileWrite, store, directory, name, bytes, metadata, limits)

  proc beginFileList*(store: BrowserFileStore, directory: string): BrowserFileRequest =
    ## Returns directory entries newest first without reading file contents.
    beginRequest(FileList, store, directory)

  proc beginFileRead*(store: BrowserFileStore, directory, name: string,
      maxBytes = 0): BrowserFileRequest =
    ## Returns the original bytes in data. A positive maxBytes bounds the read.
    beginRequest(FileRead, store, directory, name, limits = BrowserFileLimits(maxBytes: maxBytes))

  proc beginFileRemove*(store: BrowserFileStore, directory, name: string): BrowserFileRequest =
    ## Removes the named file and its metadata. A missing file needs no cleanup.
    beginRequest(FileRemove, store, directory, name)

  proc discardFileRequest*(request: var BrowserFileRequest) =
    ## Releases the response. An already submitted storage transaction can complete.
    if request.pending:
      windy_file_release(cint(int32(request)))
      request = BrowserFileRequest(0)

  proc pollFileRequest*(request: var BrowserFileRequest): BrowserFileResponse =
    ## Consumes a completed response and leaves the request idle.
    if not request.pending: return
    let token = cint(int32(request))
    let status = windy_file_status(token)
    if status == 0: return
    if status < 0:
      request = BrowserFileRequest(0)
      return BrowserFileResponse(ready: true, error: "This file request has been released.")
    var bytes = newString(int(windy_file_length(token)))
    if bytes.len > 0:
      windy_file_copy(token, bytes.cstring)
    request.discardFileRequest()
    result.ready = true
    case status
    of 1:
      result.data = move(bytes)
    of 2:
      result.error = move(bytes)
    of 3:
      try:
        for item in parseJson(bytes).items:
          result.entries.add BrowserFileEntry(
            name: item["name"].getStr(), metadata: item["metadata"].getStr(),
            modifiedMs: item["modifiedMs"].getBiggestInt().int64,
            size: item["size"].getBiggestInt().int64)
      except CatchableError:
        result.entries.setLen(0)
        result.error = "Could not read the browser file directory."
    else:
      result.error = "Invalid browser file response."

  proc downloadBrowserFile*(name, bytes: string): bool =
    ## Requests an ordinary browser download. Invoke from a user action where possible.
    checkText(name, "File name")
    windy_file_download(name.cstring, bytes.cstring, cint(bytes.len)) != 0

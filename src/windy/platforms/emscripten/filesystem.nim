## IndexedDB backend for Windy's persistent file store.

import ../../filesystemtypes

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
      for (const row of rows) {
        if (typeof row.id !== 'string' || typeof row.metadata !== 'string' ||
            !Number.isSafeInteger(row.savedAt) || !Number.isSafeInteger(row.size) ||
            row.size < 0) {
          throw new Error('Could not read the browser file directory.');
        }
      }
      return rows.sort(newestFirst);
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
    if (operation === 1) {
      response.entries = data;
      response.status = 3;
    } else {
      response.bytes = data;
      response.status = 1;
    }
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
EM_JS(int, windy_file_entry_count, (int token), {
  return Module['windyFileStore'].requests.get(token).entries.length;
});
EM_JS(int, windy_file_entry_text_length, (int token, int index, int metadata), {
  const entry = Module['windyFileStore'].requests.get(token).entries[index];
  return lengthBytesUTF8(metadata ? entry.metadata : entry.id);
});
EM_JS(void, windy_file_entry_text_copy, (int token, int index, int metadata,
    char* output, int capacity), {
  const entry = Module['windyFileStore'].requests.get(token).entries[index];
  stringToUTF8(metadata ? entry.metadata : entry.id, output, capacity);
});
EM_JS(double, windy_file_entry_modified, (int token, int index), {
  return Module['windyFileStore'].requests.get(token).entries[index].savedAt;
});
EM_JS(double, windy_file_entry_size, (int token, int index), {
  return Module['windyFileStore'].requests.get(token).entries[index].size;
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
proc windy_file_entry_count(token: cint): cint {.importc, nodecl.}
proc windy_file_entry_text_length(token, index, metadata: cint): cint {.importc, nodecl.}
proc windy_file_entry_text_copy(token, index, metadata: cint,
  output: cstring, capacity: cint) {.importc, nodecl.}
proc windy_file_entry_modified(token, index: cint): cdouble {.importc, nodecl.}
proc windy_file_entry_size(token, index: cint): cdouble {.importc, nodecl.}
proc windy_file_release(token: cint) {.importc, nodecl.}
proc windy_file_download(name, bytes: cstring, length: cint): cint {.importc, nodecl.}

proc beginRequest(operation: FileOperation, store: FileStore,
    directory: string, name = "", bytes = "", metadata = "",
    limits = FileStoreLimits()): FileStoreRequest =
  validateFileStoreRequest(store, directory, name, metadata, limits,
    requireName = operation in {FileRead, FileRemove})
  FileStoreRequest(windy_file_request(cint(operation), store.database.cstring,
    directory.cstring, name.cstring, metadata.cstring, bytes.cstring, cint(bytes.len),
    cint(limits.maxFiles), cint(limits.maxBytes), cint(limits.evictOldestOnQuota)))

proc beginFileWrite*(store: FileStore, directory, name, bytes: string,
    metadata = "", limits = FileStoreLimits()): FileStoreRequest =
  ## Stores bytes and metadata together, replacing an existing named file.
  ## An empty name allocates a unique name. A successful response contains
  ## the written name. Limit enforcement evicts the oldest files in this
  ## directory as part of the same transaction.
  beginRequest(FileWrite, store, directory, name, bytes, metadata, limits)

proc beginFileList*(store: FileStore, directory: string): FileStoreRequest =
  ## Returns directory entries newest first without reading file contents.
  beginRequest(FileList, store, directory)

proc beginFileRead*(store: FileStore, directory, name: string,
    maxBytes = 0): FileStoreRequest =
  ## Returns the original bytes in data. A positive maxBytes bounds the read.
  beginRequest(FileRead, store, directory, name, limits = FileStoreLimits(maxBytes: maxBytes))

proc beginFileRemove*(store: FileStore, directory, name: string): FileStoreRequest =
  ## Removes the named file and its metadata. A missing file needs no cleanup.
  beginRequest(FileRemove, store, directory, name)

proc discardFileRequest*(request: var FileStoreRequest) =
  ## Releases the response. An already submitted storage transaction can complete.
  if request.pending:
    windy_file_release(cint(int32(request)))
    request = FileStoreRequest(0)

proc copyEntryText(token, index: cint, metadata: bool): string =
  let length = windy_file_entry_text_length(token, index, cint(metadata))
  result = newString(length.int)
  if length > 0:
    windy_file_entry_text_copy(token, index, cint(metadata), result.cstring, length + 1)

proc copyResponseBytes(token: cint): string =
  result = newString(int(windy_file_length(token)))
  if result.len > 0:
    windy_file_copy(token, result.cstring)

proc pollFileRequest*(request: var FileStoreRequest): FileStoreResponse =
  ## Consumes a completed response and leaves the request idle.
  if not request.pending: return
  let token = cint(int32(request))
  let status = windy_file_status(token)
  if status == 0: return
  if status < 0:
    request = FileStoreRequest(0)
    return FileStoreResponse(ready: true, error: "This file request has been released.")
  defer: request.discardFileRequest()
  result.ready = true
  case status
  of 1:
    result.data = copyResponseBytes(token)
  of 2:
    result.error = copyResponseBytes(token)
  of 3:
    for index in 0.cint ..< windy_file_entry_count(token):
      result.entries.add FileStoreEntry(
        name: copyEntryText(token, index, metadata = false),
        metadata: copyEntryText(token, index, metadata = true),
        modifiedMs: windy_file_entry_modified(token, index).int64,
        size: windy_file_entry_size(token, index).int64)
  else:
    result.error = "Invalid browser file response."

proc downloadBrowserFile*(name, bytes: string): bool =
  ## Requests an ordinary browser download. Invoke from a user action where possible.
  validateFileStoreText(name, "File name")
  windy_file_download(name.cstring, bytes.cstring, cint(bytes.len)) != 0

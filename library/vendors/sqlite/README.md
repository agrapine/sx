# vendors/sqlite — SQLite for sx programs

- Version: **3.53.2** (`SQLITE_VERSION` in `c/sqlite3.h`)
- Source: <https://sqlite.org/2026/sqlite-amalgamation-3530200.zip>
- Zip sha256: `8a310d0a16c7a90cacd4c884e70faa51c902afed2a89f63aaa0126ab83558a32`
- Files kept: `c/sqlite3.c`, `c/sqlite3.h` (the amalgamation; `shell.c`
  and the loadable-extension SDK header `sqlite3ext.h` are not vendored)
- License: public domain (<https://sqlite.org/copyright.html>)

`@import "vendors/sqlite/sqlite.sx"` gives any sx program SQLite through
the `sqlite` scope (`sqlite.Sqlite.open`, `sqlite.Stmt`,
`sqlite.version()`, `sqlite.SQLITE_ROW`), with no system SQLite
dependency or caller-supplied build flags. The bindings
declare the amalgamation as a named `@import c` unit carrying the pinned
compile options (`SQLITE_DQS=0`, `SQLITE_THREADSAFE=1`,
`SQLITE_DEFAULT_MEMSTATUS=0`, `SQLITE_OMIT_DEPRECATED`,
`SQLITE_OMIT_SHARED_CACHE`, `SQLITE_LIKE_DOESNT_MATCH_BLOBS`,
`SQLITE_ENABLE_COLUMN_METADATA`, `SQLITE_ENABLE_FTS5`, `-O2`); sx
compiles the unit through its content-addressed object cache
(`.sx-cache/`), so the 250k-line source builds once per machine.
On Linux, the module adds `-lm` to the link for FTS5 ranking.
`sx build` links the objects into the binary; `sx run` loads them as a
PRIORITY symbol-search target ahead of the process images, so an OS
libsqlite3 of a different version can never shadow this copy. In the sx
suite, `examples/vendor/1624-vendor-sqlite-module.sx` pins the version
and a typed round trip, `examples/vendor/1628-vendor-sqlite-fts5.sx`
the full-text round trip.

## Bound surface

`sqlite.sx` maps the full practical C API (~100 functions): connection
lifecycle + openV2 flags, errors (extended codes included), statements
with the complete bind/column families, parameter and column
introspection (built with `SQLITE_ENABLE_COLUMN_METADATA`), incremental
blob I/O, the online backup API, serialize/deserialize, the progress
handler (an `@abi(.c)` function), the connection status counters
(`sqlite3_db_status64`), and the library utilities. Not bound: the other
callback-taking APIs (hooks, UDFs, collations, authorizers), the
`sqlite3_value_*` family (UDF-coupled), varargs configuration, UTF-16
variants, the mutex/VFS/vtab-authoring layers, and the subsystems this
build omits (sessions/snapshots, deprecated API). The loadable-extension
entry points are compiled but unbound, as are the FTS5 custom-tokenizer
and auxiliary-function callback APIs.

Each connection keeps a progress handler set. Every 1000 virtual-machine
steps it asks `context.io` of the call that steps (`Stmt.step`,
`Sqlite.exec`) for the cancel request of its task. A request interrupts
the statement, and the call raises `Canceled`. The VFS calls libc, so a
statement holds its thread under every `Io` until the next check.

`SQLITE_ENABLE_FTS5` compiles in the built-in FTS5 virtual-table, query,
and ranking surface. It is available through SQL — `CREATE VIRTUAL TABLE
… USING fts5`, `MATCH`, `bm25()`, and the `rank` column.

To upgrade: replace `c/sqlite3.c`/`c/sqlite3.h` with a newer
amalgamation, update this file and the version pins in consuming test
suites, and rebuild (the object cache keys on the source bytes, so the
new amalgamation recompiles automatically).

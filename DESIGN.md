# Design

The plugin learns project-local file associations from completed runs with a saved write or a successful read and eligible glob matches. It appends bounded path hints to later file-read results without reading the hinted files or changing permissions.

## Activation and boundaries

Trusted configuration calls `require('straps_related').setup({limit=5})` after Straps setup. Requiring the module alone leaves the plugin inactive. Runtime hooks observe successful file accesses and completed turns. Restricted contexts suppress history collection and history lookup. Semantic search accepts any Straps session, including subagents, and the permission gate decides which session may call the tool. The line that names `semantic_search` on a `grep` result follows semantic search: it reaches any session that is offered the tool and has a project, once per run. Guard registration, including the classifier guard, does not suppress eligible sessions. Storage errors suppress plugin behavior instead of failing the underlying tool. The first failed commit in a Neovim process shows one warning.

## History and ranking

Each project retains 64 completed association turns across both saved writes and read/glob associations. Each write associates its target with the last 32 distinct prior direct accesses in that turn. Each successful default read adds associations from its file to the eligible peers discovered by default glob in the same turn, regardless of call order. A glob alone creates no edges. The plugin considers up to 500 distinct glob peers per turn. A turn stores at most 200 peers for each target. Saved-write associations take priority, then glob peers that the turn also accessed, nearest in access order, then the other glob peers in glob order. The limit bounds the commit, which runs on the main thread. A target loses the glob peers past the limit. A candidate requires evidence from at least two prior association turns. Ranking counts distinct turns with read-only and write associations, weighted 1:2. Hint output contains at most five paths and 384 bytes, once per source per turn. These bounds keep file associations separate from transcript content.

## Semantic index

One background process per project builds the index. It holds a lock on a file, and the operating system releases the lock when the process ends. The process holds no database transaction while it encodes, and it commits each file separately, so a stopped run loses one file and a search can read at any time. A search encodes only the query. It reads the model identity and the vectors in one transaction, so it never ranks vectors from another model. A result states its coverage, because a missing hit in a partial index does not show that something is absent.

The first agent run starts indexing, so opening Neovim in a directory or changing directory never indexes it. Automatic indexing skips the home directory, the directories above it, and any unmarked path that has a component starting with a dot, which can hold private keys.

## Persistence

The store uses SQLite through LuaJIT FFI. Its private state lives under `stdpath('state')/straps-related`. State contains project and file associations with the time of each turn, and survives editor restarts. A commit deletes every project whose newest turn is older than 90 days. A commit also dates turns that have no time with the current time, so an upgrade deletes no history and turns written by an older version in another process stay valid. SQLite library discovery uses `STRAPS_RELATED_SQLITE_LIB` when set, then `sqlite3`. The Nix package replaces the fallback library name with the packaged library's absolute path.

## Packaging and verification

The flake follows straps-kagi's package, overlay, Nixvim module and development shell layout. Its lock pins dependencies. Test checks invoke `bash tests/run.sh` with an explicit SQLite shared library path and the pinned Straps source. The runner isolates specs in separate Neovim processes. A second test check uses Neovim 0.11. The Nixvim check enables both plugins and starts the configured editor.

Tests and packaging checks establish only the behaviors they execute. A declared check does not establish that a particular platform has passed it. Verification results and blockers belong in the implementation report.

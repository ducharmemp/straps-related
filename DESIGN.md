# Design

The plugin learns project-local file associations from completed writing turns. It appends bounded path hints to later file-read results without reading the hinted files or changing permissions.

## Activation and boundaries

Trusted configuration calls `require('straps_related').setup({limit=5})` after Straps setup. Requiring the module alone leaves the plugin inactive. Runtime hooks observe successful file accesses and completed turns. Restricted contexts suppress collection and lookup. Guard registration, including the classifier guard, does not suppress eligible sessions. Storage errors suppress plugin behavior instead of failing the underlying tool.

## History and ranking

Each project retains 64 completed writing turns. Each write associates its target with the last 32 distinct prior accesses in that turn. A candidate requires evidence from at least two prior writing turns. Ranking counts distinct turns with read-only and write associations, weighted 1:2. Hint output contains at most five paths and 384 bytes, once per source per turn. These bounds keep file associations separate from transcript content.

## Persistence

The store uses SQLite through LuaJIT FFI. Its private state lives under `stdpath('state')/straps-related`. State contains project and file associations and survives editor restarts. SQLite library discovery uses `STRAPS_RELATED_SQLITE_LIB` when set, then `sqlite3`. The Nix package replaces the fallback library name with the packaged library's absolute path.

## Packaging and verification

The flake follows straps-kagi's package, overlay, Nixvim module and development shell layout. Its lock pins dependencies. Test checks invoke `bash tests/run.sh` with an explicit SQLite shared library path and the pinned Straps source. The runner isolates specs in separate Neovim processes. A second test check uses Neovim 0.11. The Nixvim check enables both plugins and starts the configured editor.

Tests and packaging checks establish only the behaviors they execute. A declared check does not establish that a particular platform has passed it. Verification results and blockers belong in the implementation report.

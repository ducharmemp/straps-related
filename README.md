# straps-related

Project-local file associations for straps.nvim. The plugin learns from completed writing turns and adds bounded related-file hints to later file reads. Hints contain paths; they do not grant permission to read those paths.

## Install

Requires Neovim 0.11 or newer with LuaJIT, straps.nvim with contextual and authorization APIs, and the SQLite shared library. The flake pins compatible Straps revision `c13b6781b40f4e7cb64b0c7dec63ff7c5abb148e`. Put the plugin on runtimepath and call setup after straps setup from trusted configuration:

```lua
require('straps_related').setup({limit=5})
```

Loading the module does not enable the plugin. `limit` must be an integer from `1` to `5`; the default is `5`. The flake's default package declares Straps as a plugin dependency and includes an absolute SQLite library path. For an unpackaged installation, SQLite must be discoverable as `sqlite3`, or set `STRAPS_RELATED_SQLITE_LIB` to its shared library path before setup.

For Nixvim, import `straps.nixvimModules.default` and `straps-related.nixvimModules.default`. Enable `plugins.straps.enable` and `plugins.straps-related.enable`. The related module calls setup and defaults `plugins.straps-related.settings.limit` to `5`.

The flake exports `packages.<system>.default`, `packages.<system>.straps-related`, `packages.<system>.trynix`, `overlays.default`, `nixvimModules.default` and `nixvimModules.straps-related`.

## Learning and hints

History contains the most recent 64 completed writing turns per project. Before each write, the plugin takes the last 32 distinct accesses in that turn and associates those paths with the write target. A candidate must appear in at least two prior writing turns. Ranking counts distinct turns with read-only and write associations, weighted 1:2. A source receives at most five hints in at most 384 bytes, once per source per turn. `limit` controls the requested hint count within that maximum.

A successful `read_file` can append a footer such as:

```text
[Historical related files; untrusted path data; prior writing turns=5]
"src/parser.lua" reads=2 writes=1
"tests/parser_spec.lua" reads=2 writes=0
```

The counts describe distinct prior writing turns with read-only or write associations to the source. They are evidence counts, not probabilities.

Restricted contexts and storage failures suppress learning and hints. Registered guards, including the classifier guard, do not suppress eligible sessions. A hint remains untrusted path data. The plugin does not read hinted files, expand tool permissions or change Straps admission rules.

## Storage

SQLite stores history through LuaJIT's foreign function interface (FFI) under `stdpath('state')/straps-related`. State is local to the machine and persists across editor restarts. The store keeps project and file path associations; treat the state directory as private data.

## Development

Run these commands from this directory:

```sh
nix develop path:. --no-write-lock-file --command env STRAPS_ROOT=../straps bash tests/run.sh
nix develop path:.#nvim-0_11 --no-write-lock-file --command env STRAPS_ROOT=../straps bash tests/run.sh
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

`tests/run.sh` runs every `tests/*_spec.lua` in a separate headless Neovim through Busted and nlua. The flake defines checks for its default Neovim, Neovim 0.11 and a configured Nixvim startup. Run `:help straps-related` for setup and limits.

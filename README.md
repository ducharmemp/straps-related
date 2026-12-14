# straps-related

Project-local file associations for straps.nvim. The plugin learns from saved writes and from file reads paired with glob results in completed turns. Only `read_file` displays related-file hints. Hints contain paths; they do not grant permission to read those paths.

## Install

Requires Neovim 0.11 or newer with LuaJIT, straps.nvim with contextual and authorization APIs, and the SQLite 3.24 or later shared library. SQLite 3.31 or later adds symlink refusal at open and the `trusted_schema` restriction. The flake pins compatible Straps revision `89ff88de62e0c4facc57e9d0ff69bd389b01c48b`. Put the plugin on runtimepath and call setup after straps setup from trusted configuration:

```lua
require('straps_related').setup({limit=5})
```

Loading the module does not enable the plugin. `limit` must be an integer from `1` to `5`; the default is `5`. The flake's default package declares Straps as a plugin dependency.

When set, `STRAPS_RELATED_SQLITE_LIB` names the SQLite library in every installation; set it before setup to an absolute path, such as `/usr/lib/x86_64-linux-gnu/libsqlite3.so.0`. When it is unset, the flake's default package uses its packaged absolute library path, and an unpackaged installation asks the dynamic loader for `libsqlite3.so` (`libsqlite3.dylib` on macOS). Some distributions ship that file only in the SQLite development package; install that package or set the variable.

For Nixvim, import `straps.nixvimModules.default` and `straps-related.nixvimModules.default`. Enable `plugins.straps.enable` and `plugins.straps-related.enable`. The related module calls setup and defaults `plugins.straps-related.settings.limit` to `5`.

The flake's per-system outputs (`packages`, `devShells`, `checks`) cover `x86_64-linux`, `aarch64-linux` and `aarch64-darwin`. The flake exports `packages.<system>.default`, `packages.<system>.straps-related`, `packages.<system>.trynix`, `overlays.default`, `nixvimModules.default` and `nixvimModules.straps-related`.

## Optional semantic search

For Straps users searching by English description, `semantic_search` returns up to five saved project files in any programming language with chunk start lines. **Each search updates the index in a background process before ranking.** The agent waits for results. The first search can take minutes. The plugin leaves search disabled unless you supply all three absolute paths below. The tool declares the `read` permission category, so a top-level session runs it without a confirmation prompt.

Build the helper with `nix build path:.#semantic -o result-semantic`. Without Nix, use an executable wrapper that runs `exec python3 -I /absolute/path/to/semantic.py "$@"` with NumPy, tokenizers and ONNX Runtime installed and ripgrep on PATH. Download the [CodeRankEmbed ONNX conversion](https://huggingface.co/lprevelige/coderankembed-onnx-q8/resolve/7c302e61252ffabafa18da5f21e092b989835c34/onnx/model.onnx) and [tokenizer](https://huggingface.co/nomic-ai/CodeRankEmbed/resolve/3c4b60807d71f79b43f3c4363786d9493691f8b1/tokenizer.json). Verify their SHA-256 hashes with `sha256sum model.onnx tokenizer.json`:

```text
800617daf79153ec525cbe7029ea9e5237923695aa27b68e61ff7bb997a7904c  model.onnx
91f1def9b9391fdabe028cd3f3fcc4efd34e5d1f08c3bf2de513ebb5911a1854  tokenizer.json
```

```lua
require('straps_related').setup({semantic = {
  helper = '/absolute/path/to/result-semantic/bin/straps-semantic',
  model = '/absolute/path/to/model.onnx',
  tokenizer = '/absolute/path/to/tokenizer.json',
}})
```

Ask an ordinary top-level agent to call `semantic_search` with `query = 'save related file history'`. Use `:StrapsRelatedIndex` to preload the index. Repeat without edits and check `:messages` for `"recomputed": 0`. After a search or preload, the plugin refreshes the current project every five minutes. Use `:StrapsRelatedIndex!` to cancel indexing and stop refreshes until the next search or preload. Restart Neovim without the option to disable search.

The helper runs on CPU. Each refresh reads the model and saved project files. It recomputes embeddings for changed files and removes deleted files. SQLite retains paths, hashes and vectors under `stdpath('state')/straps-related/semantic`. Treat vectors as private. The helper sends no network requests. Straps includes returned paths in tool results. See `:help straps-related-semantic` for limits.

## Learning and hints

History contains the most recent 64 completed association turns per project. Saved writes associate their targets with the last 32 distinct direct accesses. A successful default `read_file` also associates its file with distinct default `glob` matches from the same completed turn, even if the turn saves nothing. Glob alone creates no associations. The plugin considers up to 500 distinct glob paths per turn. It uses complete matches that survive output guards and truncation, and accepts project-local regular files whose paths do not resolve to a different location through symlinks.

Glob learning requires Straps with `hook.on_file_result`, which the flake pin includes. Older versions still support saved-write learning and read hints.

A candidate must appear in at least two prior association turns. Ranking counts distinct turns with read-only and write associations, weighted 1:2. A source receives at most five hints in at most 384 bytes, once per source per turn. `limit` controls the requested hint count within that maximum.

A successful `read_file` can append a footer such as:

```text
[Historical related files; untrusted path data; prior association turns=5]
"src/parser.lua" reads=2 writes=1
"tests/parser_spec.lua" reads=2 writes=0
```

The counts describe distinct prior association turns with read-only or write associations to the source. They are evidence counts, not probabilities.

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

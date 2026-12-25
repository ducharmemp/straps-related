# straps-related

Lists, under each file the agent reads, the files it read or saved together with that file in earlier turns; optional semantic search finds project files by description. An extension for [Straps](https://github.com/ducharmemp/straps).

These hints point the agent at the files that usually change together, such as a module and its tests. Hints list paths only; they do not grant permission to read those paths.

When the agent reads a file with `read_file`, the tool result ends with a footer that lists the files the agent read or saved together with that file in earlier turns. A turn in this footer is one run: the agent's work on one message you send. A footer looks like this:

```text
[Historical related files; untrusted path data; prior association turns=5]
"src/parser.lua" reads=2 writes=1
"tests/parser_spec.lua" reads=2 writes=0
```

The footer's first line marks the lines as untrusted path data from history, so the agent treats them as file names and not as instructions; `:help straps-related-hints` explains the counts.

Semantic search is optional. It uses a local embedding model, which turns text into vectors so that code and descriptions with similar meaning get similar vectors. The model indexes the project on your CPU in the background, starting at the first agent run in a project, and the agent can ask for "the code that saves related file history" and get back up to five project files in any programming language.

straps-related makes no network requests of its own. Straps sends this extension's tool definition, its system prompt section, its search results, the footers it adds to `read_file` results and the one line it adds to a `grep` result to your session's provider with the rest of the session; the extension sends nothing else and costs nothing on its own. It keeps its history and the semantic index in SQLite under `stdpath('state')/straps-related` (see `:help straps-related-data`). The straps-suite Nix build downloads the semantic search model and tokenizer from huggingface.co; a standalone install downloads them once by the steps in `:help straps-related-semantic-setup`.

## Requirements

Neovim 0.11 or newer with LuaJIT, Straps, and the SQLite 3.24 or later shared library.

## Install

Included in [straps-suite](https://github.com/ducharmemp/straps-suite) as `extensions.related`.

Try it: `nix run github:ducharmemp/straps-related#trynix`. `trynix` is a flake package that starts Neovim with Straps and this extension configured; it leaves semantic search off. Inside it, run `:StrapsLogin` to enter an Anthropic API key, then `:Straps` to open a session.

## Quick start

Work with the agent as usual. After two separate turns in which the agent read `tests/parser_spec.lua` before saving `src/parser.lua`, the next `read_file` of `src/parser.lua` lists `tests/parser_spec.lua` in its footer. Reading `tests/parser_spec.lua` does not list `src/parser.lua`.

The extension learns these links from the agent's `read_file` calls, saves and `glob` (file-pattern search) matches within a turn, and does not record your own saves; `:help straps-related-hints` lists the rules.

## Optional semantic search

Semantic search needs three files: the helper (the `straps-semantic` program that runs the model), the model and the tokenizer. straps-suite turns semantic search on.

- In a suite installed through Nix, the suite's package supplies the three files.
- In a suite installed through lazy.nvim or vim.pack, the extension looks for `straps-semantic`, `model.onnx` and `tokenizer.json` in `stdpath('data')/straps-related`, and searches fail until those files are there.
- In a standalone install, semantic search stays off until you pass three absolute paths to `setup()`:

```lua
require('straps_related').setup({ semantic = {
  helper = '/absolute/path/to/result-semantic/bin/straps-semantic',
  model = '/absolute/path/to/model.onnx',
  tokenizer = '/absolute/path/to/tokenizer.json',
} })
```

Build the helper with `nix build github:ducharmemp/straps-related#semantic -o result-semantic`. The download links, the SHA-256 hashes and the setup without Nix are in [doc/straps-related.txt](doc/straps-related.txt), which is `:help straps-related-semantic-setup` once the extension is installed. The first index of a large project can take more than an hour. Searches work during that time and state how many files the index covers. Set `preload = false` in the `semantic` table to index only after a search or `:StrapsRelatedIndex`.

## Standalone install

lazy.nvim:

```lua
{
  'ducharmemp/straps-related',
  lazy = false,
  dependencies = { 'ducharmemp/straps' },
  main = 'straps_related',
  opts = {},
}
```

Keep your Straps spec with its `setup()` call; lazy.nvim runs it before this extension's setup.

vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({
  'https://github.com/ducharmemp/straps',
  'https://github.com/ducharmemp/straps-related',
})
require('straps').setup()
require('straps_related').setup()
```

Nixvim flake inputs:

```nix
{
  inputs.straps.url = "github:ducharmemp/straps";
  inputs.straps-related.url = "github:ducharmemp/straps-related";
}
```

Nixvim configuration:

```nix
{
  imports = [
    inputs.straps.nixvimModules.default
    inputs.straps-related.nixvimModules.default
  ];
  plugins.straps.enable = true;
  plugins.straps-related.enable = true;
  plugins.straps-related.settings = { limit = 5; };
}
```

If the SQLite library is not where the dynamic loader finds it, set `STRAPS_RELATED_SQLITE_LIB` to its absolute path; see `:help STRAPS_RELATED_SQLITE_LIB`.

## Configuration

- `limit`: hints per file, an integer from 1 to 5 (default 5).
- `semantic`: the three paths that turn on semantic search, and `preload` (default `true`), which starts background indexing at the first agent run.

See `:help straps-related` for every option and the ranking rules.

## Documentation

`:help straps-related` covers how hints are learned and ranked, semantic search setup, the commands, the options and the stored data.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the test commands.

## License

MIT. See [LICENSE](LICENSE).

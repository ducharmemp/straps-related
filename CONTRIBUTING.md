# Contributing to straps-related

## Run the tests

Run these commands from the repository root:

```sh
nix develop path:. --no-write-lock-file --command env STRAPS_ROOT=../straps bash tests/run.sh
nix develop path:.#nvim-0_11 --no-write-lock-file --command env STRAPS_ROOT=../straps bash tests/run.sh
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

`tests/run.sh` first runs `tests/semantic_test.py`, which needs `python3` with NumPy; the development shell provides both. It then runs every `tests/*_spec.lua` in a separate headless Neovim through Busted and nlua. The flake defines checks for its default Neovim, Neovim 0.11, Neovim nightly and a configured Nixvim startup.

The `tests-nightly` check runs the same tests on the Neovim nightly that `flake.lock` pins, on every system that the flake supports. A weekly CI run uses the newest nightly.

## Build the semantic helper from a checkout

```sh
nix build --no-link --no-write-lock-file --print-out-paths path:.#semantic
```

The command prints the helper's Nix store path and leaves no `result` symlink in the checkout.

## Documentation

Behavior changes go in `doc/straps-related.txt` in the same change. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases.

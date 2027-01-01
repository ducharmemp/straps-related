{
  description = "Project-local file associations for straps.nvim";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/3ec636362e1816bc2f0888fa0fa2c69f1bc9e504";
  inputs.neovim-nightly-overlay.url = "github:nix-community/neovim-nightly-overlay/28cce910aab26a7b01f25205c1407b577f724acc";
  inputs.straps = { url = "github:ducharmemp/straps/e292ec864a5fffa4c90c5b565ef17818ea98738a"; flake = false; };
  inputs.nixpkgs-0_11.url = "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d";
  inputs.nixvim.url = "github:nix-community/nixvim/453dc9c5037e6d1bec81d2a51ddacd58a2f44e9c";
  inputs.nixvim.inputs.nixpkgs.follows = "nixpkgs";
  outputs = { self, nixpkgs, nixpkgs-0_11, nixvim, straps, ... }@inputs:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      each = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      nightlyPackages = system: inputs.neovim-nightly-overlay.inputs.nixpkgs.legacyPackages.${system}.extend (_: _: {
        neovim-unwrapped = inputs.neovim-nightly-overlay.packages.${system}.default;
      });
      sqliteLibrary = pkgs: "${lib.getLib pkgs.sqlite}/lib/libsqlite3${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
      pluginSource = lib.fileset.toSource { root = ./.; fileset = lib.fileset.unions [ ./lua ./doc ./README.md ./LICENSE ]; };
      mkPlugin = pkgs: pkgs.vimUtils.buildVimPlugin {
        pname = "straps-related";
        version = "dev";
        src = pluginSource;
        dependencies = [ strapsFlake.packages.${pkgs.stdenv.hostPlatform.system}.default ];
        postInstall = ''
          substituteInPlace "$out/lua/straps_related/store.lua" --replace-fail "or 'sqlite3'" "or '${sqliteLibrary pkgs}'"
        '';
        meta = { description = "Project-local file associations for straps.nvim"; license = lib.licenses.mit; };
      };
      semantic = pkgs: pkgs.writeShellScriptBin "straps-semantic" ''
        export PATH=${lib.makeBinPath [ pkgs.ripgrep ]}
        exec ${pkgs.python3.withPackages (p: [ p.onnxruntime p.tokenizers p.numpy ])}/bin/python -I ${./semantic.py} "$@"
      '';
      testPackages = pkgs: nvimPkgs: [ nvimPkgs.neovim nvimPkgs.luajitPackages.busted nvimPkgs.luajitPackages.nlua pkgs.bash pkgs.coreutils pkgs.ripgrep
        (pkgs.python3.withPackages (p: [ p.numpy ])) ];
      strapsFlake = (import "${straps}/flake.nix").outputs { self = straps // strapsFlake; inherit nixpkgs; };
      mkCheck = pkgs: nvimPkgs: pkgs.runCommand "straps-related-tests" { nativeBuildInputs = testPackages pkgs nvimPkgs; } ''
        cp -r ${self} source
        chmod -R u+w source
        cd source
        export HOME="$TMPDIR/home" STRAPS_ROOT=${straps} STRAPS_RELATED_SQLITE_LIB=${sqliteLibrary nvimPkgs}
        mkdir -p "$HOME"
        bash tests/run.sh
        touch "$out"
      '';
      module = { lib, config, pkgs, ... }:
        let cfg = config.plugins.straps-related;
        in {
          options.plugins.straps-related = {
            enable = lib.mkEnableOption "project-local file associations for straps";
            package = lib.mkOption { type = lib.types.package; default = mkPlugin pkgs; description = "The straps-related plugin package."; };
            settings = lib.mkOption { type = with lib.types; attrsOf anything; default = { limit = 5; }; description = "Options passed to require('straps_related').setup()."; };
          };
          config = lib.mkIf cfg.enable {
            extraPlugins = [ cfg.package ];
            extraConfigLua = lib.mkAfter ''
              require("straps_related").setup(${lib.generators.toLua {} cfg.settings})
            '';
          };
        };
      mkTrynix = pkgs: pkgs.wrapNeovimUnstable pkgs.neovim-unwrapped {
        plugins = [ strapsFlake.packages.${pkgs.stdenv.hostPlatform.system}.default (mkPlugin pkgs) ];
        waylandSupport = false;
        luaRcContent = ''require("straps").setup({}) require("straps_related").setup({limit=5})'';
        wrapperArgs = [ "--prefix" "PATH" ":" (lib.makeBinPath [ pkgs.curl pkgs.ripgrep ]) ];
      };
    in {
      packages = each (pkgs: { default = mkPlugin pkgs; straps-related = mkPlugin pkgs; trynix = mkTrynix pkgs; semantic = semantic pkgs; });
      overlays.default = final: prev: { vimPlugins = prev.vimPlugins // { straps-related = mkPlugin final; }; };
      nixvimModules = { default = module; straps-related = module; };
      devShells = each (pkgs: {
        default = pkgs.mkShell {
          packages = testPackages pkgs pkgs;
          STRAPS_ROOT = toString straps;
          STRAPS_RELATED_SQLITE_LIB = sqliteLibrary pkgs;
        };
        nvim-0_11 = pkgs.mkShell {
          packages = testPackages pkgs nixpkgs-0_11.legacyPackages.${pkgs.stdenv.hostPlatform.system};
          STRAPS_ROOT = toString straps;
          STRAPS_RELATED_SQLITE_LIB = sqliteLibrary nixpkgs-0_11.legacyPackages.${pkgs.stdenv.hostPlatform.system};
        };
      });
      checks = lib.genAttrs systems (system: let pkgs = nixpkgs.legacyPackages.${system}; in {
        tests = mkCheck pkgs pkgs;
        tests-0_11 = mkCheck pkgs nixpkgs-0_11.legacyPackages.${pkgs.stdenv.hostPlatform.system};
        nixvim-startup = let
          editor = nixvim.legacyPackages.${pkgs.stdenv.hostPlatform.system}.makeNixvim {
            imports = [ strapsFlake.nixvimModules.default module ];
            plugins.straps.enable = true;
            plugins.straps-related.enable = true;
            nixpkgs.source = nixpkgs;
          };
        in pkgs.runCommand "straps-related-nixvim-startup" { nativeBuildInputs = [ editor ]; } ''
          export HOME="$TMPDIR/home"
          mkdir -p "$HOME"
          nvim --headless -c 'lua local ok, err = pcall(function() assert(require("straps_related").config().limit == 5); assert(require("straps.registry").get("hook.after_tool.related")) end); if not ok then print(err); vim.cmd("cquit 1") end' -c 'qa!'
          touch "$out"
        '';
      } // lib.optionalAttrs (inputs.neovim-nightly-overlay.packages ? ${system}) {
        tests-nightly = mkCheck pkgs (nightlyPackages system);
      });
    };
}

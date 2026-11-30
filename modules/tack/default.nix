{ lib, config, ... }:
let
  inherit (config) flake-file;
  inherit (import ../lib.nix lib) inputsExpr;

  serialize = import ./serialize.nix lib;
  fields = import ./fields.nix lib;

  tackSrc = fetchTarball {
    url = "https://github.com/manic-systems/tack/archive/refs/tags/v2.0.0.tar.gz";
    sha256 = "sha256-CUECELH3ty3Imlmbt88IC+ZkUxHPyd3FHuN9WWG4P+c=";
  };

  cfg = flake-file.tack;

  pinType = lib.types.nullOr (
    lib.types.enum [
      "flake"
      "fetch"
      "fixed"
    ]
  );

  inputOptions = fields // {
    tackType = lib.mkOption {
      type = pinType;
      default = null;
      description = "tack pin type. null defaults to flake (or fetch when `flake = false`).";
    };
    unpack = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "tarball"
          "file"
        ]
      );
      default = null;
      description = "tack unpack mode for fixed pins.";
    };
  };

  tackFields = builtins.mapAttrs (
    _: inp: lib.filterAttrs (_: v: v != null) (builtins.intersectAttrs inputOptions inp)
  ) flake-file.inputs;

  inputs = builtins.mapAttrs (name: inp: (tackFields.${name} or { }) // inp) (
    flake-file.preProcess (inputsExpr flake-file.inputs)
  );

  pinsToml = serialize {
    inherit inputs;
    inherit (cfg)
      shorturls
      allFollow
      omitInputs
      signers
      groups
      type
      fetchMode
      recomposable
      ;
  };

  tackDir = "${flake-file.intoPath}/${cfg.lockDir}";

  resolverExists = lib.hasPrefix "/" tackDir && builtins.pathExists "${tackDir}/default.nix";

  sources = if resolverExists then (import tackDir) { overrides = cfg.overrides; } else { };

  write-tack =
    pkgs:
    pkgs.writeShellApplication {
      name = "write-tack";
      meta.description = "Generate ${cfg.lockDir}/${cfg.pinsFile} from flake-file.inputs and run tack update.";
      runtimeInputs = [
        (cfg.package pkgs)
        pkgs.coreutils
        pkgs.jq
        pkgs.yj
      ];
      text = ''
        TACK_DIR=${lib.escapeShellArg tackDir}
        export TACK_DIR
        mkdir -p "$TACK_DIR"
        cp ${pkgs.writeText "pins.toml" pinsToml} "$TACK_DIR/${cfg.pinsFile}"
        chmod +w "$TACK_DIR/${cfg.pinsFile}"
        [ -e "$TACK_DIR/default.nix" ] || tack init --resolver
        if [ "$#" -gt 0 ]; then
          exec tack update "$@"
        fi
        LOCK_FILE="$TACK_DIR/pins.lock.json"
        if [ -f "$LOCK_FILE" ]; then
          CHANGED_INPUTS=$(
            jq -rn \
              --argjson pins "$(yj -t < "$TACK_DIR/${cfg.pinsFile}")" \
              --slurpfile lock "$LOCK_FILE" '
              def norm:
                if type == "object" then
                  del(.rev, .hash, .narHash, .lastModified)
                else
                  .
                end;
              ($pins.pins // $pins) as $p |
              ($lock[0].pins // $lock[0]) as $l |
              $p | keys[] | select(
                ($l[.] == null) or (($p[.] | norm) != ($l[.] | norm))
              )
            '
          )
          if [ -n "$CHANGED_INPUTS" ]; then
            echo "Updating or changing new inputs:"
            echo "$CHANGED_INPUTS"
            exec tack update "$CHANGED_INPUTS"
          else
            echo "No any new inputs: write-tack -- --all"
            exit 0
          fi
        fi
        exec tack update
      '';
    };
in
{
  config.flake-file.apps = { inherit write-tack; };

  options.flake-file.inputs = lib.mkOption {
    type = lib.types.lazyAttrsOf (
      lib.types.submodule {
        options = inputOptions;
      }
    );
  };

  options.flake-file.tack = {
    package = lib.mkOption {
      type = lib.types.functionTo lib.types.package;
      default = pkgs: pkgs.tack or (pkgs.callPackage "${tackSrc}/nix/package.nix" { });
      defaultText = lib.literalExpression "pkgs: pkgs.tack or (pkgs.callPackage \"\${tackSrc}/nix/package.nix\" { })";
      description = "Function from pkgs to the tack package providing the `tack` binary. Defaults to `pkgs.tack` when present, otherwise builds tack from a pinned source tarball.";
    };

    lockDir = lib.mkOption {
      type = lib.types.str;
      default = ".tack";
      description = "Directory holding tack pins/lock/resolver, relative to intoPath.";
    };

    pinsFile = lib.mkOption {
      type = lib.types.str;
      default = "pins.toml";
      description = "tack pins file name (the generated source of truth).";
    };

    lockFile = lib.mkOption {
      type = lib.types.str;
      default = "pins.lock.json";
      description = "tack lock file name (written by tack update, read by nix).";
    };

    type = lib.mkOption {
      type = pinType;
      default = null;
      description = "Emit `[tack] type`, the default pin type for pins with no `tackType` and `flake = true`. null omits it (tack defaults to flake). With a non-flake default, set `tackType = \"flake\"` on flake pins.";
    };

    fetchMode = lib.mkOption {
      inherit (fields.fetchMode) type default;
      description = "Emit `[tack] fetch_mode`, the default fetch mode for `fetch` pins. null omits it (tack defaults to eval).";
    };

    omitInputs = lib.mkOption {
      inherit (fields.omitInputs) type default;
      example = [ "flake-compat" ];
      description = "tack `[omit_inputs] names`: inputs dropped from every pin and its children, never fetched. An omitted input evaluates to null, so only omit inputs nothing evaluates. A pin's `keepInputs` overrides this.";
    };

    signers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
      default = { };
      example = lib.literalExpression ''{ alice = "ssh-ed25519 AAAA..."; bob = [ "keys/bob.keys" ]; }'';
      description = "tack `[signers]`: name -> key or key file (relative to the tack dir), or a list of them. Pins reference these names in `signers`.";
    };

    recomposable = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = true;
      description = "Emit `[tack] recomposable`. null omits the table.";
    };

    shorturls = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "tack `[shorturls]` scheme expansions, e.g. { gh = \"github:{path}\"; }.";
    };

    allFollow = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
      default = { };
      description = "tack `[all_follow]` rules: name -> target, or target -> [aliases].";
    };

    groups = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = removeAttrs fields [
            "group"
            "frozen"
          ];
        }
      );
      default = { };
      example = lib.literalExpression ''{ desktop.excludeFollow = [ "nixpkgs" ]; }'';
      description = "tack `[groups.<name>]` tables: keys applied to every pin whose `group` is that name. A pin can still set any of them itself.";
    };

    overrides = lib.mkOption {
      type = lib.types.raw;
      default = { };
      description = "tack resolver overrides passed as `tackOverrides`.";
    };

    sources = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = "Inputs resolved from the tack lockfile via the resolver, ready as flake inputs.";
      default = sources;
    };
  };
}

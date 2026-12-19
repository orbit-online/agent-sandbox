{
  config,
  lib,
  pkgs,
  hm,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
in
{
  options = {
    stateDir = mkOption {
      type = types.str;
      readOnly = true;
      default = (sl.idsOf launcherName).stateDir;
      defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/agent-sandbox/<app>[-<name>]"'';
      description = "Where the launcher keeps its state on the host: by default the home, the Nix store and the identity files of the sandbox, which the sources of their mounts move, and what binds take from it.";
    };
    user = {
      name = mkOption {
        type = types.passwdEntry types.str;
        default = hm.home.username;
        defaultText = lib.literalExpression "config.home.username";
        example = "user";
        description = "The name of the user in the sandbox: the account in `/etc/passwd`, `USER`, and the group of the host named after the user, if there is one. The uid and gid stay those of the user on the host.";
      };
      home = mkOption {
        type = types.passwdEntry types.str;
        default = hm.home.homeDirectory;
        defaultText = lib.literalExpression "config.home.homeDirectory";
        example = "/home/user";
        description = ''
          The home of the user in the sandbox, a clean absolute path: where the home is mounted (from `home/` in the
          state dir unless `permissions.mounts.<home>.src` says otherwise), the home in `/etc/passwd`, `HOME`, and where
          the app starts. The paths the app keeps in the home of the user on the host, such as `~/.claude` of the
          default launcher of Claude Desktop, are bound below it.
        '';
      };
    };
    sandbox = mkOption {
      type = types.deferredModule;
      default = { };
      description = "Extra nixpak configuration.";
    };
    permissions = {
      mounts = mkOption {
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                enable = mkOption {
                  type = types.bool;
                  default = true;
                  description = "Mount it.";
                };
                type = mkOption {
                  type = types.enum [
                    "bind"
                    "tmpfs"
                    "sysfs"
                  ];
                  default = "bind";
                  description = "What is mounted: `bind` the host path `src`, `tmpfs` an empty tmpfs of its own, `sysfs` a sysfs of its own, which shows the devices of the host and of the network devices only those of the sandbox.";
                };
                missing = mkOption {
                  type = types.enum [
                    "fail"
                    "skip"
                    "create"
                  ];
                  default = "fail";
                  description = "What a launch does when the host path of a bind is missing: `fail` refuses to start, `skip` leaves the bind out, `create` makes it a folder, and every missing folder above it, private to the user (mode 700) and following no link, and refuses to start when what is there isn't a folder of the user, so another user can't make it first where every user writes, such as `/tmp`. Nothing makes a file: a bind of a file that may be missing takes `skip`.";
                };
                src = mkOption {
                  type = types.str;
                  default = name;
                  defaultText = lib.literalExpression "<name>";
                  description = "Host path of a bind.";
                };
                rw = mkOption {
                  type = types.bool;
                  default = false;
                  description = "Mount read-write. A read-only tmpfs turns read-only once the mounts below it are in place.";
                };
              };
            }
          )
        );
        default = { };
        description = ''
          What the sandbox mounts, keyed by the path in the sandbox, where `{uid}` stands for the uid of the user.
          The core sets `/tmp` (a tmpfs), `/sys` (a sysfs), the home, the store and `/etc/hostname`, `hosts`,
          `machine-id`, `passwd` and `group`: change one by its path, e.g. `"/sys".type = "bind";` for the host's
          `/sys` or `"/etc/passwd".src = "/etc/passwd";` for every account of the host. The launcher writes
          `machine-id` (once), `passwd` and `group` at their sources before every launch, unless a source is the file
          of the host at that path or a store path. The launch reads `/etc/hostname` and `/etc/machine-id` from their
          sources, following no link, for the hostname and the journal folder of the sandbox, and fails without a
          hostname it can read.

          The source of a bind is an absolute path in its clean form (no `.`, `..` or empty segments; one trailing
          slash is fine). It may not hold or lie in `$XDG_DATA_HOME/agent-sandbox`, where every launcher keeps its
          state dir, except in this launcher's own `$XDG_DATA_HOME/agent-sandbox/<app>[-<name>]`; nor hold
          `$XDG_RUNTIME_DIR` or lie in the `.flatpak` or `agent-sandbox` dir there; nor be or lie in `/proc` or
          `/var/run`. An assertion checks all of this, and the launch again for the mounts it attaches. The grants of
          the permissions broker follow the same rule.

          A read-write bind of the record of the store, `<source of /nix>-store.id`, lets the sandbox rewrite the
          record by which the launcher notices a store directory the sandbox put in place of the one it made: the
          launcher then keeps that store instead of starting it afresh. (One of the folder holding the source of
          `/nix` fails the assertion below, as bwrap binds `/nix` from it.)

          The launch follows no link in a source or a destination. A link before the last name fails the launch,
          naming the link. A link at the last name of a source is mounted as the link, which the sandbox resolves
          itself; a link at the last name of a destination gets the mount on top of it.

          Every mount is `nosuid`, and `nodev` unless it binds a device node; a sysfs is `noexec` too. The launch
          mounts `/sys/fs/cgroup`, the cgroup of the sandbox, on top of what `/sys` is.

          bwrap binds `/nix` and `/nix/store`, and follows links, as does the bwrap of the state script with the home
          and the folders the app keeps in it; the launcher writes the identity files following a link in a folder
          above them. A source of any of these beneath the source of a read-write bind fails an assertion.

          Where two launchers bind one folder read-write and one of them binds something below it, the other can
          detach that bind by renaming or removing its mount point; the first then sees what the folder itself holds
          at that path.
        '';
      };
      devices = mkOption {
        type = types.attrsOf (
          types.submodule {
            options.enable = mkOption {
              type = types.bool;
              default = true;
              description = "Mount the device node.";
            };
          }
        );
        default = { };
        example = lib.literalExpression ''
          {
            "/dev/nvidiactl" = { };
            "/dev/nvidia0" = { };
            "/dev/nvidia-modeset" = { };
          }
        '';
        description = ''
          Device nodes mounted in the sandbox, keyed by their path, each only if it exists on the host at launch. No
          globs. Exposes the ioctl interface of the driver: a driver bug is a way out of the sandbox. Each is bound
          read-write from its own path, under the rules on the source of a bind.
        '';
      };
    };
    files = mkOption {
      type = types.attrsOf (
        types.submodule (
          { name, config, ... }:
          {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = "Mount the file.";
              };
              text = mkOption {
                type = types.nullOr types.lines;
                default = null;
                description = "Content of the file. Sets `source`.";
              };
              source = mkOption {
                type = types.path;
                description = "File or directory. The store of the sandbox gets it with everything it references.";
              };
            };
            config.source = lib.mkIf (config.text != null) (
              lib.mkDefault (pkgs.writeText (lib.strings.sanitizeDerivationName (baseNameOf name)) config.text)
            );
          }
        )
      );
      default = { };
      example = lib.literalExpression ''{ "/etc/foo/config.json".source = (pkgs.formats.json { }).generate "config.json" { }; }'';
      description = "Files from the Nix store mounted read-only in the sandbox, keyed by the path in the sandbox. The launch fails on a link before the last name of that path; a link at the last name gets the file on top of it.";
    };
    env = mkOption {
      type =
        let
          var = types.submodule {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = "Set the variable.";
              };
              value = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = ''
                  Value, placed between double quotes in bash at launch, so `$VAR` expands from the host
                  environment. `null` passes the host variable through when it is set.
                '';
              };
            };
          };
        in
        types.attrsOf (types.coercedTo types.str (value: { inherit value; }) var);
      default = { };
      description = "Environment variables in the sandbox, keyed by name. A string is shorthand for `value`.";
    };
    extraPath = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = lib.literalExpression ''[ "''${config.home.homeDirectory}/.claude/bin" ]'';
      description = "Directories on PATH ahead of the packages of `path`, for the app and what it runs, MCP servers included.";
    };
    path = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [
        coreutils
        findutils
        diffutils
        gnugrep
        gnused
        gawk
        git
        ripgrep
        jq
        gh
        shellcheck
        git-filter-repo
        python3
        unzip
        curl
        procps
        util-linux
        iproute2
        which
        file
        libnotify
      ];
      description = "Packages on PATH for the app and what it runs, MCP servers included.";
    };
    units = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = lib.literalExpression ''
        {
          "renew.service" = "[Service]\nType=oneshot\nExecStart=''${lib.getExe renew}";
          "renew.timer" = "[Timer]\nOnActiveSec=0\nOnUnitActiveSec=20min";
        }
      '';
      description = ''
        Units of systemd --user in the sandbox, by file name, each its text. A timer, path or socket unit is wanted
        by timers.target, paths.target or sockets.target, so it runs while the sandbox does; a service starts from one
        of them. The
        names starting with `<app>-` (`claude-desktop-` for Claude Desktop) are the module's own.
      '';
    };
  };
  config.build = {
    userUnits = config.units;
    assertions = [
      {
        assertion = !lib.any (lib.hasPrefix "${sl.app.name}-") (lib.attrNames config.units);
        message = "agent-sandbox.${sl.app.name}: units starting with ${sl.app.name}- are the module's own: ${
          lib.concatStringsSep ", " (lib.filter (lib.hasPrefix "${sl.app.name}-") (lib.attrNames config.units))
        }";
      }
    ];
  };
}

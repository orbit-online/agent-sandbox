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
      description = "Host directory for launcher state. By default it holds the sandbox home, Nix store and identity files. Set individual mount sources to move them.";
    };
    user = {
      name = mkOption {
        type = types.passwdEntry types.str;
        default = hm.home.username;
        defaultText = lib.literalExpression "config.home.username";
        example = "user";
        description = "Username in /etc/passwd and USER. Also renames the matching host group inside the sandbox. The numeric UID and GID stay the same.";
      };
      home = mkOption {
        type = types.passwdEntry types.str;
        default = hm.home.homeDirectory;
        defaultText = lib.literalExpression "config.home.homeDirectory";
        example = "/home/user";
        description = ''
          Absolute path to the sandbox home. It sets HOME, the passwd entry and the app's working directory.
          The launcher mounts `home/` from its state directory here unless you override `permissions.mounts.<home>.src`.
          App-specific binds such as Claude Desktop's `~/.claude` follow this path.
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
                  description = "Mount a host path (`bind`), an empty filesystem (`tmpfs`) or a new `sysfs`. The latter exposes host devices but shows only the sandbox’s network interfaces.";
                };
                missing = mkOption {
                  type = types.enum [
                    "fail"
                    "skip"
                    "create"
                  ];
                  default = "fail";
                  description = ''
                    If the bind source is missing, `fail` stops startup and `skip` omits the mount.
                    Use `skip` for optional files. `create` only creates directories.

                    `create` makes missing directories with mode 0700 without following symlinks.
                    The final directory must belong to the user, even if it already exists.
                    This prevents another user from claiming the path first in a shared directory such as /tmp.
                  '';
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
          Mounts keyed by destination path. Use `{uid}` for the user's numeric UID.
          Override defaults by path. For example, `"/sys".type = "bind";` exposes the host's /sys and
          `"/etc/passwd".src = "/etc/passwd";` exposes all host accounts.

          The launcher generates machine-id once and writes passwd and group at each launch.
          It leaves store paths and the host's own files at those paths untouched. It reads hostname
          and machine-id without following links to set the hostname and journal directory.
          An unreadable hostname stops startup.

          Bind sources must be absolute. Omit empty segments, `.` and `..`. One trailing slash is allowed.
          The following restrictions also apply to folder grants.

          - Keep sources outside `$XDG_DATA_HOME/agent-sandbox` and its ancestors. You may bind paths
            in this launcher's own state directory.
          - Exclude `$XDG_RUNTIME_DIR`, its ancestors and its `.flatpak` and `agent-sandbox` subtrees.
          - Exclude `/proc`, `/var/run` and their descendants.

          Keep `<source of /nix>-store.id` out of writable mounts. A sandbox that can forge this record
          can replace the store directory without triggering a fresh copy.

          The launcher rejects intermediate symlinks on either side of a mount. It mounts a final source
          symlink as a link and covers a final destination symlink with the mount.
          Bubblewrap follows links when binding /nix, /nix/store, the home and app state directories.
          Writes to identity files also follow links in parent directories. The module rejects sources
          for these paths below a writable bind source.

          All mounts use nosuid. Only device binds allow device nodes. A sysfs mount also uses noexec.
          The sandbox's own cgroup always covers /sys/fs/cgroup.

          When launchers share a writable directory, one can rename or remove a mount point beneath it
          and expose the underlying contents to the other.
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
          Device paths to bind read-write if present at launch. Globs are unsupported.
          Bind source restrictions apply. Each device exposes its driver's ioctl interface,
          so a driver vulnerability could allow a sandbox escape.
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
        Sandbox systemd user units keyed by filename. Supply the unit text as the value.
        Timers, paths and sockets start with their respective targets and can activate services.
        The module reserves names beginning with `<app>-`, such as `claude-desktop-`.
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

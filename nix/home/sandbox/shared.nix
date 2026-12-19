{
  lib,
  config,
  ...
}:
let
  inherit (lib) mkOption types;
  names = map (s: s.sandbox) config.agent-sandbox.sandboxes;
  appIds = map (s: s.appId) config.agent-sandbox.sandboxes;
  dups = l: lib.filter (n: lib.count (m: m == n) l > 1) (lib.unique l);
in
{
  key = "agent-sandbox/nix/home/sandbox/shared.nix";
  options.agent-sandbox = {
    launcherModules = mkOption {
      type = types.listOf types.deferredModule;
      default = [ ];
      description = ''
        Modules added to every launcher of every app, the default one and each of `launchers` (as
        `agent-sandbox.claude-desktop.launchers`), for options of their own next to those of the launcher:
        `permissions.commands` from the settings of a plugin, for one. Their arguments: `config` of the launcher,
        `launcherName` (null for the default launcher), the Home Manager config as `hm`, `pkgs`, `osConfig`, and the
        shared helpers of `lib.nix` as `sl`, `sl.app` the descriptor of the app. A feature with options beside the
        ones every feature has is declared with `sl.feature`, under `options.features.<name>` as
        `types.submodule [ sl.feature { options = ...; } ]`, the way `request-send.nix` declares `request-send`.
      '';
    };
    sandboxes = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            sandbox = mkOption {
              type = types.str;
              description = "Its name, `<app>[-<launcher>]`: the base of its units, slice, journald namespaces and state dir, and what the privileged helpers know it by.";
            };
            app = mkOption { type = types.str; };
            appId = mkOption {
              type = types.str;
              description = "Its app ID, by which the launcher and the broker find its running sandbox.";
            };
            index = mkOption {
              type = types.int;
              description = "Its place among its app's launchers, the default one 0.";
            };
            stateDir = mkOption { type = types.str; };
            journal = mkOption { type = types.str; };
            sandboxJournal = mkOption { type = types.str; };
            enable = mkOption {
              type = types.bool;
              description = "Whether its app is enabled.";
            };
          };
        }
      );
      internal = true;
      default = [ ];
      description = "Every sandbox of every app, enabled or not, by app and then launcher, each app's default launcher first.";
      apply = lib.sortOn (s: [
        s.app
        s.index
      ]);
    };
  };
  config.assertions = [
    {
      assertion = lib.length (lib.unique names) == lib.length names;
      message = "agent-sandbox: two sandboxes share a name, which their units, state dirs and the helpers' names would share too: ${lib.concatStringsSep ", " (dups names)}. A launcher's name joins its app's with a -, so rename the launcher";
    }
    {
      # Shared, the broker of one app would pin the sandbox of another
      assertion = lib.length (lib.unique appIds) == lib.length appIds;
      message = "agent-sandbox: two sandboxes share an app ID, by which the launcher and the permissions broker find a running sandbox: ${lib.concatStringsSep ", " (dups appIds)}. A named launcher's is its app's with .<name>";
    }
  ];
}

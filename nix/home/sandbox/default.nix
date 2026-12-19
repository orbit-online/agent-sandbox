# The descriptor of an app:
#   name             the name of the option, and the start of the names of its sandboxes, <name>[-<launcher>]
#   appId            the D-Bus app ID of the default launcher; a named launcher has <appId>.<launcher>
#   displayName      what the user sees it called
#   agent            what the broker calls the agent ("<agent> wants to …")
#   description      the text of the enable option
#   environmentPath  where the environment doc is bound for the agent
#   environment      the memo store of the app
#   modules          the launcher modules of the app: they set build.app, which prints sl.readyLine on stdout once its
#                    first window shows

{ inputs }:
app:
{
  pkgs,
  lib,
  config,
  options,
  osConfig,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.agent-sandbox.${app.name};
  sl = import ./lib.nix {
    inherit
      inputs
      pkgs
      lib
      osConfig
      app
      ;
    hm = config;
    hmOptions = options;
  };
  launcherModules = [
    ./build.nix
    ./options.nix
    ./mcp.nix
    ./core.nix
    ./fhs.nix
    ./environment.nix
    ./network.nix
    ./journal.nix
    ./store.nix
    ./theme.nix
    ./dbus.nix
    ./permissions.nix
    ./features.nix
    ./request-send.nix
    ./launch.nix
  ]
  ++ app.modules
  ++ config.agent-sandbox.launcherModules;
  specialArgs = {
    inherit
      inputs
      pkgs
      osConfig
      sl
      ;
    hm = config;
  };
  launchers = [ cfg ] ++ lib.attrValues cfg.launchers;
in
{
  imports = [ ./shared.nix ];
  options.agent-sandbox.${app.name} = mkOption {
    # shorthandOnlyDefinesConfig as types.submodule sets it, here and on launchers: consumers extend both options with
    # types.submodule, and the module system refuses to merge submodules that disagree on it
    type = types.submoduleWith {
      inherit specialArgs;
      shorthandOnlyDefinesConfig = true;
      modules = launcherModules ++ [
        {
          config._module.args.launcherName = null;
          options = {
            enable = lib.mkEnableOption "${app.description}, sandboxed with nixpak";
            launchers = mkOption {
              type = types.attrsOf (
                types.submoduleWith {
                  inherit specialArgs;
                  shorthandOnlyDefinesConfig = true;
                  modules = launcherModules ++ [ ({ name, ... }: { _module.args.launcherName = name; }) ];
                }
              );
              default = { };
              example = lib.literalExpression ''{ work.permissions.mounts."''${config.home.homeDirectory}/Workspace/work".rw = true; }'';
              description = ''
                More sandboxes next to the default one, which is always there. Each has the same options and starts from
                the module defaults: it takes no setting of the default launcher. It keeps its state in
                `~/.local/share/agent-sandbox/${app.name}-<name>`: its own home and what the app keeps there (unless
                bound) and its Nix store. It runs as `${app.name}-<name>`, shows as "${app.displayName} (<name>)", and leaves the
                URL handler of the app to the default launcher.
              '';
            };
          };
        }
      ];
    };
    default = { };
    description = "${app.description}, sandboxed: the settings of the default launcher, and more launchers in `launchers`.";
  };

  config = lib.mkMerge [
    {
      agent-sandbox.sandboxes = lib.imap0 (index: name: {
        inherit index;
        inherit (sl.idsOf name)
          sandbox
          appId
          journal
          ;
        inherit ((if name == null then cfg else cfg.launchers.${name}).build) sandboxJournal;
        app = app.name;
        inherit (cfg) enable;
      }) sl.names;
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          # The setcap helpers refuse any other sandbox name
          assertion = builtins.match "[a-z][a-z0-9-]*" app.name != null && lib.stringLength app.name <= sl.sandboxNameMax;
          message = "agent-sandbox: the app's name ${app.name} must match [a-z][a-z0-9-]* and be at most ${toString sl.sandboxNameMax} characters, as the names of its sandboxes start with it";
        }
        {
          assertion = osConfig.hardware.graphics.enable || !lib.any (l: l.features.gpu.enable) launchers;
          message = "agent-sandbox.${app.name}: the gpu feature uses the host's graphics drivers, but hardware.graphics.enable is off on this machine. Enable it there if this is a desktop; the module doesn't, so it never pulls a graphics stack onto a server.";
        }
      ]
      ++ lib.mapAttrsToList (name: _: {
        assertion = !lib.any (l: lib.elem name l.build.reservedMcpServerNames) launchers;
        message = "agent-sandbox.${app.name}: programs.mcp.servers.${name} has the name of one of the sandbox's own MCP servers; rename it";
      }) (
        lib.optionalAttrs config.programs.mcp.enable (
          lib.filterAttrs (_: s: lib.hm.mcp.resolveEnabled s != false) config.programs.mcp.servers
        )
      )
      ++ lib.concatMap (l: l.build.assertions) launchers;
      home.packages = map (l: l.build.package) launchers;
      # A busy sandbox leaves the desktop two thirds of the CPU.
      # Stopping the slice stops the app: keep-old covers a changed unit, RefuseManualStop a new or removed one.
      systemd.user.slices = lib.listToAttrs (
        map (
          n:
          lib.nameValuePair (lib.removeSuffix ".slice" (sl.sliceOf n)) {
            Unit = {
              X-SwitchMethod = "keep-old";
              RefuseManualStop = true;
            };
            Slice.CPUWeight = 50;
          }
        ) sl.names
      );
    })
  ];
}

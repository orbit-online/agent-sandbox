{
  lib,
  pkgs,
  config,
  ...
}:
let
  inherit (lib) mkOption types;
  internal =
    type:
    mkOption {
      inherit type;
      internal = true;
      visible = false;
    };
  list = type: internal (types.listOf type) // { default = [ ]; };
in
{
  options.build = {
    storeRoots = list types.package // {
      description = "Everything the sandbox runs from the store, env values and bind sources included: the closure nixpak binds covers only the app and extraStorePaths. The launcher copies the closure into the store of the sandbox before every launch, as bwrap would make unregistered mountpoints there for paths the store lacks.";
    };
    nixpak = list types.deferredModule;
    fhsBwrapArgs = list types.str;
    mounts = internal types.package // {
      description = "The mounts subid-broker attaches into the mount namespace of the app, as JSON.";
    };
    sw = list types.package // {
      description = "Packages on /run/current-system/sw of the sandbox besides those on PATH.";
    };
    pathPackages = list types.package // {
      description = "Packages of the app on the PATH of the sandbox, after `path`.";
    };
    stateHome = internal types.lines // {
      default = "";
      description = "The part of the app in the home step of the state script: bash run confined after the core part, with stateVars as readonly variables and stateInputs on PATH.";
    };
    stateVars = internal (types.attrsOf types.str) // {
      default = { };
    };
    stateInputs = list types.package;
    fhsEnvArgs = internal (types.functionTo types.attrs) // {
      description = "What the core adds to the buildFHSEnv arguments of the app, as a function of them. sl.fhsAppOf and sl.fhsEnvOf apply it.";
    };
    launcherConfig = internal (types.attrsOf types.anything) // {
      default = { };
    };
    desktopActions = internal (types.attrsOf types.str) // {
      default = { };
      description = "Actions of the .desktop file after Shell, each the argument it runs the launcher with.";
    };
    assertions = list types.attrs;
    coreMounts = list types.str // {
      description = "The paths of the mounts the core adds for itself. The environment doc lists them only when read-write, and an app may treat them apart.";
    };
    environmentMount = internal (types.functionTo (types.attrsOf types.anything)) // {
      default = m: {
        listed = m.rw || !lib.elem m.path config.build.coreMounts;
        tags = [ ];
      };
      description = "How the environment doc lists a mount, given with its path: whether at all (`listed`), and what it says besides rw or ro and its type (`tags`).";
    };
    appArgs = list types.str // {
      description = "Arguments the launcher puts ahead of those of the caller on every start and re-entry of the app.";
    };
    reservedMcpServerNames = list types.str // {
      description = "The names of the MCP servers of the sandbox itself, which no entry of programs.mcp.servers fills.";
    };
    mcpServers = internal (types.attrsOf (pkgs.formats.json { }).type) // {
      description = "The mcpServers of the launcher as the app gets them. An app that doesn't hand them to the agents it runs leaves the tools of the broker out of their reach.";
    };
    sandboxJournal = internal (types.nullOr types.str) // {
      description = "The journald namespace of the host the sandbox writes to, with `permissions.journal` host.";
    };
    appLog = internal types.bool // {
      default = false;
      description = "Whether app-log copies the output of the app into the journald of the sandbox, with `permissions.journal` sandbox or volatile.";
    };
    userUnits = internal (types.attrsOf types.lines) // {
      default = { };
      description = "Units of the systemd --user of the sandbox, by file name. A timer, path or socket unit is wanted by timers.target, paths.target or sockets.target.";
    };
    userUnitsDir = internal types.package;
    devices = internal (types.listOf types.str);
    homeDirs = list types.str // {
      description = "The directories the state script works in: the home of the sandbox and the bind sources of those the app keeps in the home.";
    };
    etcEntries = internal (types.listOf types.str) // {
      description = "What the /etc of the sandbox takes from the /etc of the host.";
    };
    app = internal types.package;
    sandboxed = internal types.raw;
    package = internal types.package;
    state = internal types.package;
  };
}

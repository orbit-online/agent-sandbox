{
  lib,
  pkgs,
  config,
  osConfig,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  sandboxed = config.build.sandboxed;
  launcher = lib.getExe sl.packages.launcher;
  # sloth.env of nixpak panics on an unset variable: an unset passthrough variable is left out here
  vars = lib.concatStringsSep "\n  " (
    lib.mapAttrsToList (
      n: v: if v.value == null then "\${${n}+\"${n}=\$${n}\"}" else "\"${n}=${v.value}\""
    ) (lib.filterAttrs (_: v: v.enable) config.env)
  );
  wrapper = pkgs.writeShellApplication {
    name = ids.sandbox;
    text = ''
      VARS=(
        ${vars}
      )
      ${config.build.wrapperPrelude}
      exec ${launcher} start --config=${launcherConfig} --vars-fd=3 -- "$@" 3< <(printf '%s\0' "''${VARS[@]}")
    '';
  };
  launcherConfig = pkgs.writeText "launcher${ids.suffix}.json" (builtins.toJSON config.build.launcherConfig);
in
{
  options.build.desktop = {
    entries = mkOption {
      type = types.attrsOf types.str;
      default = { };
      internal = true;
      description = "Keys of [Desktop Entry] besides those the core writes (Name, Exec, StartupWMClass, Actions, MimeType): Icon, Categories, Comment, Keywords, ….";
    };
    execArgs = mkOption {
      type = types.str;
      default = "%U";
      internal = true;
      description = "What Exec passes the launcher after its name.";
    };
    mimeTypes = mkOption {
      type = types.listOf types.str;
      default = [ ];
      internal = true;
      description = "The MIME types the default launcher handles (x-scheme-handler/claude); a named launcher none.";
    };
    actions = mkOption {
      type = types.attrsOf (
        types.submodule {
          options.name = mkOption { type = types.str; };
          options.args = mkOption { type = types.str; };
        }
      );
      default = { };
      internal = true;
      description = "Actions of the app, by id, ahead of those of the core (Shell, Permissions): the launcher run with `args`.";
    };
    icons = mkOption {
      type = types.nullOr types.path;
      default = null;
      internal = true;
      description = "A share/icons tree the default launcher installs, which Icon names an icon in.";
    };
  };

  options.build.wrapperPrelude = mkOption {
    type = types.lines;
    default = "";
    internal = true;
    description = "Bash the wrapper runs on the host ahead of the launcher, which may rewrite the arguments (`\"$@\"`) before they reach the launcher and so the app: Paseo makes a relative directory absolute.";
  };

  options.splash = {
    logo = mkOption {
      type = types.nullOr types.path;
      default = ./assets/orbit-landskab-farve.svg;
      defaultText = lib.literalMD "the Orbit logo, `assets/orbit-landskab-farve.svg`";
      description = "The main logo of the splash the launcher shows while the sandbox starts, for a light background.";
    };
    logoDark = mkOption {
      type = types.nullOr types.path;
      default = ./assets/orbit-landskab-farve-negativ.svg;
      defaultText = lib.literalMD "the Orbit logo for dark backgrounds, `assets/orbit-landskab-farve-negativ.svg`";
      description = "The main logo of the splash on a dark desktop. Without it, `logo`.";
    };
    agentLogo = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "The logo of the agent the sandbox runs, beside the main logo and a bit smaller. The app's icon by default.";
    };
  };

  config.build.launcherConfig = {
    inherit (ids)
      appId
      slice
      appPid
      stateDir
      home
      etc
      ;
    inherit (ids) sandbox;
    inherit (config.build) appArgs;
    # What the launcher calls the app ("Starting <app>")
    app = sl.app.displayName;
    unit = ids.appUnit;
    inherit (ids) journal;
    inherit (config.build) sandboxJournal;
    inherit (config) user;
    journalInside = config.permissions.journal == "sandbox";
    homeDirs = lib.unique config.build.homeDirs;
    shell = config.env.SHELL.value;
    # As the mount list: no missing is fail
    binds = lib.mapAttrsToList (
      _: b: { inherit (b) src; } // lib.optionalAttrs (b.missing != "fail") { inherit (b) missing; }
    ) (lib.filterAttrs (_: m: m.enable && m.type == "bind") config.permissions.mounts);
    state = lib.getExe config.build.state;
    nixpakLauncher = lib.getExe sandboxed.config.script;
    ready = sl.readyLine;
    relaunch = sl.relaunchStatus;
    tools = {
      ip = lib.getExe' pkgs.iproute2 "ip";
      journalctl = lib.getExe' osConfig.systemd.package "journalctl";
      nsenter = lib.getExe' pkgs.util-linux "nsenter";
      nixStore = lib.getExe' osConfig.nix.package "nix-store";
      setpriv = lib.getExe' pkgs.util-linux "setpriv";
      systemctl = lib.getExe' osConfig.systemd.package "systemctl";
      systemdRun = lib.getExe' osConfig.systemd.package "systemd-run";
      systemdCat = lib.getExe' osConfig.systemd.package "systemd-cat";
      unshare = lib.getExe' pkgs.util-linux "unshare";
      inherit (osConfig.security) wrapperDir;
    };
    splash = [
      (lib.getExe' sl.packages.permissions-window "sandbox-splash")
      "--title=${ids.displayName}"
    ]
    ++ lib.optional (config.splash.logo != null) "--logo=${config.splash.logo}"
    ++ lib.optional (config.splash.logoDark != null) "--logo-dark=${config.splash.logoDark}"
    ++ lib.optional (config.splash.agentLogo != null) "--agent-logo=${config.splash.agentLogo}";
  };

  # Exec runs the launcher by name from PATH: gnome-shell keeps a .desktop file until it notices a change, which a
  # profile switch doesn't make, so a store path there would run the launcher of an old generation
  config.build.package =
    let
      d = config.build.desktop;
      line = k: v: "${k}=${v}\n";
      appActions = lib.mapAttrsToList (n: a: {
        inherit n;
        name = a.name;
        exec = "${ids.sandbox} ${a.args}";
      }) d.actions;
      coreActions = lib.mapAttrsToList (n: arg: {
        inherit n;
        name = n;
        exec = "${ids.sandbox} ${arg}";
      }) config.build.desktopActions;
      shell = {
        n = "Shell";
        name = "New shell";
        exec = "${lib.getExe pkgs.xdg-terminal-exec} ${ids.sandbox} --shell";
      };
      actionList = map (a: a) appActions ++ [ shell ] ++ coreActions;
      text =
        "[Desktop Entry]\n"
        + line "Type" "Application"
        + line "Name" ids.displayName
        + line "Exec" "${ids.sandbox}${lib.optionalString (d.execArgs != "") " ${d.execArgs}"}"
        + line "StartupWMClass" ids.appId
        + line "Actions" "${lib.concatMapStringsSep ";" (a: a.n) actionList};"
        + lib.optionalString (launcherName == null && d.mimeTypes != [ ]) (
          line "MimeType" "${lib.concatStringsSep ";" d.mimeTypes};"
        )
        + lib.concatStrings (lib.mapAttrsToList line d.entries)
        + lib.concatMapStrings (a: "\n[Desktop Action ${a.n}]\n" + line "Exec" a.exec + line "Name" a.name) actionList;
      desktopFile = pkgs.writeTextDir "share/applications/${ids.desktopFile}" text;
    in
    pkgs.symlinkJoin {
      name = "${ids.sandbox}-sandboxed";
      paths = [
        wrapper
        desktopFile
      ]
      ++ lib.optional (launcherName == null && d.icons != null) (
        pkgs.runCommand "${ids.sandbox}-icons" { } "mkdir -p $out/share && ln -s ${d.icons} $out/share/icons"
      );
    };
}

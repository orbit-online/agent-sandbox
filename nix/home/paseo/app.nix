{
  lib,
  pkgs,
  config,
  hm,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  pkg = config.package;
  appRoot = pkgs.runCommand "paseo-app-root${ids.suffix}" { } ''
    mkdir $out
    cp ${
      pkgs.replaceVars ./index.js {
        ready = builtins.toJSON sl.readyLine;
        main = builtins.toJSON "${pkg}/share/paseo-desktop/packages/desktop/dist/main.js";
      }
    } $out/index.js
    cp ${
      pkgs.writeText "package.json" (
        builtins.toJSON {
          name = "paseo-sandbox";
          # Packaged, the desktop takes its version from here, and one that differs from the version of the daemon
          # restarts a daemon the desktop manages at every launch
          inherit (pkg) version;
          main = "index.js";
          # The app ID of the windows
          desktopName = ids.desktopFile;
        }
      )
    } $out/package.json
  '';
in
{
  options.package = mkOption {
    type = types.package;
    default = sl.packages.paseo-desktop;
    defaultText = lib.literalExpression "agent-sandbox.packages.\${system}.paseo-desktop";
    description = "The Paseo desktop app, laid out as a packaged Electron app (`libexec/paseo-desktop/paseo-electron`).";
  };
  options.build.appRoot = mkOption {
    type = types.package;
    internal = true;
    readOnly = true;
    default = appRoot;
    description = "The app root the launcher's app runs from: package.json and index.js.";
  };

  config = {
    # Paseo runs from the store as it is. The FHS env is for the agents, the shells of its terminals and tools fetched
    # at runtime
    build.app = sl.fhsEnvOf config {
      name = "paseo";
      runScript = "${pkg}/libexec/paseo-desktop/paseo-electron ${appRoot} --no-sandbox";
    };
    build.storeRoots = [ appRoot ];
    build.stateInputs = [
      pkgs.jq
      pkgs.gawk
    ];
    build.stateVars = {
      PASEO_CONFIG = "${sl.hostPathOf config launcherName ".paseo"}/config.json";
      PASEO_DEFAULTS = "${./config-defaults.json}";
    };
    build.homeDirs = sl.boundHomeDirsOf config [ ".paseo" ];
    # `paseo .`: made absolute while the cwd of the caller still holds. Paseo opens it where it is bound at that path
    build.wrapperPrelude = ''
      args=()
      for a; do
        [[ $a == /* || $a == -* || $a == *:* || ! -d $a ]] || a=$(${pkgs.coreutils}/bin/realpath -s -- "$a")
        args+=("$a")
      done
      set -- "''${args[@]}"
    '';
    build.stateHome = builtins.readFile ./home.sh;
    # As the upstream paseo-desktop.desktop has them
    build.desktop = {
      entries = {
        Categories = "Development";
        Comment = "Self-hosted daemon for AI coding agents";
        GenericName = "AI Coding Agents";
        Icon = "paseo-desktop";
        Version = "1.5";
      };
      # Upstream registers no scheme: Paseo takes links as arguments
      mimeTypes = [
        "x-scheme-handler/paseo"
        "x-scheme-handler/agent"
      ];
      icons = "${pkg}/share/icons";
    };
    splash.agentLogo = lib.mkDefault "${pkg}/share/icons/hicolor/512x512/apps/paseo-desktop.png";
    build.assertions = [
      {
        assertion =
          !lib.any (v: config.env.${v}.enable or false) [
            "PASEO_DESKTOP_WINDOW_CONTROLS"
            "APPIMAGE"
          ];
        message = "${ids.opt}env must not set PASEO_DESKTOP_WINDOW_CONTROLS (Paseo throws at startup when packaged) or APPIMAGE (electron-updater would update the app)";
      }
      {
        assertion = config.build.appArgs == [ ];
        message = "${ids.opt}Paseo takes no arguments but an absolute directory and a paseo://h/<server>/agent/<agent> link, and runs as its CLI on any other; pass Chromium's switches in env.PASEO_ELECTRON_FLAGS";
      }
    ];
  };
}

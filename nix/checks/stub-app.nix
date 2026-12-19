# Stands in for claude-desktop in the VM test, in the same shape: a buildFHSEnv with passthru.unwrapped holding
# lib/claude-desktop/resources/app.asar, so the asar patch and the FHS overrides of the module apply to it.
# It prints stub-app-start-<hostname> first. Each launch appends a line to ~/stub-app.log: pid, net, mount and pid namespace, CapEff, and the reply of the bus to
# RequestName for the name of the tray item (1 when it got the name, denied when the proxy refused).
# `--exec CMD...` runs CMD instead, which through the claude:// re-entry means inside the running sandbox.
{
  lib,
  stdenvNoCC,
  buildFHSEnv,
  writeShellScript,
  writeScriptBin,
  asar,
  coreutils,
  glib,
  libnotify,
  program ? "claude-desktop",
  desktopFiles ? null,
}:
let
  app = writeShellScript program ''
    args=()
    for a; do [[ $a == --password-store=basic ]] || args+=("$a"); done
    if [[ ''${args[0]:-} == --exec ]]; then
      exec "''${args[@]:1}"
    fi
    echo "stub-app-start-$HOSTNAME"
    ns() { ${lib.getExe' coreutils "readlink"} /proc/self/ns/$1; }
    while read -r k v; do [[ $k != CapEff: ]] || caps=$v; done </proc/self/status
    # DO_NOT_QUEUE | REPLACE_EXISTING, as Chromium asks.
    bus=denied
    if reply=$(${lib.getExe' glib "gdbus"} call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
      --method org.freedesktop.DBus.RequestName "org.freedesktop.StatusNotifierItem-$$-1" 6 2>/dev/null) &&
      [[ $reply =~ ^\(uint32\ ([0-9]+),\)$ ]]; then
      bus=''${BASH_REMATCH[1]}
    fi
    echo "$$ $(ns net) $(ns mnt) $(ns pid) $caps $bus" >>"$HOME/stub-app.log"
    # A window that takes its time.
    if [[ -e $HOME/stub-slow-ready ]]; then
      ${lib.getExe' coreutils "rm"} "$HOME/stub-slow-ready"
      ${lib.getExe' coreutils "sleep"} 5
    fi
    # The patched asar of the real app prints this once its first window is ready.
    echo 'agent-sandbox: ready'
    if [[ -e $HOME/stub-relaunch ]]; then
      ${lib.getExe' coreutils "rm"} "$HOME/stub-relaunch"
      # Time for the launcher to read the ready line, as the real app relaunches long after its window is up.
      ${lib.getExe' coreutils "sleep"} 1
      exit 75
    fi
    exec ${lib.getExe' coreutils "sleep"} infinity
  '';
  unwrapped = stdenvNoCC.mkDerivation {
    pname = "${program}-stub";
    version = "0";
    dontUnpack = true;
    nativeBuildInputs = [ asar ];
    installPhase = ''
      mkdir -p app $out/bin $out/share/applications $out/lib/claude-desktop/resources
      echo '{"main": "main.js"}' >app/package.json
      echo '"use strict";' >app/main.js
      # The tray icon choice of the real app, minified, for the patch of the module.
      echo 'function c(e){return e||rk()==="gnome"||a.nativeTheme.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png"}' >>app/main.js
      # How the real app reaches its session manager, where the patch of the module hooks in notify.js.
      echo 'async function m(){let{claudeCodeSessionManager:s}=await Promise.resolve().then((()=>require("./index.chunk-m.js"))).then((e=>e.t))}' >>app/main.js
      echo 'exports.t={claudeCodeSessionManager:{}}' >app/index.chunk-m.js
      # The module installs this .desktop file under the app ID of each launcher.
      ${
        if desktopFiles == null then
          ''
            printf '%s\n' '[Desktop Entry]' Name=Claude Actions=NewChat 'Exec=claude-desktop %U' 'MimeType=x-scheme-handler/claude;' StartupWMClass=com.anthropic.Claude \
              "" '[Desktop Action NewChat]' 'Name=New chat' 'Exec=claude-desktop claude://claude.ai/new' \
              >$out/share/applications/com.anthropic.Claude.desktop
          ''
        else
          lib.concatStrings (
            lib.mapAttrsToList (n: text: "cp ${builtins.toFile n text} $out/share/applications/${n}\n") desktopFiles
          )
      }
      # The icon of the .desktop files and the splash.
      mkdir -p $out/share/icons/hicolor/256x256/apps
      cp ${../home/sandbox/assets/orbit-landskab-farve.svg} $out/share/icons/hicolor/256x256/apps/${program}.svg
      # Unpacked like the native modules of the real app, so app.asar.unpacked exists.
      touch app/stub.node
      asar pack app $out/lib/claude-desktop/resources/app.asar --unpack '{*.node,github-mcp-server}'
      ln -s ${app} $out/bin/${program}
    '';
  };
in
buildFHSEnv {
  pname = program;
  version = "0";
  passthru = { inherit unwrapped; };
  targetPkgs = _: [
    unwrapped
    # notify-send, through libnotify as Electron.
    libnotify
    (writeScriptBin "nettest" (builtins.readFile ../../scripts/nettest.sh))
  ];
  runScript = program;
  extraInstallCommands = ''
    ln -s ${unwrapped}/share $out/share
  '';
}

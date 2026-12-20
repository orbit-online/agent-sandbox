# Stands in for packages.paseo-desktop in the VM test, with what the module uses of it in the same places.
# paseo-electron runs the app root in node against a fake Electron.
# `<app root> --no-sandbox --exec CMD...` runs CMD instead, which through the re-entry of the launcher means inside the
# running sandbox.
{
  lib,
  runCommand,
  writeShellScript,
  nodejs-slim,
}:
let
  electron = writeShellScript "paseo-electron" ''
    if [[ ''${2:-} == --no-sandbox && ''${3:-} == --exec ]]; then
      exec "''${@:4}"
    fi
    exec ${lib.getExe nodejs-slim} ${./paseo-stub-electron.js} "$0" "$@"
  '';
  # The agent logo of the splash, 1x1 and transparent.
  png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
in
runCommand "paseo-desktop-stub"
  {
    version = "0.22.1-stub";
    meta.mainProgram = "paseo-desktop";
  }
  ''
    mkdir -p $out/libexec/paseo-desktop $out/share/paseo-desktop/packages/desktop/dist \
      $out/share/icons/hicolor/512x512/apps
    ln -s ${electron} $out/libexec/paseo-desktop/paseo-electron
    cp ${./paseo-stub-main.js} $out/share/paseo-desktop/packages/desktop/dist/main.js
    echo ${png} | base64 -d >$out/share/icons/hicolor/512x512/apps/paseo-desktop.png
  ''

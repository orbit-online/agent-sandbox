# On this nixpkgs: Electron 44, which upstream builds against, and the hash of the npm deps as the fetchNpmDeps of
# this nixpkgs makes them, which differs from nix/npm-deps.hash of upstream. Bump the hash with the input.
# The build of upstream skips install scripts, so the postinstall never applies the patches in patches/ and the
# renderer fails with React error #130 at its first render (getpaseo/paseo#7673). Drop the preBuild once the build of
# upstream runs the postinstall.
#
# Electron 44 takes a binary named `electron` for an unpackaged app (tried: a copy under another name has
# `app.isPackaged` true, a link doesn't, as /proc/self/exe resolves it), and unpackaged Paseo runs in development mode:
# React DevTools fetched from Google, userData picked by `git rev-parse` in the cwd. Hence the layout of the packaged
# Linux build of electron-builder, around a copy named `Paseo`.
# `resources/app.asar` is a directory without a package.json, so Electron falls back to default_app.asar, which runs
# the app root given as the first argument. Without a `package-type` file and $APPIMAGE, the AppImageUpdater of
# electron-updater stays inactive.
{
  input,
  lib,
  stdenv,
  electron_44,
  makeWrapper,
  wrapGAppsHook3,
  gsettings-desktop-schemas,
  glib,
  gtk3,
  gtk4,
}:
let
  upstream = input.packages.${stdenv.hostPlatform.system};
  electron = electron_44.unwrapped;

  desktop =
    (upstream.desktop.override {
      electron = electron_44;
      paseo = upstream.paseo.override { npmDepsHash = "sha256-m0ZCp6m2nqQfJt/W5F/YnnVK2NzWlI1cpDmLF2unjHA="; };
    }).overrideAttrs
      (old: {
        preBuild = (old.preBuild or "") + ''
          npm run postinstall
        '';
        # The packaged app starts the daemon and the CLI through it. The unpackaged app never loads it, so the runtime
        # trace leaves it out.
        postInstall = (old.postInstall or "") + ''
          install -Dm644 packages/desktop/dist/daemon/node-entrypoint-runner.js \
            $out/share/paseo-desktop/packages/desktop/dist/daemon/node-entrypoint-runner.js
        '';
      });
in
stdenv.mkDerivation {
  pname = "paseo-desktop";
  inherit (desktop) version;

  nativeBuildInputs = [
    makeWrapper
    wrapGAppsHook3
  ];
  # The environment that the electron wrapper of nixpkgs sets
  buildInputs = [
    gsettings-desktop-schemas
    glib
    gtk3
    gtk4
  ];
  dontWrapGApps = true;

  buildCommand = ''
    gappsWrapperArgsHook
    share=${desktop}/share/paseo-desktop
    dir=$out/libexec/paseo-desktop
    res=$dir/resources
    mkdir -p $res $out/bin $out/share

    for f in ${electron}/libexec/electron/*; do
      case "$(basename "$f")" in
        electron | resources) ;;
        *) ln -s "$f" "$dir/" ;;
      esac
    done
    cp ${electron}/libexec/electron/electron $dir/Paseo
    ln -s ${electron}/libexec/electron/resources/default_app.asar $res/

    # What the packaged code paths of Paseo read in resources/
    mkdir $res/app.asar
    ln -s $share/node_modules $res/app.asar/node_modules
    mkdir $res/app.asar.unpacked
    ln -s $share/packages/desktop/dist $res/app.asar.unpacked/dist
    ln -s $share/packages/app/dist $res/app-dist
    ln -s $share/packages/desktop/assets/icon.png $res/icon.png
    ln -s $share/packages/desktop/assets/editor-targets $res/editor-target-icons
    # A copy: the shim follows links to itself and finds the binary at ../Paseo from where it ends up
    install -Dm755 ${input}/packages/desktop/bin/paseo $res/bin/paseo
    patchShebangs $res/bin/paseo

    makeWrapper $dir/Paseo $dir/paseo-electron \
      "''${gappsWrapperArgs[@]}" \
      --set CHROME_DEVEL_SANDBOX $dir/chrome-sandbox
    makeWrapper $dir/paseo-electron $out/bin/paseo-desktop \
      --add-flags "$share/electron-app --no-sandbox --class=paseo-desktop" \
      --set CHROME_DESKTOP paseo-desktop.desktop

    ln -s ${desktop}/share/{applications,icons} $out/share/
    ln -s $share $out/share/paseo-desktop
  '';

  passthru.unpackaged = desktop;

  meta = desktop.meta // {
    mainProgram = "paseo-desktop";
    platforms = lib.platforms.linux;
  };
}

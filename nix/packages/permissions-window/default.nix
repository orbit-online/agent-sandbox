{
  buildGoModule,
  kdePackages,
  lib,
  lexend,
  makeWrapper,
  qadwaitadecorations-qt6,
  pkg-config,
  writeShellApplication,
  ...
}:
let
  inherit (kdePackages) qtbase qtdeclarative;
  # Only these: the Qt plugins and QML modules of the host may be of another Qt than the one linked. The style and
  # platform theme of Plasma among them, so the window looks like the rest of the desktop
  qmlPath = lib.makeSearchPath qtbase.qtQmlPrefix [
    qtdeclarative
    kdePackages.qqc2-desktop-style
    kdePackages.kirigami.unwrapped
    kdePackages.sonnet
  ];
  pluginPath = lib.makeSearchPath qtbase.qtPluginPrefix [
    qtbase
    kdePackages.qtwayland
    kdePackages.plasma-integration
    kdePackages.qqc2-desktop-style
    # Decorations with a shadow where the window draws its own (GNOME): the default of Qt has none
    qadwaitadecorations-qt6
    kdePackages.qtsvg
  ];
in
buildGoModule (finalAttrs: {
  pname = "permissions-window";
  version = "0.1.0";
  # A Go module of its own: a change to the root go.mod or go.sum doesn't rebuild it (the cgo build against Qt is
  # slow), and miqt stays out of the root module
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      ./main.go
      ./window.go
      ./window_test.go
      ./Main.qml
      ./Permissions.qml
      ./Section.qml
      ./TabPage.qml
      ./Card.qml
      ./FieldRow.qml
      ./Quote.qml
      ./CallList.qml
      ./RequestRow.qml
      ./GrantRow.qml
      ./Badges.qml
      ./Badge.qml
      ./ReadOnlyText.qml
      ./CommandScope.qml
      ./tst_permissions.qml
      ./Preview.qml
      ./preview-state.json
      ./splash/main.go
      ./splash/state.go
      ./splash/splash_test.go
      ./splash/Splash.qml
    ];
  };
  vendorHash = "sha256-ZkZIt1u0K249lyb24g9vuPaVwz2q/NDBVzHbQaeScwU=";
  nativeBuildInputs = [
    makeWrapper
    pkg-config
  ];
  buildInputs = [
    qtbase
    qtdeclarative
  ];
  env.CGO_ENABLED = 1;
  dontWrapQtApps = true;
  # The checkPhase of buildGoModule drops -trimpath from GOFLAGS, which changes every action ID, so go test would
  # compile the cgo of miqt again instead of taking it from the cache of the build phase
  checkFlags = [ "-trimpath" ];
  # The style of Plasma, as on the host
  preCheck = ''
    export HOME=$TMPDIR QT_QPA_PLATFORM=offscreen QT_QUICK_CONTROLS_STYLE=org.kde.desktop QML_IMPORT_PATH=${qmlPath} \
      QT_PLUGIN_PATH=${pluginPath}
  '';
  postCheck = ''
    ${lib.getExe' qtdeclarative "qmltestrunner"} -input tst_permissions.qml
  '';
  # Qt Quick draws text from distance fields by default, which smears small text, bold most, at fractional scales.
  # QML_DISABLE_DISTANCEFIELD draws the text of the controls with the glyphs of the font too, as renderType does for
  # the text of the window
  postInstall = ''
    install -Dm644 -t $out/share/permissions-window Main.qml Permissions.qml Section.qml TabPage.qml Card.qml \
      FieldRow.qml Quote.qml CallList.qml RequestRow.qml GrantRow.qml \
      Badges.qml Badge.qml ReadOnlyText.qml CommandScope.qml Preview.qml preview-state.json
    install -Dm644 -t $out/share/sandbox-splash splash/Splash.qml
    mv $out/bin/splash $out/bin/sandbox-splash
    for b in permissions-window sandbox-splash; do
      wrapProgram $out/bin/$b --set QML_IMPORT_PATH ${qmlPath} --set QT_PLUGIN_PATH ${pluginPath} \
        --unset QML2_IMPORT_PATH --set QML_DISABLE_DISTANCEFIELD 1
    done
    wrapProgram $out/bin/sandbox-splash --add-flags --title-font=${lexend}/share/fonts/truetype/lexend/lexend/Lexend-SemiBold.ttf
    # Used only where the compositor leaves decorations to the window: Plasma and COSMIC draw their own
    wrapProgram $out/bin/permissions-window --set QT_WAYLAND_DECORATION adwaita
  '';
  passthru.preview = writeShellApplication {
    name = "permissions-window-preview";
    runtimeEnv = {
      QML_BIN = lib.getExe' qtdeclarative "qml";
      QML_DIR = "${finalAttrs.finalPackage}/share/permissions-window";
      QML_IMPORT_PATH = qmlPath;
      QT_PLUGIN_PATH = pluginPath;
      QML_DISABLE_DISTANCEFIELD = "1";
    };
    text = builtins.readFile ./preview.sh;
  };
  meta = {
    description = "The Permissions window of agent-sandbox's permissions broker";
    mainProgram = "permissions-window";
    platforms = lib.platforms.linux;
  };
})

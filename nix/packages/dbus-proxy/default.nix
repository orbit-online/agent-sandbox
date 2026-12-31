{
  buildGoModule,
  lib,
  dbus,
  ...
}:
buildGoModule {
  pname = "dbus-proxy";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/dbus-proxy
      ../../../internal/journal
    ];
  };
  subPackages = [ "cmd/dbus-proxy/..." ];
  vendorHash = "sha256-7VHxn81pPNlLu1qeyfd70gTlD0mryqMWx785tqHym3s=";
  # The race detector needs cgo
  env.CGO_ENABLED = 0;
  preCheck = ''
    export CGO_ENABLED=1
  '';
  checkFlags = [ "-race" ];
  nativeCheckInputs = [ dbus ];
  meta = {
    description = "Filter a sandbox's D-Bus traffic, taking xdg-dbus-proxy's arguments";
    mainProgram = "dbus-proxy";
    platforms = lib.platforms.linux;
  };
}

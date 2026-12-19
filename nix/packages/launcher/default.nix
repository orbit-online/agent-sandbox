{
  bubblewrap,
  buildGoModule,
  dbus,
  lib,
  util-linux,
  ...
}:
buildGoModule {
  pname = "launcher";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/launcher
      ../../../internal
    ];
  };
  subPackages = [
    "cmd/launcher"
    "internal/..."
  ];
  vendorHash = "sha256-8MjdStRba6RVMaQ2mHZGO623li6fgGKLg2BhyMsZzaA=";
  env.CGO_ENABLED = 0;
  nativeCheckInputs = [
    bubblewrap
    dbus
    util-linux
  ];
  meta = {
    description = "Start a sandbox's launcher, or join the running sandbox";
    mainProgram = "launcher";
    platforms = lib.platforms.linux;
  };
}

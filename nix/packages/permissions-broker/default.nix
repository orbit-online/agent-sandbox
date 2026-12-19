{
  buildGoModule,
  lib,
  dbus,
  makeBinaryWrapper,
  util-linux,
  ...
}:
buildGoModule {
  pname = "permissions-broker";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/permissions-broker
      ../../../internal/denied
      ../../../internal/journal
      ../../../internal/mounttree
      ../../../internal/nofollow
      ../../../internal/proc
      ../../../internal/sandbox
    ];
  };
  subPackages = [ "cmd/permissions-broker/..." ];
  vendorHash = "sha256-BOb5+TmMcI6mkdbLEglsHOzzjpfzvoL27TIuGNwI63Y=";
  env.CGO_ENABLED = 0;
  nativeBuildInputs = [ makeBinaryWrapper ];
  # nsenter of the util-linux the tests ran against, for its --keep-caps behaviour; systemd-run and systemctl of the
  # host, to match the running user manager
  postInstall = ''
    wrapProgram $out/bin/permissions-broker \
      --prefix PATH : ${lib.makeBinPath [ util-linux ]} \
      --suffix PATH : /run/current-system/sw/bin
  '';
  nativeCheckInputs = [
    dbus
    util-linux
  ];
  meta = {
    description = "Grant a sandbox outside access while it runs";
    mainProgram = "permissions-broker";
    platforms = lib.platforms.linux;
  };
}

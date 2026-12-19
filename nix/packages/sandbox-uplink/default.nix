{
  buildGoModule,
  lib,
  libbpf,
  linuxHeaders,
  llvmPackages,
  runCommand,
  ...
}:
let
  object =
    runCommand "sandbox-uplink.bpf.o"
      {
        nativeBuildInputs = [ llvmPackages.clang-unwrapped ];
        src = lib.fileset.toSource {
          root = ../../..;
          fileset = lib.fileset.unions [
            ../../../cmd/sandbox-uplink/uplink.bpf.c
            ../../../internal/uplink/uplink.bpf.h
          ];
        };
      }
      ''
        clang -O2 -g -Wall -Werror -target bpf -I${lib.getDev libbpf}/include -I${linuxHeaders}/include \
          -c $src/cmd/sandbox-uplink/uplink.bpf.c -o $out
      '';
in
buildGoModule {
  pname = "sandbox-uplink";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/sandbox-uplink
      ../../../internal/journal
      ../../../internal/uplink
    ];
  };
  subPackages = [ "cmd/sandbox-uplink" ];
  vendorHash = "sha256-c4SDibQJBTsXkcVfi4x+2aq382KqP1F+79VumaZao0o=";
  env.CGO_ENABLED = 0;
  ldflags = [ "-X main.object=${object}" ];
  meta = {
    description = "Keep the programs of the sandbox network attached on the uplinks, around einat";
    mainProgram = "sandbox-uplink";
    platforms = lib.platforms.linux;
  };
}

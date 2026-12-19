{
  buildGoModule,
  lib,
  makeBinaryWrapper,
  util-linux,
  ...
}:
buildGoModule {
  pname = "subid-broker";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/subid-broker
      ../../../internal/attach
      ../../../internal/denied
      ../../../internal/journal
      ../../../internal/mounttree
      ../../../internal/nofollow
      ../../../internal/proc
    ];
  };
  subPackages = [ "cmd/subid-broker" ];
  vendorHash = "sha256-95VnlPu2HIg1F200CrZq28bwmJmmuFGNxGTeKdhr4wc=";
  env.CGO_ENABLED = 0;
  nativeBuildInputs = [ makeBinaryWrapper ];
  nativeCheckInputs = [ util-linux ];
  # argv[0] picks the mode, and the wrapper passes it on
  postInstall = ''
    wrapProgram $out/bin/subid-broker --prefix PATH : ${lib.makeBinPath [ util-linux ]}
    ln -s subid-broker $out/bin/newuidmap
    ln -s subid-broker $out/bin/newgidmap
    ln -s subid-broker $out/bin/sandbox-hold
  '';
  meta = {
    description = "Write uid and gid maps for user namespaces inside a sandbox";
    mainProgram = "subid-broker";
    platforms = lib.platforms.linux;
  };
}

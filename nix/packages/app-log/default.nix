{
  buildGoModule,
  lib,
  ...
}:
buildGoModule {
  pname = "app-log";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/app-log
      ../../../internal/journal
    ];
  };
  subPackages = [ "cmd/app-log" ];
  vendorHash = "sha256-95VnlPu2HIg1F200CrZq28bwmJmmuFGNxGTeKdhr4wc=";
  env.CGO_ENABLED = 0;
  meta = {
    description = "Pass the output of a sandboxed app on and copy it into the journal of the sandbox";
    mainProgram = "app-log";
    platforms = lib.platforms.linux;
  };
}

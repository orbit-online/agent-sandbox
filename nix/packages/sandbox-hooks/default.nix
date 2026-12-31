{
  buildGoModule,
  lib,
  ...
}:
buildGoModule {
  pname = "sandbox-hooks";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/sandbox-hooks
      ../../../internal/caller
      ../../../internal/hookout
      ../../../internal/journal
    ];
  };
  subPackages = [ "cmd/sandbox-hooks" ];
  vendorHash = "sha256-ZH7uRqMmIiZzjXCstoBHE+zYP0mWXc3jkoaAg5gjOxE=";
  env.CGO_ENABLED = 0;
  meta = {
    description = "Run the hooks root configured for a phase of a sandbox";
    mainProgram = "sandbox-hooks";
    platforms = lib.platforms.linux;
  };
}

{
  buildGoModule,
  lib,
  ...
}:
buildGoModule {
  pname = "request-send";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../go.mod
      ../../../go.sum
      ../../../cmd/request-send
      ../../../internal/journal
    ];
  };
  subPackages = [ "cmd/request-send" ];
  vendorHash = "sha256-1LviHxfkzieE5P4cmlSpQ6eZow8EhuAwo3cy0tp/y8E=";
  env.CGO_ENABLED = 0;
  meta = {
    description = "Send HTTP requests for a sandboxed agent through your authenticating proxy";
    mainProgram = "request-send";
    platforms = lib.platforms.linux;
  };
}

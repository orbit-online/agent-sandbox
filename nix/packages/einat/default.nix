# naersk ignores the buildFeatures that package.nix of einat sets: without cargoBuildOptions the binary lacks NAT66
{
  callPackage,
  lib,
  input,
}:
callPackage "${input}/nix/package.nix" {
  naersk =
    let
      naersk = callPackage input.inputs.naersk { };
    in
    naersk
    // {
      buildPackage =
        args:
        naersk.buildPackage (
          args
          // {
            cargoBuildOptions = o: o ++ [ "--features=${lib.concatStringsSep "," args.buildFeatures}" ];
          }
        );
    };
}

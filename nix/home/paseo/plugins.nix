# Paseo bundles a plugin in memory, so a read-only store path works (Paseo v0.22.1)
{
  lib,
  pkgs,
  config,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  plugin = types.submodule {
    options.source = mkOption {
      type = types.pathInStore;
      description = "The directory of the plugin, holding its `paseo-plugin.json`: a package, a subdirectory of one (`\"\${pkg}/plugins/review\"`) or a local directory copied to the store (`\"\${./review}\"`).";
    };
    options.enabled = mkOption {
      type = types.bool;
      default = true;
      description = "Whether the plugin is on when its entry first lands in `config.json`. From then on the module leaves the switch to the user (Settings > Plugins, or `paseo plugin enable`/`disable`).";
    };
  };
  entries = lib.mapAttrs (_: p: {
    source = "directory";
    path = "${p.source}";
    inherit (p) enabled;
  }) config.plugins;
  pluginsJson = pkgs.writeText "paseo-plugins${ids.suffix}.json" (builtins.toJSON entries);
in
{
  options.plugins = mkOption {
    type = types.attrsOf (types.coercedTo types.pathInStore (source: { inherit source; }) plugin);
    default = { };
    example = lib.literalExpression ''
      {
        review = pkgs.fetchFromGitHub { owner = "acme"; repo = "paseo-review"; rev = "v1.2.0"; hash = "…"; };
        local = { source = "''${./my-plugin}"; enabled = false; };
      }
    '';
    description = ''
      Paseo plugins, by their runtime ID, merged at each launch into the `plugins` of `~/.paseo/config.json` as
      directory entries beside those of the user; an entry of the user by the same ID wins. A plugin the module wrote
      and has dropped since is removed; one removed in Paseo comes back at the next launch while it is here. With any
      plugin here, `pluginsEnabled` is set to true where unset. Plugins are trusted code: they run unconfined within the
      sandbox, as the daemon of Paseo does. Paseo provides `@getpaseo/plugin` and `zod`; other dependencies must be in
      the `node_modules` of the plugin, as Paseo runs `build` only for the plugins it installs itself.
    '';
  };

  config = {
    build.storeRoots = [ pluginsJson ];
    build.stateVars = {
      PLUGINS = "${pluginsJson}";
      PLUGIN_RECORD = "${sl.homeOf config}/.local/state/agent-sandbox/paseo-plugins.json";
    };
    build.assertions = lib.mapAttrsToList (id: _: {
      assertion = builtins.match "[a-z][a-z0-9-]*" id != null;
      message = "${ids.opt}plugins.${id}: a Paseo plugin ID is a lowercase letter, then lowercase letters, digits and -";
    }) config.plugins;
  };
}

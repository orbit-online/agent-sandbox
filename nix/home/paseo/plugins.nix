# Paseo plugins from the store: each a directory entry of config.json's `plugins` (the only kind Paseo's config holds,
# protocol/src/plugin-config.ts, v0.18.0; its managed installs are directory entries too, recorded in
# ~/.paseo/plugins/sources.json, which these never are), merged at each launch by home.sh. Paseo bundles a plugin in
# memory (plugins/compiler-build.ts, `write: false`), so a read-only store path does; it provides the SDK and zod alone
# (SERVER_HOST_MODULES), so any other dependency is in the plugin's node_modules, and it runs `build` only for its
# managed installs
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
      description = "The plugin's directory, holding its `paseo-plugin.json`: a package, a subdirectory of one (`\"\${pkg}/plugins/review\"`) or a local directory copied to the store (`\"\${./review}\"`).";
    };
    options.enabled = mkOption {
      type = types.bool;
      default = true;
      description = "Whether the plugin is on when its entry first lands in `config.json`. From then on the switch in Settings > Plugins (or `paseo plugin enable`/`disable`) is the user's, and the module leaves it alone.";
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
      Paseo plugins, by their runtime ID, merged at each launch into `~/.paseo/config.json`'s `plugins` as directory
      entries beside the user's own (one of the user's by the same ID wins). A plugin the module wrote and has dropped
      since is removed; one removed in Paseo comes back at the next launch while it is here. With any plugin here,
      `pluginsEnabled` is set to true where unset. Plugins are trusted code: they run unconfined within the sandbox,
      as Paseo's daemon does. Paseo provides `@getpaseo/plugin` and `zod`; other dependencies must be in the plugin's
      `node_modules`, as Paseo runs a plugin's `build` only for what it installs itself.
    '';
  };

  config = {
    build.storeRoots = [ pluginsJson ];
    build.stateVars = {
      PLUGINS = "${pluginsJson}";
      PLUGIN_RECORD = "${ids.home}/.local/state/agent-sandbox/paseo-plugins.json";
    };
    build.assertions = lib.mapAttrsToList (id: _: {
      assertion = builtins.match "[a-z][a-z0-9-]*" id != null;
      message = "${ids.opt}plugins.${id}: a Paseo plugin ID is a lowercase letter, then lowercase letters, digits and -";
    }) config.plugins;
  };
}

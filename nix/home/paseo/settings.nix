# Paseo settings of the consumer's, merged at each launch by home.sh into config.json where it doesn't set them yet:
# over Paseo's defaults on a fresh home (config-defaults.json), below whatever the file holds after that, so a setting
# changed in Paseo (Settings, `paseo daemon config set`) stays the user's, as the module's other settings do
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
  json = pkgs.formats.json { };
  settingsJson = json.generate "paseo-initial-settings${ids.suffix}.json" config.initialSettings;
in
{
  options.initialSettings = mkOption {
    type = types.attrsOf json.type;
    default = { };
    example = lib.literalExpression ''
      {
        daemon.relay = { enabled = true; endpoint = "relay.example.org:443"; useTls = true; };
        app.baseUrl = "https://paseo.example.org";
      }
    '';
    description = ''
      Settings of Paseo's `~/.paseo/config.json`, merged in at each launch where the file doesn't set them yet: on a
      fresh home over Paseo's own defaults, in an existing file only into keys it lacks (objects merged key by key, any
      other value, a list too, whole). A key the file already has keeps its value, so these never undo a change made in
      Paseo, and a key Paseo's defaults wrote before the setting was here (`daemon.relay.enabled`, `app.baseUrl`) is
      changed in Paseo (`paseo daemon config set`). A setting dropped from here stays in the file. They land in the
      store: set no secret, so no `daemon.auth` (set the password with `paseo daemon set-password`), and no `plugins`
      (the option `plugins`).
    '';
  };

  config = {
    build.storeRoots = [ settingsJson ];
    build.stateVars.PASEO_INITIAL = "${settingsJson}";
    build.assertions = [
      {
        assertion = !lib.hasAttrByPath [ "daemon" "auth" ] config.initialSettings;
        message = "${ids.opt}initialSettings must not set daemon.auth: it would put the daemon's password in the Nix store. Set it with `paseo daemon set-password`";
      }
      {
        assertion = !config.initialSettings ? plugins;
        message = "${ids.opt}initialSettings must not set plugins, which the option plugins sets";
      }
    ];
  };
}

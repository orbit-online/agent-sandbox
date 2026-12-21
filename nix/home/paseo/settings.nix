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
  settingsJson = json.generate "paseo-initial-settings${ids.suffix}.json" config.build.initialSettings;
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
      Settings of `~/.paseo/config.json`, merged in at each launch where the file doesn't set them yet: on a fresh
      home over the defaults of Paseo, in an existing file only into keys it lacks (objects key by key, any other
      value whole, a list too). A key the file already has keeps its value, so these never undo a change made in
      Paseo; change a key the defaults of Paseo wrote before the setting was here (`daemon.relay.enabled`,
      `app.baseUrl`) in Paseo (`paseo daemon config set`). A setting dropped from here stays in the file. The settings
      land in the Nix store: no secrets, so no `daemon.auth` (set the password with `paseo daemon set-password`), and
      no `plugins` (the option `plugins`).
    '';
  };

  options.build.initialSettings = mkOption {
    type = types.attrsOf json.type;
    internal = true;
    readOnly = true;
    default = config.initialSettings;
    description = "The settings the file in PASEO_INITIAL is generated from.";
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

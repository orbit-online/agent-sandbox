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
  settingsJson = json.generate "paseo-settings${ids.suffix}.json" config.build.settings;
in
{
  options.settings = mkOption {
    type = types.attrsOf json.type;
    default = { };
    example = lib.literalExpression ''
      {
        daemon.relay = { enabled = true; endpoint = "relay.example.org:443"; useTls = true; };
        app.baseUrl = "https://paseo.example.org";
      }
    '';
    description = ''
      Settings of `~/.paseo/config.json`, written at each launch over what the file has: on a fresh home over the
      defaults of Paseo, in an existing file over the value of every key set here (objects key by key, any other
      value whole, a list too). A change made in Paseo to a key set here lasts until the next launch; to change such
      a key in Paseo, remove it from here. A key not set here is left alone, and a setting dropped from here stays
      in the file with the value it had. The settings land in the Nix store: no secrets, so no `daemon.auth` (set
      the password with `paseo daemon set-password`), and no `plugins` (the option `plugins`).
    '';
  };

  options.build.settings = mkOption {
    type = types.attrsOf json.type;
    internal = true;
    readOnly = true;
    default = config.settings;
    description = "The settings the file in PASEO_SETTINGS is generated from.";
  };

  config = {
    build.storeRoots = [ settingsJson ];
    build.stateVars.PASEO_SETTINGS = "${settingsJson}";
    build.assertions = [
      {
        assertion = !lib.hasAttrByPath [ "daemon" "auth" ] config.settings;
        message = "${ids.opt}settings must not set daemon.auth: it would put the daemon's password in the Nix store. Set it with `paseo daemon set-password`";
      }
      {
        assertion = !config.settings ? plugins;
        message = "${ids.opt}settings must not set plugins, which the option plugins sets";
      }
    ];
  };
}

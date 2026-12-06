# shellcheck shell=bash
# Paseo's home step as the state script runs it (state.sh with Paseo's app_home), unconfined, for alice with her home in
# the build's directory: $INNER, the state script's inner part, and $DEFAULTS (config-defaults.json), $SERVERS (the
# module's servers), $PLUGINS (the module's plugins: greet, and quiet off when it lands), $INITIAL (the module's
# initial settings). Checks Paseo's defaults on a fresh home with the initial settings over them and dictation off,
# the plugins and pluginsEnabled, the user's settings winning the initial ones in a file that exists and those it
# lacks filled in, a second run changing nothing, the
# user's entries kept, a server the module wrote last time and has dropped since removed, a user's server by the name of
# one of the module's winning and never recorded as the module's, and a truncated file left as it was with a warning,
# the step going on. For the plugins: the user's switch, pluginsEnabled and own plugins kept, one of the user's by a
# module plugin's ID winning and never recorded, one the module wrote last time dropped, and a module plugin at a new
# path moved there with its switch kept
set -euo pipefail
: "${INNER:?}" "${DEFAULTS:?}" "${SERVERS:?}" "${PLUGINS:?}" "${INITIAL:?}"
fail() {
  echo "paseo-home: $*" >&2
  exit 1
}
h=/build/alice/.local/share/paseo/home
config=$h/.paseo/config.json claude=$h/.claude.json record=$h/.local/state/agent-sandbox/mcp-servers.json
precord=$h/.local/state/agent-sandbox/paseo-plugins.json
greet=$(jq -r .greet.path "$PLUGINS") quiet=$(jq -r .quiet.path "$PLUGINS")
[[ -f $greet/paseo-plugin.json && -f $quiet/paseo-plugin.json ]] || fail "the plugins: $(<"$PLUGINS")"
run() { "$INNER" home 2>"$PWD/err" || fail "the step failed: $(<"$PWD/err")"; }

# The initial settings as checks.paseoSystem sets them: one over a default of Paseo's, a list replacing another
jq -e --slurpfile d "$DEFAULTS" '.daemon.relay.enabled == true and $d[0].daemon.relay.enabled == false
  and .daemon.relay.endpoint == "relay.example.org:443" and .app.baseUrl == "https://paseo.example.org"
  and .daemon.cors.allowedOrigins == ["https://paseo.example.org"]' "$INITIAL" >/dev/null ||
  fail "the initial settings: $(<"$INITIAL")"

# A fresh home: Paseo's defaults with the initial settings over them, dictation off, the servers, recorded as the
# module's
run
jq -e --slurpfile d "$DEFAULTS" --slurpfile i "$INITIAL" --arg g "$greet" --arg q "$quiet" '. == ($d[0] * $i[0]
  | .features.dictation.enabled = false
  | .pluginsEnabled = true
  | .plugins = {greet: {source: "directory", path: $g, enabled: true}, quiet: {source: "directory", path: $q, enabled: false}})' \
  "$config" >/dev/null || fail "config.json on a fresh home: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '. == {greet: $g, quiet: $q}' "$precord" >/dev/null || fail "the plugins' record: $(<"$precord")"
jq -e --slurpfile s "$SERVERS" '.mcpServers == $s[0]' "$claude" >/dev/null || fail ".claude.json: $(<"$claude")"
jq -e --slurpfile s "$SERVERS" '. == $s[0]' "$record" >/dev/null || fail "the record: $(<"$record")"
[[ $(stat -c %a "$config" "$claude") == $'600\n600' ]] || fail "the files aren't private"
[[ ! -s err ]] || fail "a warning on a fresh home: $(<err)"

# The user's own settings and servers, one by the name of the module's, and a server the module wrote last time. Of
# the initial settings: the relay switched off and the app's URL changed in Paseo, the list of origins changed, the
# endpoint gone
jq '.features.dictation.enabled = true | .daemon.relay.enabled = false | .app.baseUrl = "https://app.example.net"
  | .daemon.cors.allowedOrigins = ["https://a.example.net", "https://b.example.net"] | del(.daemon.relay.endpoint)' \
  "$config" >c && mv c "$config"
# The plugins: greet switched off and quiet on in Paseo, plugins off, a plugin of the user's, one the module wrote last
# time, and quiet's entry at the path an earlier build gave it
jq '.pluginsEnabled = false | .plugins.greet.enabled = false | .plugins.quiet.enabled = true
  | .plugins.mine = {source: "directory", path: "/srv/mine"} | .plugins.stale = {source: "directory", path: "/nix/store/old-stale"}
  | .plugins.quiet.path = "/nix/store/old-quiet"' "$config" >c && mv c "$config"
jq '.stale = "/nix/store/old-stale" | .quiet = "/nix/store/old-quiet"' "$precord" >c && mv c "$precord"
jq '.numStartups = 3 | .mcpServers.mine = {command: "/bin/mine"} | .mcpServers.permissions = {command: "/bin/users"}
  | .mcpServers.stale = {command: "/bin/old"}' "$claude" >c && mv c "$claude"
jq '.stale = {command: "/bin/old"}' "$record" >c && mv c "$record"
run
cp -r "$h" once
run
diff -r once "$h" || fail "a second run changed the home"
jq -e '.features.dictation.enabled == true and .daemon.relay == {enabled: false, endpoint: "relay.example.org:443", useTls: true}
  and .app.baseUrl == "https://app.example.net"
  and .daemon.cors.allowedOrigins == ["https://a.example.net", "https://b.example.net"]' "$config" >/dev/null ||
  fail "the user's settings in config.json: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '.pluginsEnabled == false and .plugins == {
  greet: {source: "directory", path: $g, enabled: false}, quiet: {source: "directory", path: $q, enabled: true},
  mine: {source: "directory", path: "/srv/mine"}}' "$config" >/dev/null || fail "the plugins with the user's: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '. == {greet: $g, quiet: $q}' "$precord" >/dev/null || fail "the plugins' record: $(<"$precord")"

# A plugin of the user's by the ID of the module's wins it, and the record lets it go
jq '.plugins.greet = {source: "directory", path: "/srv/greet"}' "$config" >c && mv c "$config"
run
jq -e '.plugins.greet == {source: "directory", path: "/srv/greet"}' "$config" >/dev/null || fail "the user's greet: $(<"$config")"
jq -e --arg q "$quiet" '. == {quiet: $q}' "$precord" >/dev/null || fail "the record claims the user's greet: $(<"$precord")"
jq -e '.numStartups == 3 and .mcpServers == {mine: {command: "/bin/mine"}, permissions: {command: "/bin/users"}}' \
  "$claude" >/dev/null || fail ".claude.json with the user's entries: $(<"$claude")"
jq -e '. == {}' "$record" >/dev/null || fail "the record claims the user's server: $(<"$record")"

# Truncated files: left as they were, with a warning, the step going on
printf '{"a":' >"$config"
printf '{"mcpServers":' >"$claude"
run
[[ $(<"$config") == '{"a":' && $(<"$claude") == '{"mcpServers":' ]] || fail "a truncated file was replaced"
for f in "$config" "$claude"; do
  grep -qF "paseo-state: Left $f as it was" err || fail "no warning for the truncated $f: $(<err)"
done
echo "paseo-home: ok"

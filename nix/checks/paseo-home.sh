# shellcheck shell=bash
# Runs the home step of the Paseo state script, unconfined, with the home of alice in the build directory.
# $INNER is the inner part of the state script. $DEFAULTS holds the config defaults of Paseo; $SERVERS, $PLUGINS and
# $SETTINGS hold the servers, plugins and settings of the module.
set -euo pipefail
: "${INNER:?}" "${DEFAULTS:?}" "${SERVERS:?}" "${PLUGINS:?}" "${SETTINGS:?}"
fail() {
  echo "paseo-home: $*" >&2
  exit 1
}
h=/build/alice/.local/share/agent-sandbox/paseo/home
config=$h/.paseo/config.json claude=$h/.claude.json record=$h/.local/state/agent-sandbox/mcp-servers.json
precord=$h/.local/state/agent-sandbox/paseo-plugins.json
greet=$(jq -r .greet.path "$PLUGINS") quiet=$(jq -r .quiet.path "$PLUGINS")
[[ -f $greet/paseo-plugin.json && -f $quiet/paseo-plugin.json ]] || fail "the plugins: $(<"$PLUGINS")"
run() { "$INNER" home 2>"$PWD/err" || fail "the step failed: $(<"$PWD/err")"; }

# The checks below need settings that override a default of Paseo and replace a list.
jq -e --slurpfile d "$DEFAULTS" '.daemon.relay.enabled == true and $d[0].daemon.relay.enabled == false
  and .daemon.relay.endpoint == "relay.example.org:443" and .app.baseUrl == "https://paseo.example.org"
  and .daemon.cors.allowedOrigins == ["https://paseo.example.org"]' "$SETTINGS" >/dev/null ||
  fail "the settings: $(<"$SETTINGS")"

run
jq -e --slurpfile d "$DEFAULTS" --slurpfile n "$SETTINGS" --arg g "$greet" --arg q "$quiet" '. == ($d[0] * $n[0]
  | .features.dictation.enabled = false
  | .pluginsEnabled = true
  | .plugins = {greet: {source: "directory", path: $g, enabled: true}, quiet: {source: "directory", path: $q, enabled: false}})' \
  "$config" >/dev/null || fail "config.json on a fresh home: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '. == {greet: $g, quiet: $q}' "$precord" >/dev/null || fail "the plugins' record: $(<"$precord")"
jq -e --slurpfile s "$SERVERS" '.mcpServers == $s[0]' "$claude" >/dev/null || fail ".claude.json: $(<"$claude")"
jq -e --slurpfile s "$SERVERS" '. == $s[0]' "$record" >/dev/null || fail "the record: $(<"$record")"
[[ $(stat -c %a "$config" "$claude") == $'600\n600' ]] || fail "the files aren't private"
[[ ! -s err ]] || fail "a warning on a fresh home: $(<err)"

jq '.features.dictation.enabled = true | .daemon.relay.enabled = false | .app.baseUrl = "https://app.example.net"
  | .daemon.cors.allowedOrigins = ["https://a.example.net", "https://b.example.net"] | del(.daemon.relay.endpoint)
  | .daemon.relay.publicEndpoint = "public.example.net:443" | .daemon.listen = "0.0.0.0:6767"' \
  "$config" >c && mv c "$config"
# The /nix/store/old-* paths stand for those of an earlier build.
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
jq -e --slurpfile n "$SETTINGS" '.daemon.relay == $n[0].daemon.relay + {publicEndpoint: "public.example.net:443"}
  and .app == $n[0].app and .daemon.cors == $n[0].daemon.cors' "$config" >/dev/null ||
  fail "the settings of the module over the user's in config.json: $(<"$config")"
jq -e '.features.dictation.enabled == true and .daemon.listen == "0.0.0.0:6767"' "$config" >/dev/null ||
  fail "the user's settings in config.json: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '.pluginsEnabled == false and .plugins == {
  greet: {source: "directory", path: $g, enabled: false}, quiet: {source: "directory", path: $q, enabled: true},
  mine: {source: "directory", path: "/srv/mine"}}' "$config" >/dev/null || fail "the plugins with the user's: $(<"$config")"
jq -e --arg g "$greet" --arg q "$quiet" '. == {greet: $g, quiet: $q}' "$precord" >/dev/null || fail "the plugins' record: $(<"$precord")"

jq '.plugins.greet = {source: "directory", path: "/srv/greet"}' "$config" >c && mv c "$config"
run
jq -e '.plugins.greet == {source: "directory", path: "/srv/greet"}' "$config" >/dev/null || fail "the user's greet: $(<"$config")"
jq -e --arg q "$quiet" '. == {quiet: $q}' "$precord" >/dev/null || fail "the record claims the user's greet: $(<"$precord")"
jq -e '.numStartups == 3 and .mcpServers == {mine: {command: "/bin/mine"}, permissions: {command: "/bin/users"}}' \
  "$claude" >/dev/null || fail ".claude.json with the user's entries: $(<"$claude")"
jq -e '. == {}' "$record" >/dev/null || fail "the record claims the user's server: $(<"$record")"

printf '{"a":' >"$config"
printf '{"mcpServers":' >"$claude"
run
[[ $(<"$config") == '{"a":' && $(<"$claude") == '{"mcpServers":' ]] || fail "a truncated file was replaced"
for f in "$config" "$claude"; do
  grep -qF "paseo-state: Left $f as it was" err || fail "no warning for the truncated $f: $(<err)"
done
echo "paseo-home: ok"

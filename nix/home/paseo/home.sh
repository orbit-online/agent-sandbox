# shellcheck shell=bash
# Paseo's part of the state script's home step (state.sh's app_home, run confined before each launch; app.nix and
# agents.nix set the variables). Each file goes through state.sh's merge: replaced only when the merge succeeded, else
# left as it was with a warning, the launch going on.
#   $PASEO_CONFIG, Paseo's config.json: Paseo's defaults for a fresh home ($PASEO_DEFAULTS) when missing, as Paseo
#     writes them only then and a file without daemon.relay.enabled turns the relay on, with the consumer's
#     initialSettings ($PASEO_INITIAL, settings.nix) over them; in a file that exists, those settings only where it
#     lacks them, the file's own winning; dictation off unless set.
#     Written where ~/.paseo is bound from the host too: it is Paseo's own home there, the same on both sides. Its
#     plugins with the module's ($PLUGINS, plugins.nix), by the record of the paths the module wrote ($PLUGIN_RECORD):
#     an entry still at its recorded path the module's, its path replaced (or the entry dropped, with the plugin) and its
#     `enabled` kept, the switch being the user's once the entry is there; any other the user's, which wins an ID.
#     pluginsEnabled true where unset while the module has a plugin
#   $CLAUDE_JSON, Claude Code's ~/.claude.json (empty: bound from the host as a file, the host's, left alone): its
#     mcpServers with the module's servers ($MCP_SERVERS). $MCP_RECORD holds what the module wrote there last time, by
#     name: an entry that still is what the module wrote is the module's and replaced (or dropped, with its server),
#     any other entry the user's, which wins a name and is never recorded as the module's
: "${PASEO_CONFIG:?}" "${PASEO_DEFAULTS:?}" "${PASEO_INITIAL:?}" "${PLUGINS:?}" "${PLUGIN_RECORD:?}" \
  "${MCP_SERVERS:?}" "${MCP_RECORD:?}"

mkdir -p "${PASEO_CONFIG%/*}"
mkdir -p "${PLUGIN_RECORD%/*}"
precord='{}'
[[ ! -s $PLUGIN_RECORD ]] || precord=$(<"$PLUGIN_RECORD")
# A fresh home's: Paseo's defaults with the initial settings over them
fresh=$(jq -s '.[0] * .[1]' "$PASEO_DEFAULTS" "$PASEO_INITIAL")
# shellcheck disable=SC2016 # jq's variables
if merge "$PASEO_CONFIG" "$fresh" jq --slurpfile i "$PASEO_INITIAL" --slurpfile p "$PLUGINS" --arg old "$precord" '
  $i[0] * .
  | .features.dictation.enabled |= (if . == null then false end)
  | ($old | try fromjson catch {} | if type == "object" then . else {} end) as $old
  | $p[0] as $p
  | (.plugins // {}) as $s
  | ($s | with_entries(select((.value | if type == "object" then .path else null end) as $path | $path == null or $path != $old[.key]))) as $user
  | ($p | with_entries(select(.key as $k | $user | has($k) | not)
      | .value.enabled = ([$s[.key] | objects | select(has("enabled")) | .enabled] + [.value.enabled])[0])) as $ours
  | if has("plugins") or $ours != {} then .plugins = $user + $ours else . end
  | if $p != {} and .pluginsEnabled == null then .pluginsEnabled = true else . end'; then
  # The module's entries now: those at the path the module gave them
  if ours=$(jq --slurpfile p "$PLUGINS" '(.plugins // {}) | with_entries(select(.value | type == "object") | select(.value.path == $p[0][.key].path)) | map_values(.path)' "$PASEO_CONFIG"); then
    printf '%s\n' "$ours" | replace "$PLUGIN_RECORD"
  fi
fi

if [[ -n ${CLAUDE_JSON:-} ]]; then
  mkdir -p "${MCP_RECORD%/*}"
  record='{}'
  [[ ! -s $MCP_RECORD ]] || record=$(<"$MCP_RECORD")
  # A record not an object of servers (gone astray, or a897abd's list of names) records nothing
  # shellcheck disable=SC2016 # jq's variables
  if merge "$CLAUDE_JSON" '{}' jq --slurpfile m "$MCP_SERVERS" --arg old "$record" '
    ($old | try fromjson catch {} | if type == "object" then . else {} end) as $old
    | (.mcpServers // {}) as $s
    | ($s | with_entries(select(.value != $old[.key]))) as $user
    | .mcpServers = $user + ($m[0] | with_entries(select(.key as $k | $user | has($k) | not)))'; then
    # The module's entries now: those that are the module's server as written
    if ours=$(jq --slurpfile m "$MCP_SERVERS" '.mcpServers | with_entries(select(.value == $m[0][.key]))' "$CLAUDE_JSON"); then
      printf '%s\n' "$ours" | replace "$MCP_RECORD"
    fi
  fi
fi

# shellcheck shell=bash
: "${PASEO_CONFIG:?}" "${PASEO_DEFAULTS:?}" "${PASEO_SETTINGS:?}" "${PLUGINS:?}" "${PLUGIN_RECORD:?}" \
  "${MCP_SERVERS:?}" "${MCP_RECORD:?}"

mkdir -p "${PASEO_CONFIG%/*}"
mkdir -p "${PLUGIN_RECORD%/*}"
precord='{}'
[[ ! -s $PLUGIN_RECORD ]] || precord=$(<"$PLUGIN_RECORD")
# Paseo writes its defaults to a fresh home alone, and a file without daemon.relay.enabled turns the relay on
fresh=$(jq -s '.[0] * .[1]' "$PASEO_DEFAULTS" "$PASEO_SETTINGS")
# shellcheck disable=SC2016 # jq's variables
if merge "$PASEO_CONFIG" "$fresh" jq --slurpfile n "$PASEO_SETTINGS" --slurpfile p "$PLUGINS" --arg old "$precord" '
  . * $n[0]
  | .features.dictation.enabled |= (if . == null then false end)
  | ($old | try fromjson catch {} | if type == "object" then . else {} end) as $old
  | $p[0] as $p
  | (.plugins // {}) as $s
  | ($s | with_entries(select((.value | if type == "object" then .path else null end) as $path | $path == null or $path != $old[.key]))) as $user
  | ($p | with_entries(select(.key as $k | $user | has($k) | not)
      | .value.enabled = ([$s[.key] | objects | select(has("enabled")) | .enabled] + [.value.enabled])[0])) as $ours
  | if has("plugins") or $ours != {} then .plugins = $user + $ours else . end
  | if $p != {} and .pluginsEnabled == null then .pluginsEnabled = true else . end'; then
  if ours=$(jq --slurpfile p "$PLUGINS" '(.plugins // {}) | with_entries(select(.value | type == "object") | select(.value.path == $p[0][.key].path)) | map_values(.path)' "$PASEO_CONFIG"); then
    printf '%s\n' "$ours" | replace "$PLUGIN_RECORD"
  fi
fi

if [[ -n ${CLAUDE_JSON:-} ]]; then
  mkdir -p "${MCP_RECORD%/*}"
  record='{}'
  [[ ! -s $MCP_RECORD ]] || record=$(<"$MCP_RECORD")
  # shellcheck disable=SC2016 # jq's variables
  if merge "$CLAUDE_JSON" '{}' jq --slurpfile m "$MCP_SERVERS" --arg old "$record" '
    ($old | try fromjson catch {} | if type == "object" then . else {} end) as $old
    | (.mcpServers // {}) as $s
    | ($s | with_entries(select(.value != $old[.key]))) as $user
    | .mcpServers = $user + ($m[0] | with_entries(select(.key as $k | $user | has($k) | not)))'; then
    if ours=$(jq --slurpfile m "$MCP_SERVERS" '.mcpServers | with_entries(select(.value == $m[0][.key]))' "$CLAUDE_JSON"); then
      printf '%s\n' "$ours" | replace "$MCP_RECORD"
    fi
  fi
fi

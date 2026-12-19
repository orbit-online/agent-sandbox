# shellcheck shell=bash
# The app keeps Claude Code off PATH, one directory per version
shopt -s nullglob
exes=("$HOME"/.config/Claude/claude-code/*/*/claude)
((${#exes[@]})) || { echo "claude: No Claude Code under ~/.config/Claude/claude-code; the app downloads it" >&2; exit 1; }
exe=$(printf '%s\n' "${exes[@]}" | sort -V | tail -n1)
exec "$exe" "$@"

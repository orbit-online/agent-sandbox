# shellcheck shell=bash
# The sandbox writes the directories, so it can plant links there and swap them while it runs. In this view a link
# resolves to files of the sandbox or to nothing, never to those of the host. Checking for links in bash would race
# the running sandbox.
# $@: the directories, `--`, then the arguments of $COMMAND
: "${BWRAP:?}" "${CLOSURE:?}" "${COMMAND:?}"
args=()
while read -r p; do args+=(--ro-bind "$p" "$p"); done <"$CLOSURE"
while [[ ${1:?} != -- ]]; do
  args+=(--bind "$1" "$1")
  shift
done
shift
# /proc for nix, which reads /proc/self/exe; its pid namespace holds only this
exec "$BWRAP" --unshare-all --die-with-parent --new-session --clearenv --setenv HOME /tmp --setenv PATH /var/empty \
  --proc /proc --dev /dev --tmpfs /tmp "${args[@]}" -- "$COMMAND" "$@"

# shellcheck shell=bash
# The app must start at $APP_PID, the pid in the name of its tray item. Nothing may fork before it, and nothing may
# keep CAP_CHECKPOINT_RESTORE past the exec (L4, L11). bash -p reads no BASH_ENV, which could fork ahead of the app.
# A re-entry has no capability: the write fails and the app starts as is.
: "${APP_PID:?}" "${SETPRIV:?}" "${RUN:?}"
# ChildCheck (models/launch-attach.als, L12): / is read-only only once subid-broker has attached the mounts of the
# launcher, its last step. bwrap releases this child on EOF as on the answer, so after a crash of its helper or of the
# host it gets here without them
roots=()
while read -r _ _ _ _ point opts _; do
  [[ $point != / ]] || roots+=("$opts")
done </proc/self/mountinfo
if [[ ${#roots[@]} != 1 || ,${roots[0]}, != *,ro,* ]]; then
  echo "app-pid.sh: / isn't read-only: the launcher's mounts weren't attached" >&2
  exit 1
fi
drop=("$SETPRIV" --inh-caps=-all --ambient-caps=-all --)
echo $((APP_PID - 1)) 2>/dev/null >/proc/sys/kernel/ns_last_pid || exec "${drop[@]}" "$@"
exec "${drop[@]}" "$BASH" -p "$RUN" "$@"

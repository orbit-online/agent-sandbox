# shellcheck shell=bash
# The app must start at $APP_PID, the pid in the name of its tray item. Nothing may fork before it, and nothing may
# keep CAP_CHECKPOINT_RESTORE past the exec (L4, L11). bash -p reads no BASH_ENV, which could fork ahead of the app.
# A re-entry has no capability: the write fails and the app starts as is.
: "${APP_PID:?}" "${SETPRIV:?}" "${RUN:?}"
drop=("$SETPRIV" --inh-caps=-all --ambient-caps=-all --)
echo $((APP_PID - 1)) 2>/dev/null >/proc/sys/kernel/ns_last_pid || exec "${drop[@]}" "$@"
exec "${drop[@]}" "$BASH" -p "$RUN" "$@"

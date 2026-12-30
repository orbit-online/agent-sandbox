# shellcheck shell=bash
# The app is the first fork of this shell, so it gets the pid app-pid.sh set. systemd --user and the follower come
# after it, so neither they nor what the manager starts at once (timers catching up, units in the home) can take that
# pid (L11). Builtins only until the app forks
: "${APP:?}" "${IDENT:?}" "${SYSTEMD:?}" "${USER_UNITS:?}" "${SYSTEMD_RUN:?}" "${SYSTEMD_CAT:?}" "${JOURNALCTL:?}"
: "${ENV:?}" "${SETSID:?}" "${SLEEP:?}" "${TIMEOUT:?}" "${XDG_RUNTIME_DIR:?}"
# Without capabilities, or not at all: everything from here on is the sandbox's (L4)
while read -r key value; do
  case $key in
  CapInh: | CapPrm: | CapEff: | CapAmb:)
    [[ $value =~ ^0+$ ]] || { echo "$APP: app-run.sh started with capabilities ($key $value)" >&2; exit 1; }
    ;;
  esac
done </proc/self/status
# The coprocess is not a process group leader, so setsid can exec without changing the PID.
# Wait for the follower's cursor before starting the app. Otherwise an old ready line could count or the new one
# could be missed (models/launch-ready.als, L18).
# Clear INVOCATION_ID and JOURNAL_STREAM from systemd-run and systemd-cat. GLib uses JOURNAL_STREAM to decide
# whether to log directly to the journal.
# Disable default dependencies so only the host sends SIGTERM on shutdown. After=sockets.target waits for the
# journal socket. Delegate= and TasksMax= let the app manage its cgroup without a task limit.
exec {in}<&0 {out}>&1
coproc gate {
  read -r _ || exit 1
  exec "$SYSTEMD_RUN" --user --scope --quiet --expand-environment=no --unit="$APP" -p DefaultDependencies=no \
    -p After=sockets.target -p Delegate=yes -p TasksMax=infinity -- "$SYSTEMD_CAT" -t "$IDENT" -- \
    "$ENV" -u INVOCATION_ID -u JOURNAL_STREAM "$SETSID" "$@" <&"$in" >&"$out" {in}<&- {out}>&-
}
app=$!
exec {go}>&"${gate[1]}"- {drop}<&"${gate[0]}"- {in}<&- {out}>&-
exec {drop}<&-
# The launcher refuses to start without nsdelegate, so user/ is writable. No bus for the manager, which talks on
# $XDG_RUNTIME_DIR/systemd/private; its units get the session bus
cg=/sys/fs/cgroup/user
mkdir "$cg" && mkdir -p /run/systemd/system /run/systemd/user.conf.d || exit
printf '[Manager]\nDefaultEnvironment=DBUS_SESSION_BUS_ADDRESS=%s\n' "${DBUS_SESSION_BUS_ADDRESS:-}" \
  >/run/systemd/user.conf.d/bus.conf
(
  echo "$BASHPID" >"$cg/cgroup.procs" || exit
  unset DBUS_SESSION_BUS_ADDRESS
  SYSTEMD_UNIT_PATH=$USER_UNITS: SYSTEMD_LOG_TARGET=journal exec "$SYSTEMD" --user
) &
# The follower watches /run/log/journal for the folder the journald inside makes there, and journalctl writes the
# cursor of the last entry of the journal, or nothing when it is empty
cursor=/run/$APP-app.cursor
mkdir -p /run/log/journal && "$JOURNALCTL" -q -n 0 --cursor-file="$cursor" || exit
"$JOURNALCTL" -q -f --lines=all -o cat --cursor-file="$cursor" -t "$IDENT" </dev/null &
follower=$!
# systemd-run needs the private socket of the manager
for _ in {1..500}; do
  [[ -S $XDG_RUNTIME_DIR/systemd/private ]] && break
  "$SLEEP" 0.01
done
echo >&"$go"
exec {go}>&-
status=0
wait "$app" || status=$?
# Drain the journal before this shell exits and tears down the PID namespace. The follower saves its cursor on
# exit. Only the inner journald handles --sync. The host receives a stream.
# Bound each wait because the sandbox can stop journald or the follower.
"$TIMEOUT" -s KILL 2 "$JOURNALCTL" --sync 2>/dev/null || :
kill "$follower" 2>/dev/null || :
("$SLEEP" 2; kill -KILL "$follower" 2>/dev/null) &
wait "$follower" || :
"$TIMEOUT" -s KILL 2 "$JOURNALCTL" -q -o cat --cursor-file="$cursor" -t "$IDENT" </dev/null || :
exit "$status"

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
# A coprocess is a background job, which leads no process group, so setsid doesn't fork again: each exec keeps the
# pid. It waits for a line on its stdin, sent once the follower has its cursor, so no line of an earlier run counts and
# no line of the app is missed (models/launch-ready.als, L18). systemd-run and systemd-cat add INVOCATION_ID and
# JOURNAL_STREAM, which the app never had: GLib logs to the journal itself with the latter. Without
# DefaultDependencies= the manager leaves the scope alone as it stops, so the app gets the one SIGTERM of the stop by
# the host; After=sockets.target holds it until the socket of a journald inside listens; Delegate= and TasksMax= leave
# the cgroup to the app, unbounded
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
# The last of the output of the app, before the pid ns ends with this shell: the follower writes the cursor of what it
# showed as it ends. Only the journald inside answers --sync; the one of the host takes a stream at once. A process of
# the sandbox can stop journald or the follower, so each step has a bound, and the sandbox ends with the app
"$TIMEOUT" -s KILL 2 "$JOURNALCTL" --sync 2>/dev/null || :
kill "$follower" 2>/dev/null || :
("$SLEEP" 2; kill -KILL "$follower" 2>/dev/null) &
wait "$follower" || :
"$TIMEOUT" -s KILL 2 "$JOURNALCTL" -q -o cat --cursor-file="$cursor" -t "$IDENT" </dev/null || :
exit "$status"

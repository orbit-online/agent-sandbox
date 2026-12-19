# shellcheck shell=bash
# The app is the first fork of this shell, so it gets the pid app-pid.sh set. systemd --user comes after it, so neither
# the manager nor what it starts at once (timers catching up, units in the home) can take that pid (L11). Builtins only
# until the app forks
: "${APP:?}" "${SETSID:?}" "${SYSTEMD:?}" "${USER_UNITS:?}"
# Without capabilities, or not at all: everything from here on is the sandbox's (L4)
while read -r key value; do
  case $key in
  CapInh: | CapPrm: | CapEff: | CapAmb:)
    [[ $value =~ ^0+$ ]] || { echo "$APP: app-run.sh started with capabilities ($key $value)" >&2; exit 1; }
    ;;
  esac
done </proc/self/status
# A background job leads no process group, so setsid doesn't fork again: the pid of the job is the pid of the app
"$SETSID" "$@" &
app=$!
# user/ is writable only when the host mounts cgroup2 with nsdelegate. No bus for the manager, which talks on
# $XDG_RUNTIME_DIR/systemd/private; its units get the session bus
cg=/sys/fs/cgroup/user
if mkdir "$cg" 2>/dev/null && mkdir -p /run/systemd/system /run/systemd/user.conf.d; then
  printf '[Manager]\nDefaultEnvironment=DBUS_SESSION_BUS_ADDRESS=%s\n' "${DBUS_SESSION_BUS_ADDRESS:-}" \
    >/run/systemd/user.conf.d/bus.conf
  (
    echo "$BASHPID" >"$cg/cgroup.procs" || exit
    unset DBUS_SESSION_BUS_ADDRESS
    SYSTEMD_UNIT_PATH=$USER_UNITS: SYSTEMD_LOG_TARGET=journal exec "$SYSTEMD" --user
  ) &
else
  echo "$APP: No systemd --user: the sandbox's cgroup is read-only" >&2
fi
wait "$app"

# shellcheck shell=bash
# No browser in the sandbox; hands links (incl. OAuth sign-in) to the host via the OpenURI portal.
# The D-Bus proxy blocks Introspect, so gdbus can't look up the signature: the options are typed explicitly
status=0
{ err=$(gdbus call --session \
  --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop \
  --method org.freedesktop.portal.OpenURI.OpenURI "" "$1" "@a{sv} {}" 2>&1 >&3); } 3>&1 || status=$?
[[ -z $err ]] || printf '%s\n' "$err" >&2
if [[ $err == *org.freedesktop.DBus.Error.AccessDenied* ]]; then
  echo "xdg-open: the D-Bus proxy of the sandbox refused the OpenURI call to the portal, so nothing opened on the host. The open-uri feature of the launcher allows the call." >&2
fi
exit "$status"

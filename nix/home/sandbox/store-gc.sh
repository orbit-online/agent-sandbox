# shellcheck shell=bash
# Only inside the sandbox: on the host, nix-store --gc would collect the store of the host. Another run holding the
# lock makes it a no-op, where Nix would queue it on gc.lock
: "${APP:?}"
dir=/nix/var/$APP
[[ -L /nix/var/nix/gcroots/$APP ]] ||
  { echo "$APP-store-gc: Only runs inside the $APP sandbox" >&2; exit 1; }
mkdir -p "$dir"
exec {fd}>"$dir/gc.lock"
flock -n "$fd" || exit 0
echo "$(date -Is): nix-store --gc"
nix-store --gc 2>&1 | { grep -v "^deleting '" || true; }
rm -f "$dir/gc-pending"

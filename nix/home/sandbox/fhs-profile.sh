# shellcheck shell=sh
# The /etc/profile of the FHS env prepends /run/wrappers/bin:/usr/bin:/usr/sbin to PATH, and is sourced twice: by the
# init of buildFHSEnv, then by a login shell the app runs. The FHS dirs go behind the PATH of the module, once, so its
# tools win and those only in the FHS env (tar, gzip, xz) stay reachable
fhs_prefix=/run/wrappers/bin:/usr/bin:/usr/sbin:
while case $PATH in "$fhs_prefix"*) true ;; *) false ;; esac; do PATH=${PATH#"$fhs_prefix"}; done
for fhs_dir in /usr/bin /usr/sbin; do
  case :$PATH: in *:$fhs_dir:*) ;; *) PATH=$PATH:$fhs_dir ;; esac
done
unset fhs_prefix fhs_dir
# The profile also points the cc and ld wrappers of nixpkgs at /usr/include and /usr/lib of the FHS env. A compiler on
# the module PATH brings a glibc of its own, and the ld wrapper turns each -L into a runpath entry ahead of that glibc,
# so the binaries load the libc of the env and fail on GLIBC_PRIVATE symbols
unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS

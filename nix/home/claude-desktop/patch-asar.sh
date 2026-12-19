# shellcheck shell=bash
: "${ASAR:?}" "${out:?}" "${DESKTOP_NAME:?}" "${READY:?}" "${RELAUNCH:?}" "${NOTIFY_JS:?}"
asar extract "$ASAR" app
# Electron takes the Wayland app ID and the X11 WM_CLASS of the windows from desktopName alone, so they get the
# taskbar entry of the .desktop file of the launcher
jq --arg d "$DESKTOP_NAME" '.desktopName = $d' app/package.json >package.json
mv package.json app/package.json
main=app/$(jq -er .main app/package.json)
# The app keeps its sign-in only when safeStorage.isEncryptionAvailable(), false under --password-store=basic. The
# fixed v10 key of Chromium makes it true.
sed -i '1s/^"use strict";/&require("electron").safeStorage.setUsePlainTextEncryption(true);/' "$main"
grep -q setUsePlainTextEncryption "$main"
# The ready line as index.js of Paseo writes it
ready="(()=>{let d=!1;const o=process.stdout.write.bind(process.stdout),r=w=>{d||w.isDestroyed()||!w.isVisible()||(d=!0,o($(jq -n --arg r "$READY" '$r')+String.fromCharCode(10)))};require(\"electron\").app.on(\"browser-window-created\",(e,w)=>{w.webContents.once(\"did-finish-load\",()=>r(w));w.on(\"show\",()=>r(w))})})();"
# Its JS holds no # or &, which sed would take as the delimiter or the match
sed -i "1s#^\"use strict\";#&$ready#" "$main"
grep -qF "$ready" "$main"
# app.relaunch (the GPU switch, an update, the GPU crash loop) would start the relaunch helper of Electron inside the
# sandbox, where it ends with the app before it starts the new one. Hooked, it starts nothing, and the quit event,
# which app.exit and app.quit both end in, exits with $RELAUNCH, on which the launcher starts the sandbox again.
relaunch="(()=>{const a=require(\"electron\").app;let f=!1;a.relaunch=()=>(f||(f=!0,a.on(\"quit\",()=>a.exit($RELAUNCH))),!0)})();"
sed -i "1s#^\"use strict\";#&$relaunch#" "$main"
grep -qF "$relaunch" "$main"
# The app picks its white tray icon on GNOME always. Without that case it follows the colour scheme, which the sandbox
# tracks live, so the icon suits a panel that changes with it. An app without the case needs no patch.
gnome='\|\|[A-Za-z0-9_$]+\(\)==="gnome"(\|\|[A-Za-z0-9_$.]+\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png")'
mapfile -t files < <(grep -rlE --include='*.js' "$gnome" app)
if ((${#files[@]} > 0)); then
  ((${#files[@]} == 1)) || { echo "patch-asar: ${#files[@]} files pick the tray icon by GNOME, want 1" >&2; exit 1; }
  sed -i -E "s/$gnome/\1/" "${files[0]}"
  ! grep -qE "$gnome" "${files[0]}" || exit 1
else
  dark='[A-Za-z0-9_$.]+\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png"'
  mapfile -t files < <(grep -rlE --include='*.js' "$dark" app)
  ((${#files[@]} == 1)) || { echo "patch-asar: ${#files[@]} files pick the tray icon by colour scheme, want 1" >&2; exit 1; }
fi
# The native notification backend of the app talks to org.freedesktop.Notifications, which the proxy blocks: there the
# sandbox could replace or close any notification, those of the broker included. With its condition false, the app
# keeps libnotify of Electron, which NOTIFY_FORCE_PORTAL sends through the portal. An app without the backend (its
# telemetry name or its gate) has nothing to patch.
native='([A-Za-z0-9_$]+\([A-Za-z0-9_$]+,!0\)&&await ([A-Za-z0-9_$]+)\.probe\(\)&&\(this\.backend=\2\))'
if grep -rqE --include='*.js' 'telemetryName="freedesktop"|"1358149550"' app; then
  mapfile -t files < <(grep -rlE --include='*.js' "$native" app)
  ((${#files[@]} == 1)) || { echo "patch-asar: ${#files[@]} files pick a notification backend by probe, want 1" >&2; exit 1; }
  found=$(grep -oE "$native" "${files[0]}" | wc -l)
  ((found == 1)) || { echo "patch-asar: $found places pick a notification backend by probe, want 1" >&2; exit 1; }
  sed -i -E "s/$native/!1\&\&\1/" "${files[0]}"
  [[ $(grep -oE "!1&&$native" "${files[0]}" | wc -l) == 1 ]] || exit 1
fi
# The chunk of the session manager, and the export that holds it, which apps from 5.1231 lack
manager='\{claudeCodeSessionManager:[A-Za-z0-9_$]+\}=await Promise\.resolve\(\)\.then\(\(\(\)=>require\("\./([A-Za-z0-9_.-]+\.js)"\)\)\)(\.then\(\(([A-Za-z0-9_$]+)=>\3\.([A-Za-z0-9_$]+)\)\))?'
mapfile -t found < <(grep -rhoE --include='*.js' "$manager" app | sed -E "s#$manager#\1 \4#" | sort -u)
((${#found[@]} == 1)) || { echo "patch-asar: ${#found[@]} ways to the session manager, want 1" >&2; exit 1; }
read -r chunk export <<<"${found[0]}"
mapfile -t files < <(grep -rlE --include='*.js' "$manager" app | xargs -r dirname | sort -u)
((${#files[@]} == 1)) || { echo "patch-asar: the session manager is reached from ${#files[@]} directories, want 1" >&2; exit 1; }
dir=${files[0]}
[[ -f $dir/$chunk ]] || { echo "patch-asar: the session manager's chunk isn't next to its users" >&2; exit 1; }
sed -e "s|@chunk@|$chunk|g" -e "s|@export@|${export:+.$export}|" "$NOTIFY_JS" >"$dir/agent-sandbox-notify.js"
notify="require(\"./$(realpath -m --relative-to="$(dirname "$main")" "$dir/agent-sandbox-notify.js")\");"
sed -i "1s#^\"use strict\";#&$notify#" "$main"
grep -qF "$notify" "$main"
asar pack app app.asar --unpack '{*.node,github-mcp-server}'
# Bound at the original path, the patched asar reads the original app.asar.unpacked, so the lists must match
diff <(cd "$ASAR.unpacked" && find . -type f | sort) <(cd app.asar.unpacked && find . -type f | sort)
cp app.asar "$out"

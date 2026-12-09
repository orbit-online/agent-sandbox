# shellcheck shell=bash
# Renders the environment doc from the memo stores, which are its source: from the core's store ($CORE_SRC) and the
# app's ($APP_SRC), with `<app>` and `<appId>` filled in ($APP, $APP_ID), writes $out/environment.md (every memo) and
# $out/environment.memo (the app's store). The order: the start memos of the app, then of the core, then the core's
# other memos, then the app's. A memo's `@heading` annotation starts its section; a memo without one continues the
# section before it
: "${CORE_SRC:?}" "${APP_SRC:?}" "${APP:?}" "${APP_ID:?}" "${out:?}"

mkdir -p "$out"
cp "$APP_SRC" "$out/environment.memo"

awk -v out="$out" -v app="$APP" -v appid="$APP_ID" '
  function fill(s) {
    gsub(/<appId>/, appid, s)
    gsub(/<app>/, app, s)
    return s
  }
  # The memo read so far, into the group it belongs to
  function flush() {
    if (slug == "") return
    g = (start ? 0 : 2) + (fromapp ? 0 : 1)
    if (g == 1) g = 0.5
    n[g]++
    heading[g, n[g]] = head
    body[g, n[g]] = fill(instr)
    slug = ""
  }
  FNR == 1 { flush(); sec = "" }
  /^-- [^ ]+\/[^ ]+ --$/ {
    name = substr($0, 4, length($0) - 6)
    split(name, parts, "/")
    if (parts[1] != slug) flush()
    if (parts[1] == "store") { sec = ""; next }
    if (slug == "") { slug = parts[1]; fromapp = FILENAME == ARGV[1]; start = 0; head = ""; instr = "" }
    sec = parts[2]
    next
  }
  heredoc != "" { if ($0 == heredoc) heredoc = ""; next }
  sec == "pragmas" && /^filter=/ {
    if (/(=| )session\.phase=start( |$)/) start = 1
    next
  }
  sec == "annotations" {
    if (match($0, /=<<[A-Za-z0-9_]+$/)) heredoc = substr($0, RSTART + 3)
    else if (/^@heading=/) head = substr($0, 10)
    next
  }
  sec == "instructions" { instr = instr $0 "\n" }
  END {
    flush()
    # The app start memos first, then the core start memos, the core rest, the app rest
    split("0 0.5 3 2", order, " ")
    for (o = 1; o <= 4; o++) {
      g = order[o]
      for (i = 1; i <= n[g]; i++) {
        b = body[g, i]
        sub(/\n+$/, "\n", b)
        h = heading[g, i]
        if (h != "" && h != last) { full = full (full == "" ? "" : "\n") h "\n\n"; last = h }
        else full = full (full == "" ? "" : "\n")
        full = full b
      }
    }
    printf "%s", full > (out "/environment.md")
  }
' "$APP_SRC" "$CORE_SRC"

# shellcheck shell=bash
# The `@heading` annotation of a memo starts its section; a memo without one continues the section before it
: "${CORE_SRC:?}" "${APP_SRC:?}" "${APP:?}" "${APP_ID:?}" "${out:?}"

mkdir -p "$out"
cp "$APP_SRC" "$out/environment.memo"

awk -v out="$out" -v app="$APP" -v appid="$APP_ID" '
  BEGIN {
    nfact = split(ENVIRON["CAPABILITIES"], facts, " ")
    for (i = 1; i <= nfact; i++) enabled[facts[i]] = 1
  }
  function fill(s) {
    gsub(/<appId>/, appid, s)
    gsub(/<app>/, app, s)
    return s
  }
  function flush() {
    if (slug == "") return
    if (filtered && !selected) { slug = ""; return }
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
    if (slug == "") { slug = parts[1]; fromapp = FILENAME == ARGV[1]; filtered = selected = start = 0; head = ""; instr = "" }
    sec = parts[2]
    next
  }
  heredoc != "" { if ($0 == heredoc) heredoc = ""; next }
  sec == "pragmas" && /^filter=/ {
    filtered = 1
    matches = 1
    for (i = 1; i <= NF; i++) {
      term = $i
      sub(/^filter=/, "", term)
      if (term ~ /^capability[.]/ && !(term in enabled)) matches = 0
    }
    if (matches) selected = 1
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
    # The start memos of the app first, then those of the core, the rest of the core, the rest of the app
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

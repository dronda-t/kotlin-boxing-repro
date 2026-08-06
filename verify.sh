#!/usr/bin/env bash
# Compiles the reproducer with one or more Kotlin releases and reports whether the
# JVM IR backend emitted a redundant Character box and a Ref$IntRef.
#
#   ./verify.sh                        # table, default sweep across the regression range
#   ./verify.sh 1.6.10 1.6.20          # table, just the versions bracketing the regression
#   ./verify.sh --show 2.4.10          # full disassembly of good() and bad()
#   ./verify.sh --diff 2.4.10          # diff good() against bad(), offsets normalized
#   ./verify.sh --diff 1.6.10 1.6.20   # diff works across several versions too
#
# Requires: bash, curl, unzip, and a JDK on PATH (needs `javap`, not just `java`).

set -euo pipefail

DEFAULT_VERSIONS=(1.5.32 1.6.0 1.6.10 1.6.20 1.6.21 1.9.24 2.0.21 2.2.20 2.4.10)
LATEST=2.4.10

MODE=table
ARGS=()
for a in "$@"; do
  case "$a" in
    --show|-s) MODE=show ;;
    --diff|-d) MODE=diff ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $a (try --help)" >&2; exit 1 ;;
    *)  ARGS+=("$a") ;;
  esac
done

if [ "${#ARGS[@]}" -gt 0 ]; then
  VERSIONS=("${ARGS[@]}")
elif [ "$MODE" = table ]; then
  VERSIONS=("${DEFAULT_VERSIONS[@]}")
else
  VERSIONS=("$LATEST")   # --show/--diff default to one version, not the whole sweep
fi

CACHE="${KOTLIN_CACHE:-$PWD/.kotlinc}"
WORK="$PWD/.build"
SRC="$PWD/src/Repro.kt"

command -v javap >/dev/null || { echo "error: javap not found — install a full JDK, not just a JRE" >&2; exit 1; }
command -v curl  >/dev/null || { echo "error: curl not found" >&2; exit 1; }
command -v unzip >/dev/null || { echo "error: unzip not found" >&2; exit 1; }
[ -f "$SRC" ] || { echo "error: $SRC not found — run this from the repo root" >&2; exit 1; }

mkdir -p "$CACHE" "$WORK"

fetch() {
  local v="$1" dir="$CACHE/$v"
  if [ ! -x "$dir/kotlinc/bin/kotlinc" ]; then
    local url="https://github.com/JetBrains/kotlin/releases/download/v$v/kotlin-compiler-$v.zip"
    echo "  downloading kotlin $v ..." >&2
    mkdir -p "$dir"
    if ! curl -fsSL --max-time 600 -o "$dir/c.zip" "$url"; then
      echo "  error: could not download $v (does the tag exist?)" >&2
      rm -rf "$dir"; return 1
    fi
    unzip -q "$dir/c.zip" -d "$dir" && rm -f "$dir/c.zip"
  fi
  echo "$dir/kotlinc/bin/kotlinc"
}

# Compiles one version, leaving the disassembly at $WORK/$v.javap
build() {
  local v="$1" kc="$2" out="$WORK/$1"
  rm -rf "$out"
  if ! "$kc" "$SRC" -d "$out" >"$WORK/$v.log" 2>&1 && grep -qi '^error' "$WORK/$v.log"; then
    return 1
  fi
  javap -c -p -cp "$out" ReproKt > "$WORK/$v.javap" 2>&1
}

# extract <javap-file> <method>  -> the instruction lines of that method
extract() {
  awk -v want="$2" '
    /^  [a-zA-Z].*\(.*\);/ {
      line = $0; sub(/\(.*/, "", line)
      n = split(line, p, " "); cur = p[n]
      inm = (cur == want); next
    }
    inm && /^ *[0-9]+:/ { print }
  ' "$1"
}

# Strips everything that shifts when instructions are inserted — bytecode offsets,
# constant-pool indices, local variable slots and branch targets — while keeping the
# resolved method names, so the diff shows only the instructions that actually differ.
normalize() {
  sed -E '
    s/^ *[0-9]+: //
    s/#[0-9]+[[:space:]]*//g
    s/\b([ailfd])(load|store)_[0-9]+/\1\2 N/g
    s/\b([ailfd])(load|store)[[:space:]]+[0-9]+/\1\2 N/g
    s/\b(goto|goto_w|jsr|if[a-z_]+)[[:space:]]+[0-9]+/\1 L/g
    s/[[:space:]]+$//
    s/[[:space:]]+/ /g
  '
}

counts() {
  awk '
    /^  [a-zA-Z].*\(.*\);/ {
      line = $0; sub(/\(.*/, "", line)
      n = split(line, p, " "); cur = p[n]; next
    }
    /Character\.valueOf/ { box[cur]++ }
    /new .*Ref.IntRef/   { ref[cur]++ }
    END { printf "%d %d %d %d", box["good"]+0, ref["good"]+0, box["bad"]+0, ref["bad"]+0 }
  ' "$1"
}

# Pre-fetch first so downloads don't interleave with output.
declare -a READY=()
for v in "${VERSIONS[@]}"; do
  if kc="$(fetch "$v")"; then READY+=("$v|$kc"); else echo "  skipping $v" >&2; fi
done

status=0

case "$MODE" in

table)
  printf '\n%-10s  %-20s  %-20s  %s\n' "VERSION" "good()" "bad()" "RESULT"
  printf -- '-------------------------------------------------------------------\n'
  for entry in "${READY[@]}"; do
    v="${entry%%|*}"; kc="${entry#*|}"
    if ! build "$v" "$kc"; then
      printf '%-10s  %s\n' "$v" "SKIPPED (compile failed — see $WORK/$v.log)"; continue
    fi
    read -r gb gr bb br <<<"$(counts "$WORK/$v.javap")"
    if [ "$bb" -gt 0 ]; then verdict="BOXES"; status=1; else verdict="clean"; fi
    printf '%-10s  box=%d intref=%d%-8s  box=%d intref=%d%-8s  %s\n' \
      "$v" "$gb" "$gr" "" "$bb" "$br" "" "$verdict"
  done
  printf -- '-------------------------------------------------------------------\n'
  echo "Full javap output per version: $WORK/<version>.javap"
  echo "Inspect it with: $0 --show <version>   or   $0 --diff <version>"
  [ "$status" -eq 1 ] && { echo; echo "bad() allocates where good() does not. Expected: both columns clean."; }
  ;;

show)
  for entry in "${READY[@]}"; do
    v="${entry%%|*}"; kc="${entry#*|}"
    if ! build "$v" "$kc"; then echo "kotlin $v: compile failed, see $WORK/$v.log"; continue; fi
    for m in good bad; do
      echo
      echo "=============================================================="
      echo " kotlin $v — $m(java.lang.String)"
      echo "=============================================================="
      extract "$WORK/$v.javap" "$m" | sed -E \
        -e 's/(.*Character\.valueOf.*)/\1     <<< BOX/' \
        -e 's/(.*Character\.charValue.*)/\1     <<< UNBOX/' \
        -e 's/(.*new .*Ref.IntRef.*)/\1     <<< HEAP CELL/'
    done
    echo
  done
  ;;

diff)
  for entry in "${READY[@]}"; do
    v="${entry%%|*}"; kc="${entry#*|}"
    if ! build "$v" "$kc"; then echo "kotlin $v: compile failed, see $WORK/$v.log"; continue; fi
    extract "$WORK/$v.javap" good | normalize > "$WORK/$v.good.norm"
    extract "$WORK/$v.javap" bad  | normalize > "$WORK/$v.bad.norm"
    echo
    echo "=============================================================="
    echo " kotlin $v — good() vs bad(), offsets and pool indices stripped"
    echo "   '<' only in good()   '>' only in bad()   (slots/targets normalized)"
    echo "=============================================================="
    if diff "$WORK/$v.good.norm" "$WORK/$v.bad.norm"; then
      echo "(identical — this version is clean)"
    else
      status=1
    fi
    echo
  done
  ;;
esac

exit 0

#!/usr/bin/env bash
# Harness for patch 0013 (FIREDOWN-STORAGE-STORM): the decision which `storage`
# events a suspended window holds. No Gecko build: a C++17 compiler + python3.
#
#   firedown/tests/storagestorm/run.sh [<gecko-src-root>]
#
# With a tree (or $GECKO_SRC, ./gecko, .docker-build/gecko) the applier also
# runs on a copy of its two files, twice, so moved anchors show here. Planted
# bugs must each fail the checks.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
PATCHES="$REPO/firedown/patches"
MARKER="FIREDOWN-STORAGE-STORM"
CXX="${CXX:-$(command -v clang++ || command -v g++)}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SANITIZE=(-fsanitize=address,undefined)
if ! echo 'int main(){}' | "$CXX" "${SANITIZE[@]}" -x c++ - -o "$WORK/probe" 2>/dev/null; then
  echo "[note] $CXX has no sanitizer runtime here: running without it"
  SANITIZE=()
fi

try() {   # $1 = the header; status = the harness's
  mkdir -p "$WORK/inc"
  cp "$1" "$WORK/inc/FiredownStorageHold.h"
  "$CXX" -std=c++17 -O1 -g -Wall -Wextra -Werror "${SANITIZE[@]}" \
    -I"$WORK/inc" -I"$HERE/stub" "$HERE/harness.cpp" -o "$WORK/harness"
  "$WORK/harness"
}

try "$PATCHES/0013-FiredownStorageHold.h"
echo "[ok] checks passed"

caught=0
plant() {   # $1 = name, $2 = text, $3 = replacement
  python3 - "$PATCHES/0013-FiredownStorageHold.h" "$WORK/planted.h" "$2" "$3" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
if src.count(sys.argv[3]) != 1:
    sys.exit("plant text found %d times: %s" % (src.count(sys.argv[3]), sys.argv[3]))
open(sys.argv[2], "w", encoding="utf-8").write(src.replace(sys.argv[3], sys.argv[4]))
PY
  if try "$WORK/planted.h" > "$WORK/out" 2>&1; then
    echo "MISSED planted bug: $1" >&2; exit 1
  fi
  if ! grep -q "^FAIL" "$WORK/out"; then
    echo "planted bug did not reach the checks: $1" >&2; tail -5 "$WORK/out" >&2; exit 1
  fi
  caught=$((caught + 1))
}
plant "never holds"        "if (!mStorm && mCount > kBurst)"    "if (false)"
plant "off by one"         "if (!mStorm && mCount > kBurst)"    "if (!mStorm && mCount >= kBurst)"
plant "never a new second" ">= kWindowSeconds"                  ">= 1e9"
plant "never calm"         "mStorm = !calm;"                    ""
plant "calm at once"       "bool calm = (aNow - mLast).ToSeconds() >= kCalmSeconds;"  "bool calm = true;"
plant "beat keeps it held" "calm = mCount <= kBurst;"           ""
plant "calm in a storm"    "calm = mCount <= kBurst;"           "calm = true;"
plant "no new allowance"   "mSince = mozilla::TimeStamp();"     "mSince = aNow; mCount = kBurst;"
plant "held ones overtaken" "mHeld.IsEmpty() ? Verdict::Deliver : Verdict::DeliverHeldFirst"  "Verdict::Deliver"
plant "repeats kept"       "if (mHeld[i].Same(aChange))"        "if (false && mHeld[i].Same(aChange))"
plant "null is empty"      "aOne.IsVoid() == aTwo.IsVoid() &&"  ""
plant "old value ignored"  "Same(mOldValue, aOther.mOldValue)"  "true"
plant "no count bound"     "mHeld.Length() > kMaxHeld ||"       ""
plant "no size bound"      "|| mChars > kMaxChars"              ""
plant "huge one dropped"   "mHeld.Length() > 1 &&"              "mHeld.Length() > 0 &&"
plant "size never freed"   "mChars -= mHeld[aIndex].Chars();"   ""
echo "[ok] $caught planted bugs caught"

TREE="${1:-}"
if [ -z "$TREE" ]; then
  for root in "${GECKO_SRC:-}" "$REPO/gecko" "$REPO/.docker-build/gecko"; do
    if [ -n "$root" ] && [ -f "$root/dom/base/nsGlobalWindowInner.cpp" ]; then TREE="$root"; break; fi
  done
fi
if [ -z "$TREE" ]; then
  echo "[note] no Gecko tree: the applier's anchors were not checked"
elif grep -q "$MARKER" "$TREE/dom/base/nsGlobalWindowInner.cpp"; then
  echo "[note] $TREE is already patched: the applier's anchors were not checked"
else
  mkdir -p "$WORK/tree/dom/base"
  cp "$TREE"/dom/base/nsGlobalWindowInner.{cpp,h} "$WORK/tree/dom/base/"
  bash "$PATCHES/0013-storage-event-storm.sh" "$WORK/tree"
  bash "$PATCHES/0013-storage-event-storm.sh" "$WORK/tree" | grep -q '^\[skip\]'
  echo "[ok] the applier's anchors match $TREE, and a rerun skips"
fi

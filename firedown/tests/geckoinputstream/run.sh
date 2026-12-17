#!/usr/bin/env bash
# Harness for patch 0012 (FIREDOWN-GIS-WAKE): GeckoInputStream's blocked read()
# must be released by close() and by an interrupt; nothing else changes.
#
#   firedown/tests/geckoinputstream/run.sh [<gecko-src-root> | <GeckoInputStream.java>]
#
# Needs only a JDK (javac/java) and python3 — no Gecko build. The STOCK class
# comes from, in order: the argument; $GECKO_SRC / ./gecko / .docker-build/gecko
# (a fetched, possibly already-patched tree: the stock copy is not recoverable
# from a patched file, so such a tree is refused); or the sources jar of the
# published GeckoView in ~/.m2 for config/build.env's GECKOVIEW_VERSION.
#
# Two runs:
#   1. 0012 applied to a stand-in tree holding the stock class → every check
#      must pass (also confirms the applier's anchors match this version);
#   2. the stock class with "stock" → every WAKE check must FAIL and the rest
#      pass, so the harness cannot silently lose its teeth on a bump.
# A rerun of the applier must print [skip].
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
APPLIER="$REPO/firedown/patches/0012-geckoinputstream-wake-reader.sh"
REL="mobile/android/geckoview/src/main/java/org/mozilla/geckoview/GeckoInputStream.java"
MARKER="FIREDOWN-GIS-WAKE"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STOCK="$WORK/stock/GeckoInputStream.java"
mkdir -p "$WORK/stock"

take_file() {   # $1 = a GeckoInputStream.java
  if grep -q "$MARKER" "$1"; then
    echo "ERROR: $1 is already patched (contains $MARKER); give a stock copy." >&2
    exit 1
  fi
  cp "$1" "$STOCK"
  echo "stock class: $1"
}

if [ $# -ge 1 ]; then
  if [ -f "$1" ]; then take_file "$1"
  elif [ -f "$1/$REL" ]; then take_file "$1/$REL"
  else echo "ERROR: $1 is neither GeckoInputStream.java nor a Gecko tree." >&2; exit 1
  fi
else
  # shellcheck disable=SC1091
  ( cd "$REPO" && . config/build.env && echo "$GECKOVIEW_VERSION" ) > "$WORK/version"
  VERSION="$(cat "$WORK/version")"
  found=""
  for root in "${GECKO_SRC:-}" "$REPO/gecko" "$REPO/.docker-build/gecko"; do
    if [ -n "$root" ] && [ -f "$root/$REL" ] && ! grep -q "$MARKER" "$root/$REL"; then
      take_file "$root/$REL"; found=1; break
    fi
  done
  if [ -z "$found" ]; then
    JAR="$(ls "$HOME"/.m2/repository/org/mozilla/geckoview/*/"$VERSION"/*-"$VERSION"-sources.jar 2>/dev/null | head -1 || true)"
    if [ -z "$JAR" ]; then
      echo "ERROR: no stock GeckoInputStream.java: no unpatched Gecko tree and no sources jar for $VERSION in ~/.m2." >&2
      echo "       Pass a Gecko tree or a GeckoInputStream.java as the argument." >&2
      exit 1
    fi
    python3 - "$JAR" "$STOCK" <<'PY'
import sys, zipfile
jar, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(jar) as z:
    open(out, "wb").write(z.read("org/mozilla/geckoview/GeckoInputStream.java"))
PY
    echo "stock class: $JAR (GeckoView $VERSION)"
  fi
fi

# ── 1. the applier on a stand-in tree, then the patched class ──────────────────
TREE="$WORK/tree"
mkdir -p "$TREE/$(dirname "$REL")"
cp "$STOCK" "$TREE/$REL"
bash "$APPLIER" "$TREE"
if ! bash "$APPLIER" "$TREE" | grep -q '^\[skip\]'; then
  echo "ERROR: a second run of the applier did not report [skip]." >&2
  exit 1
fi

run() {   # $1 = class source, $2 = label, $3 = harness argument
  local out="$WORK/classes-$2" src="$WORK/src-$2/org/mozilla/geckoview"
  mkdir -p "$out" "$src"
  cp "$1" "$src/GeckoInputStream.java"
  javac -nowarn -d "$out" \
    $(find "$HERE/stub" -name '*.java') "$src/GeckoInputStream.java" \
    "$HERE/src/org/mozilla/geckoview/GeckoInputStreamHarness.java"
  java -cp "$out" org.mozilla.geckoview.GeckoInputStreamHarness $3
}

echo
run "$TREE/$REL" patched ""
echo
run "$STOCK" stock stock
echo
echo "== 0012 harness: OK (patched passes; stock fails exactly the WAKE checks)"

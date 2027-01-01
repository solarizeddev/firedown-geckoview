#!/usr/bin/env bash
# 0014 — The page's bottom safe area stops counting what the toolbar covers.
#
# WHY: Mozilla bug 2057232 (open; regressed by 1994149, Firefox 150). Gecko
# works out env(safe-area-inset-*) from the system bar insets and the window
# rectangle, and GeckoView reports the rectangle without the dynamic toolbar.
# While a top bar is on screen the app shifts the view down by it, so the
# view's lower edge lies behind our bottom bar and the navigation bar, and the
# page is told to keep clear of a strip it never shows. The insets are the
# window's ROOT insets, so an app that consumes them in its layout is not heard.
# Measured on a Galaxy A53 (3-button navigation): bottom 47.25px with the bars
# up, 0 once they had scrolled away. Seen as an empty strip under the tab bars
# of Instagram and m.youtube.com.
#
# FIX: report no bottom inset while any part of the dynamic toolbar is on screen
# (max height + clipping, which is 0 or negative). Without one (fullscreen, or
# the bars scrolled away) the value is the stock one. That is right where the
# app ends the view above the navigation bar once the toolbar is gone, as
# Firedown does; it is not a general fix.
#
# DROP IT when Mozilla's own lands (D319388 counts the toolbar height in layout,
# D319389 refreshes the window position): with both, nothing is left to hide.
# If only D319389 lands, test again first: the position would then refresh on
# its own, a stock inset from hidden bars could meet a shifted view, and the
# strip could come back while this patch still applies.
#
# Idempotent and marker-gated. Fails loudly when an anchor moved: then re-read
# how GeckoView reports safe-area insets before touching this.
set -euo pipefail

SRC="${1:?usage: 0014-safe-area-under-toolbar.sh <gecko-src-root>}"
F="$SRC/mobile/android/geckoview/src/main/java/org/mozilla/geckoview/GeckoView.java"
MARKER="FIREDOWN-SAFE-AREA"

if [ ! -f "$F" ]; then
  echo "ERROR(0014): $F not found — source layout changed for this version." >&2
  exit 1
fi
if grep -q "$MARKER" "$F"; then
  echo "[skip] 0014 safe area already patched"
  exit 0
fi

python3 - "$F" "$MARKER" <<'PY'
import sys
path, marker = sys.argv[1], sys.argv[2]
s = open(path, encoding='utf-8').read()

def swap(old, new):
    global s
    if s.count(old) != 1:
        sys.exit(f"ERROR(0014): expected one match, got {s.count(old)}: {old[:70]!r}")
    s = s.replace(old, new)

swap("mDisplay.safeAreaInsetsChanged(insets.top, insets.right, insets.bottom, insets.left);",
     "mDisplay.safeAreaInsetsChanged(\n"
     "              insets.top, insets.right, bottomInset(insets.bottom), insets.left);")
swap("                cutout.getSafeInsetBottom(),\n",
     "                bottomInset(cutout.getSafeInsetBottom()),\n")
swap("    @Override // OnApplyWindowInsetsListener\n",
     f"    // {marker}: no bottom inset while the dynamic toolbar is on screen (bug 2057232).\n"
     "    private int bottomInset(final int bottom) {\n"
     "      return mDynamicToolbarMaxHeight + mClippingHeight > 0 ? 0 : bottom;\n"
     "    }\n\n"
     "    @Override // OnApplyWindowInsetsListener\n")
open(path, 'w', encoding='utf-8').write(s)
PY
echo "[ok]   0014 no bottom safe area while the dynamic toolbar is on screen"

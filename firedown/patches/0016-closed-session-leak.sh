#!/usr/bin/env bash
# 0016 — A closed GeckoSession is let go.
#
# WHY: every GeckoSession an app closes stays in memory for the life of the
# process (found in a heap dump: 80 tabs opened and closed, 80 GeckoSessions
# held, ~0.6 MB each). Two native objects of the session own their Java side
# through a GlobalRef, while the Java side's handle owns them:
#
#     a11y::SessionAccessibility.mSessionAccessibility
#       → SessionAccessibility$NativeProvider → SessionAccessibility → GeckoSession
#     widget::GeckoEditableSupport.mEditable
#       → GeckoEditableChild → GeckoEditable → (once a text field was used)
#         GeckoInputConnection → GeckoSession
#
# Only native code ends them (both Java disposeNative() throw "Disposal happens
# in native code"), in nsWindow::DetachNatives(), which is called in one place:
# ~GeckoViewSupport, for its mWindow. But GeckoViewSupport::Close(), which
# GeckoSession.close() always runs first, has set mWindow to null by then, so it
# never runs. It does not take accessibility being on: the object is attached
# to every session. Stock code, at least since Firefox 155, and main has it.
#
# FIX: Close() ends these two itself. ForceClose() only posts the close, so the
# window lives on for a few turns of the event loop; everything that asks for
# either object checks for null (nsWindow's IME methods, the callers of
# SessionAccessibility::GetInstanceFor). Not the other two (compositor,
# pan/zoom): they hold their Java side weakly and go with it in its finalizer,
# and Detach() asserts in release builds that the owner is still there.
#
# Cannot be done app-side: no API reaches it.
#
# Idempotent + marker-gated. Fails LOUDLY if an anchor moved.
set -euo pipefail

SRC="${1:?usage: 0016-closed-session-leak.sh <gecko-src-root>}"
F="$SRC/widget/android/nsWindow.cpp"
MARKER="FIREDOWN-CLOSED-SESSION"

if [ ! -f "$F" ]; then
  echo "ERROR(0016): $F not found — source layout changed for this version." >&2
  exit 1
fi
if grep -q "$MARKER" "$F"; then
  echo "[skip] 0016 closed session already let go"
  exit 0
fi

python3 - "$F" "$MARKER" <<'PY'
import sys
path, marker = sys.argv[1], sys.argv[2]
src = open(path, encoding="utf-8").read()

anchor = (
    "void GeckoViewSupport::Close() {\n"
    "  if (mWindow) {\n"
    "    if (mWindow->mAndroidView) {\n"
    "      mWindow->mAndroidView->mEventDispatcher->Detach();\n"
    "    }\n"
    "    mWindow = nullptr;\n"
    "  }\n"
)
if src.count(anchor) != 1:
    sys.stderr.write("ERROR(0016): GeckoViewSupport::Close() is not as expected — "
                     "inspect it and update this script.\n")
    sys.exit(1)
src = src.replace(anchor,
    "void GeckoViewSupport::Close() {\n"
    "  // %s: the destructor's DetachNatives() is skipped once\n" % marker +
    "  // mWindow is null, and these two hold the whole GeckoSession through a\n"
    "  // GlobalRef.\n"
    "  const RefPtr<nsWindow> closing = mWindow;\n"
    "  auto endHolders = MakeScopeExit([&] {\n"
    "    if (closing) {\n"
    "      closing->mSessionAccessibility.Detach();\n"
    "      closing->mEditableSupport.Detach();\n"
    "    }\n"
    "  });\n"
    "\n"
    "  if (mWindow) {\n"
    "    if (mWindow->mAndroidView) {\n"
    "      mWindow->mAndroidView->mEventDispatcher->Detach();\n"
    "    }\n"
    "    mWindow = nullptr;\n"
    "  }\n", 1)
open(path, "w", encoding="utf-8").write(src)
print("[ok] 0016 closed session: its accessibility and keyboard objects are ended")
PY

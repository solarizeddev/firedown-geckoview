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
# ~GeckoViewSupport, for its mWindow. nsWindow::Destroy() gets there when a page
# closes its own window. But GeckoSession.close() runs GeckoViewSupport::Close()
# first, which sets mWindow to null, so it never runs. It does not take
# accessibility being on: the object is attached to every session.
#
# FIX: nsWindow::Destroy() ends these two itself, where stock ends them for a
# window a page closed. Not in Close(): the page is still there then, and its
# blur, which hides the keyboard, comes between the two. Not the other two
# natives (compositor, pan/zoom): they hold their Java side weakly and go with
# it in its finalizer, and Detach() asserts in release builds that the owner is
# still there.
#
# What ending them makes possible, and how each is closed:
#   1. DEADLOCK. Detach() waits for every call into the object to return. An
#      accessibility service asks from the UI thread, inside such a call, and
#      for a page of the parent process waits there for the main thread. So
#      the UI thread is told first (SetAttached(false): it asks nothing more),
#      and the main thread ends the object after it (EndAccessibility). This
#      also covers DetachNatives(), which had the hole. A session reopened at
#      once ends the old object by attaching the new one, on the main thread:
#      GeckoSession.close() therefore stops the questions itself.
#   2. A REOPENED SESSION keeps its SessionAccessibility: when the old window
#      goes after the new one is attached, the old object is already ended
#      (attaching ends it), and EndAccessibility leaves the new one alone.
#   3. A LATE CALL on an ended object dereferenced null: Access() on a handle
#      of 0 (Natives.h). It now answers "not there", which GeckoEditableSupport
#      already handles ("ignore stale calls after disposal"): a key pressed
#      while a tab closes. SessionAccessibility's Java side asked mAttached
#      before only some of its calls: performAction now does before all. A
#      call already queued for the main thread is dropped there.
#   4. ATTACHING AFTER Close(): the calls are queued, and mWindow is null by
#      then (stock crash, a session opened and closed at once).
#   5. ENDED WHILE IN USE: the keyboard object puts its end off until it is no
#      longer used, and dropped it when a field had focus, which trips a release
#      assert. Right only in a page's process, where the object is attached
#      again on focus; here it is ended for good.
#
# Cannot be done app-side: no API reaches it.
#
# After a rebase: open and close 20 tabs, `adb shell am dumpheap`, no closed
# GeckoSession left; once more with a text field used in each; the keyboard
# goes when the tab with the focused field closes; with TalkBack on, close tabs
# and reopen one.
#
# Idempotent + marker-gated. Fails LOUDLY if an anchor moved, before writing.
set -euo pipefail

SRC="${1:?usage: 0016-closed-session-leak.sh <gecko-src-root>}"
MARKER="FIREDOWN-CLOSED-SESSION"

python3 - "$SRC" "$MARKER" <<'PY'
import os, sys
root, marker = sys.argv[1], sys.argv[2]

WINDOW = "widget/android/nsWindow.cpp"
NATIVES = "widget/android/jni/Natives.h"
EDITABLE = "widget/android/GeckoEditableSupport.h"
JAVA = "mobile/android/geckoview/src/main/java/org/mozilla/geckoview/"
ACCESS = JAVA + "SessionAccessibility.java"
SESSION = JAVA + "GeckoSession.java"

def die(text):
    sys.stderr.write("ERROR(0016): %s\n" % text)
    sys.exit(1)

edits = {
    WINDOW: [
        # 1, 2: the UI thread first, then the main thread.
        ("void nsWindow::DetachNatives() {\n"
         "  MOZ_ASSERT(NS_IsMainThread());\n"
         "  mEditableSupport.Detach();\n"
         "  mNPZCSupport.Detach();\n"
         "  mLayerViewSupport.Detach();\n"
         "  mSessionAccessibility.Detach();\n"
         "}\n",
         "// %s: ends a window's accessibility object. Detach()\n" % marker +
         "// waits for the calls into it to return, and the UI thread can be inside one\n"
         "// that waits for this thread. So the UI thread stops asking first. Nothing to\n"
         "// do when the object has already ended: its Java side then belongs to the\n"
         "// window the session was reopened with.\n"
         "static void EndAccessibility(\n"
         "    const jni::NativeWeakPtr<a11y::SessionAccessibility>& aNative) {\n"
         "  MOZ_ASSERT(NS_IsMainThread());\n"
         "  java::SessionAccessibility::NativeProvider::GlobalRef provider;\n"
         "  if (auto acc = aNative.Access()) {\n"
         "    provider = acc->GetJavaAccessibility();\n"
         "  }\n"
         "  if (!provider) {\n"
         "    return;\n"
         "  }\n"
         "  DispatchToUiThread(\n"
         "      \"nsWindow::EndAccessibility\", [native = aNative, provider] {\n"
         "        if (!native.Access()) {\n"
         "          return;\n"
         "        }\n"
         "        provider->SetAttached(false);\n"
         "        NS_DispatchToMainThread(NS_NewRunnableFunction(\n"
         "            \"nsWindow::EndAccessibility\",\n"
         "            [native = native]() mutable { native.Detach(); }));\n"
         "      });\n"
         "}\n"
         "\n"
         "void nsWindow::DetachNatives() {\n"
         "  MOZ_ASSERT(NS_IsMainThread());\n"
         "  mEditableSupport.Detach();\n"
         "  mNPZCSupport.Detach();\n"
         "  mLayerViewSupport.Detach();\n"
         "  EndAccessibility(mSessionAccessibility);\n"
         "}\n"),
        ("  // Disassociate our native object from GeckoView.\n"
         "  mGeckoViewSupport.Detach();\n",
         "  // Disassociate our native object from GeckoView.\n"
         "  mGeckoViewSupport.Detach();\n"
         "\n"
         "  // %s: that skips DetachNatives() for a session the\n" % marker +
         "  // app closed, and these two hold the whole GeckoSession through a GlobalRef.\n"
         "  mEditableSupport.Detach();\n"
         "  EndAccessibility(mSessionAccessibility);\n"),
        # 4
        ("    jni::Object::Param aEditableParent) {\n"
         "  if (auto win{mWindow->mEditableSupport.Access()}) {\n",
         "    jni::Object::Param aEditableParent) {\n"
         "  if (!mWindow) {\n"
         "    return;  // %s: closed meanwhile.\n" % marker +
         "  }\n"
         "  if (auto win{mWindow->mEditableSupport.Access()}) {\n"),
        ("    jni::Object::Param aSessionAccessibility) {\n"
         "  java::SessionAccessibility::NativeProvider::LocalRef sessionAccessibility(\n",
         "    jni::Object::Param aSessionAccessibility) {\n"
         "  if (!mWindow) {\n"
         "    return;  // %s: closed meanwhile.\n" % marker +
         "  }\n"
         "  java::SessionAccessibility::NativeProvider::LocalRef sessionAccessibility(\n"),
    ],
    NATIVES: [
        # 3
        ("  using AccessorType = typename NativeWeakPtrHolder<Impl>::Accessor;\n"
         "  using HandleType = NativeWeakPtrHolder<Impl>*;\n"
         "  using RefType = NativeWeakPtrHolder<Impl>* const;\n",
         None),
        ("  static AccessorType Access(RefType aPtr) { return aPtr->Access(); }\n",
         "  // %s: aPtr is null once the object has ended.\n" % marker +
         "  static AccessorType Access(RefType aPtr) {\n"
         "    return aPtr ? aPtr->Access() : NativeWeakPtr<Impl>().Access();\n"
         "  }\n"),
        ("    MOZ_ASSERT(impl);\n"
         "    MOZ_CATCH_JNI_EXCEPTION(inst.Env());\n"
         "    (impl->*mNativeCall)(inst, std::get<Indices>(mArgs)...);\n",
         "    if (!impl) {\n"
         "      inst.Env()->ExceptionClear();\n"
         "      return;  // %s: ended since the call was queued.\n" % marker +
         "    }\n"
         "    MOZ_CATCH_JNI_EXCEPTION(inst.Env());\n"
         "    (impl->*mNativeCall)(inst, std::get<Indices>(mArgs)...);\n"),
        ("    MOZ_ASSERT(impl);\n"
         "    MOZ_CATCH_JNI_EXCEPTION(inst.Env());\n"
         "    (impl->*mNativeCall)(std::get<Indices>(mArgs)...);\n",
         "    if (!impl) {\n"
         "      inst.Env()->ExceptionClear();\n"
         "      return;  // %s: ended since the call was queued.\n" % marker +
         "    }\n"
         "    MOZ_CATCH_JNI_EXCEPTION(inst.Env());\n"
         "    (impl->*mNativeCall)(std::get<Indices>(mArgs)...);\n"),
    ],
    EDITABLE: [
        # 5
        ("    if (!mDisposeBlockCount && mDisposeRunnable) {\n"
         "      if (HasIMEFocus()) {\n",
         "    if (!mDisposeBlockCount && mDisposeRunnable) {\n"
         "      // %s: only a remote one is attached again.\n" % marker +
         "      if (mIsRemote && HasIMEFocus()) {\n"),
    ],
    SESSION: [
        # 1
        ("    onSurfaceDestroyed();\n"
         "\n"
         "    mWindow.close();\n",
         "    onSurfaceDestroyed();\n"
         "\n"
         "    // %s: nothing is asked of the page from here on.\n" % marker +
         "    if (mAccessibility != null) {\n"
         "      mAccessibility.onSessionClosed();\n"
         "    }\n"
         "\n"
         "    mWindow.close();\n"),
    ],
    ACCESS: [
        # 3
        ("    public boolean performAction(\n"
         "        final int virtualViewId, final int action, final Bundle arguments) {\n"
         "      final GeckoBundle data;\n"
         "\n",
         "    public boolean performAction(\n"
         "        final int virtualViewId, final int action, final Bundle arguments) {\n"
         "      // %s: nothing may be asked of a page that is gone.\n" % marker +
         "      if (!mAttached) {\n"
         "        return false;\n"
         "      }\n"
         "\n"
         "      final GeckoBundle data;\n"
         "\n"),
        # 1
        ("  private boolean isInTest() {\n",
         "  // %s\n" % marker +
         "  @UiThread\n"
         "  /* package */ void onSessionClosed() {\n"
         "    ThreadUtils.assertOnUiThread();\n"
         "    mAttached = false;\n"
         "  }\n"
         "\n"
         "  private boolean isInTest() {\n"),
    ],
}

sources = {}
for name in edits:
    path = os.path.join(root, name)
    if not os.path.isfile(path):
        die("%s not found — source layout changed for this version." % path)
    sources[name] = open(path, encoding="utf-8").read()

marked = [name for name in edits if marker in sources[name]]
if len(marked) == len(edits):
    print("[skip] 0016 closed session already let go")
    sys.exit(0)
if marked:
    die("only %s carries this patch (an older form of it, or a run cut short): "
        "restore the files from upstream and run again." % ", ".join(marked))

for name, swaps in edits.items():
    for old, new in swaps:
        if sources[name].count(old) != 1:
            die("%s is not as expected near:\n%s" % (name, old))
        if new is not None:
            sources[name] = sources[name].replace(old, new, 1)

for name in edits:
    open(os.path.join(root, name), "w", encoding="utf-8").write(sources[name])
print("[ok] 0016 closed session: its accessibility and keyboard objects are ended")
PY

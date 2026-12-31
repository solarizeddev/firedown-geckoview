#!/usr/bin/env bash
# 0013 — A sleeping background tab stops taking part in a `storage` event storm.
#
# WHY: on Android Gecko suspends a tab that is not on screen
# (dom.suspend_inactive.enabled): its timers, workers and idle callbacks stop.
# `storage` events are still delivered to it at once, so its script runs
# anyway. A site that writes localStorage from its `storage` listener then
# never comes to rest once two of its tabs are open: each write wakes the other
# tab, which writes in turn. Seen on niconico, whose helper re-tests "does
# localStorage work?" (setItem + removeItem) on every `storage` event: 8,500
# events a second on a Galaxy A42. The tabs of a site share one content
# process, which sits at 100 % CPU, and the next page of that site opened never
# gets to paint (about:blank for good). Stock Firefox for Android has the same
# gap (source read up to 164.0a1).
#
# FIX: nothing changes for a visible tab (outside its own alert() or sync XHR,
# which suspend it too), for one kept awake (media playing),
# for a popup and its opener while one of them is on screen (Gecko suspends a
# browsing-context GROUP only as a whole), or for a suspended tab that gets an
# ordinary number of events: a background tab must still be able to answer
# another tab ("who has the session?"). Only when a SUSPENDED window gets more
# than 100 localStorage events within a second are the further ones held, an
# exact repeat once, until the window resumes or the storm is over (5 s with
# no event, or a 5 s span with at most 100); they are then delivered in order, before anything newer.
# Beyond 1024 held (or 1M characters) the oldest are dropped.
# What a page can see of it, only after such a storm: events that arrive late
# (event.newValue may be older than getItem), a repeat once, none for changes
# dropped as above.
# Known limit: a release needs a later event (no timer). A new tab that writes
# more than 100 entries and asks the sleeping ones a question within the next
# 5 s, then writes nothing more, gets no answer until one of them is shown. A
# timer would close that but restart a loop between two hidden tabs every 5 s.
# The precedent: Gecko drops storage events for frozen windows and parks
# postMessage for a document with suppressed events; Chrome runs no task at all
# in a frozen tab until it is resumed (WICG Page Lifecycle).
#
# Cannot be done app-side: a content script would have to listen for `storage`
# in every frame of every page, which opens the origin's storage (a
# synchronous IPC) for pages that never use it.
#
# The decision is in its own header, dom/base/FiredownStorageHold.h, so
# firedown/tests/storagestorm/run.sh can test it without a Gecko build.
#
# Idempotent + marker-gated. Fails LOUDLY if an anchor moved.
set -euo pipefail

SRC="${1:?usage: 0013-storage-event-storm.sh <gecko-src-root>}"
CPP="$SRC/dom/base/nsGlobalWindowInner.cpp"
HDR="$SRC/dom/base/nsGlobalWindowInner.h"
NEW="$SRC/dom/base/FiredownStorageHold.h"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MARKER="FIREDOWN-STORAGE-STORM"

for f in "$CPP" "$HDR"; do
  if [ ! -f "$f" ]; then
    echo "ERROR(0013): $f not found — source layout changed for this version." >&2
    exit 1
  fi
done
n=0
for f in "$CPP" "$HDR" "$NEW"; do
  if [ -f "$f" ] && grep -q "$MARKER" "$f"; then n=$((n + 1)); fi
done
if [ "$n" = 3 ]; then
  echo "[skip] 0013 storage event storm already applied"
  exit 0
fi
if [ "$n" != 0 ]; then
  echo "ERROR(0013): half-applied (marker in $n of 3 files) — restore them and re-run." >&2
  exit 1
fi

python3 - "$CPP" "$HDR" "$MARKER" <<'PY'
import sys
cpp_path, hdr_path, marker = sys.argv[1], sys.argv[2], sys.argv[3]

def replace_once(src, anchor, replacement, what, name):
    if src.count(anchor) != 1:
        sys.stderr.write(
            "ERROR(0013): anchor for %s found %d times in %s — the code moved; "
            "inspect it and update this script.\n"
            % (what, src.count(anchor), name))
        sys.exit(1)
    return src.replace(anchor, replacement, 1)

H, C = "nsGlobalWindowInner.h", "nsGlobalWindowInner.cpp"
hdr = open(hdr_path, encoding="utf-8").read()
cpp = open(cpp_path, encoding="utf-8").read()

# ── Header: forward declaration, method, member. ─────────────────────────────
hdr = replace_once(
    hdr, "class nsWindowSizes;\n",
    "class nsWindowSizes;\n"
    "class FiredownStorageHold;  // %s\n" % marker,
    "forward declarations", H)
anchor = (
    "  void ObserveStorageNotification(mozilla::dom::StorageEvent* aEvent,\n"
    "                                  const char16_t* aStorageType,\n"
    "                                  bool aPrivateBrowsing);\n")
hdr = replace_once(
    hdr, anchor,
    anchor
    + "\n"
      "  // %s: `storage` events held from a suspended window.\n" % marker
    + "  // The first two can run script.\n"
      "  bool FiredownHoldStorageEvent(mozilla::dom::StorageEvent* aEvent,\n"
      "                                const char16_t* aStorageType);\n"
      "  void FiredownDeliverHeldStorageEvents(uint32_t aMax);\n"
      "  void FiredownPostHeldStorageEvents();\n",
    "ObserveStorageNotification", H)
anchor = "  uint32_t mSuspendDepth;\n  uint32_t mFreezeDepth;\n"
hdr = replace_once(
    hdr, anchor,
    anchor
    + "\n"
      "  // %s: null unless this window got a localStorage\n" % marker
    + "  // `storage` event while suspended.\n"
      "  mozilla::UniquePtr<FiredownStorageHold> mFiredownStorageHold;\n",
    "suspend state", H)

# ── Source. ──────────────────────────────────────────────────────────────────
cpp = replace_once(
    cpp, '#include "Crypto.h"\n',
    '#include "Crypto.h"\n#include "FiredownStorageHold.h"  // %s\n' % marker,
    "includes", C)

anchor = "  DisableIdleCallbackRequests();\n\n  mChromeEventHandler = nullptr;\n"
cpp = replace_once(
    cpp, anchor,
    "  DisableIdleCallbackRequests();\n\n"
    "  mFiredownStorageHold = nullptr;  // %s\n\n"
    "  mChromeEventHandler = nullptr;\n" % marker,
    "FreeInnerObjects", C)

# Before the window checks, since delivering what was held runs script.
anchor = (
    "  // LocalStorage can only exist on an inner window, and we don't want to\n"
    "  // generate events on frozen or otherwise-navigated-away from windows.\n")
cpp = replace_once(
    cpp, anchor,
    "  // %s: a suspended window still gets its events, but\n" % marker
    + "  // not a storm of them (two tabs answering each other for ever). What was\n"
      "  // held goes before anything newer: Resume() posts its delivery, which an\n"
      "  // event already queued then would overtake. This can run script, so it\n"
      "  // comes before every check below.\n"
      "  RefPtr<nsGlobalWindowInner> firedownGrip;\n"
      "  if (IsSuspended()) {\n"
      "    firedownGrip = this;\n"
      "    if (FiredownHoldStorageEvent(aEvent, aStorageType)) {\n"
      "      return;\n"
      "    }\n"
      "  } else if (mFiredownStorageHold) {\n"
      "    firedownGrip = this;\n"
      "    FiredownDeliverHeldStorageEvents(UINT32_MAX);\n"
      "  }\n\n"
    + anchor,
    "ObserveStorageNotification's checks", C)

anchor = "void nsGlobalWindowInner::Suspend(bool aIncludeSubWindows) {\n"
cpp = replace_once(
    cpp, anchor,
    "// %s\n" % marker
    + "// True: held, the caller must not dispatch it.\n"
      "bool nsGlobalWindowInner::FiredownHoldStorageEvent(\n"
      "    StorageEvent* aEvent, const char16_t* aStorageType) {\n"
      "  // Not the chrome-only event for this window's own change, and not legacy\n"
      "  // localStorage, whose cache is updated while the event is cloned. A frozen\n"
      "  // or replaced window gets nothing anyway.\n"
      "  if (!NextGenLocalStorageEnabled() || !IsCurrentInnerWindow() || IsFrozen() ||\n"
      "      NS_strcmp(aStorageType, u\"localStorage\") ||\n"
      "      (mLocalStorage && mLocalStorage == aEvent->GetStorageArea())) {\n"
      "    return false;\n"
      "  }\n"
      "\n"
      "  if (!mFiredownStorageHold) {\n"
      "    mFiredownStorageHold = std::make_unique<FiredownStorageHold>();\n"
      "  }\n"
      "  FiredownStorageHold::Change change;\n"
      "  aEvent->GetKey(change.mKey);\n"
      "  aEvent->GetOldValue(change.mOldValue);\n"
      "  aEvent->GetNewValue(change.mNewValue);\n"
      "  aEvent->GetUrl(change.mUrl);\n"
      "  switch (mFiredownStorageHold->Decide(TimeStamp::Now(), std::move(change))) {\n"
      "    case FiredownStorageHold::Verdict::Held:\n"
      "      mFiredownStorageHold->mPrincipal = aEvent->GetPrincipal();\n"
      "      return true;\n"
      "    case FiredownStorageHold::Verdict::DeliverHeldFirst:\n"
      "      FiredownDeliverHeldStorageEvents(UINT32_MAX);\n"
      "      return false;\n"
      "    case FiredownStorageHold::Verdict::Deliver:\n"
      "      return false;\n"
      "  }\n"
      "  return false;\n"
      "}\n"
      "\n"
      "void nsGlobalWindowInner::FiredownDeliverHeldStorageEvents(uint32_t aMax) {\n"
      "  MOZ_ASSERT(NS_IsMainThread());\n"
      "\n"
      "  RefPtr<nsGlobalWindowInner> grip(this);\n"
      "\n"
      "  // Each event runs script, which can navigate or close this window:\n"
      "  // everything is checked again for each.\n"
      "  while (mFiredownStorageHold && !mFiredownStorageHold->IsEmpty() && aMax--) {\n"
      "    nsIPrincipal* principal = nullptr;\n"
      "    if (!IsDying() && IsCurrentInnerWindow() && !IsFrozen()) {\n"
      "      principal = GetEffectiveStoragePrincipal();\n"
      "    }\n"
      "    IgnoredErrorResult error;\n"
      "    RefPtr<Storage> storage;\n"
      "    if (principal && mFiredownStorageHold->mPrincipal &&\n"
      "        StorageUtils::PrincipalsEqual(mFiredownStorageHold->mPrincipal,\n"
      "                                      principal)) {\n"
      "      storage = GetLocalStorage(error);\n"
      "    }\n"
      "    FiredownStorageHold::Change change;\n"
      "    if (error.Failed() || !storage ||\n"
      "        storage->Type() == Storage::ePartitionedLocalStorage ||\n"
      "        !mFiredownStorageHold->TakeFirst(change)) {\n"
      "      mFiredownStorageHold = nullptr;\n"
      "      return;\n"
      "    }\n"
      "\n"
      "    StorageEventInit dict;\n"
      "    dict.mKey = change.mKey;\n"
      "    dict.mOldValue = change.mOldValue;\n"
      "    dict.mNewValue = change.mNewValue;\n"
      "    dict.mUrl = change.mUrl;\n"
      "    dict.mStorageArea = storage;\n"
      "    RefPtr<StorageEvent> event =\n"
      "        StorageEvent::Constructor(this, u\"storage\"_ns, dict);\n"
      "    event->SetTrusted(true);\n"
      "    DispatchEvent(*event);\n"
      "  }\n"
      "\n"
      "  if (!IsSuspended()) {\n"
      "    FiredownPostHeldStorageEvents();\n"
      "  }\n"
      "}\n"
      "\n"
      "// In tasks of their own, a slice at a time: script must not run inside\n"
      "// Resume(), and the user is just returning to this tab. Suspended again\n"
      "// meanwhile, the rest waits for the next Resume().\n"
      "void nsGlobalWindowInner::FiredownPostHeldStorageEvents() {\n"
      "  if (!mFiredownStorageHold) {\n"
      "    return;\n"
      "  }\n"
      "  if (mFiredownStorageHold->IsEmpty()) {\n"
      "    mFiredownStorageHold = nullptr;\n"
      "    return;\n"
      "  }\n"
      "  Dispatch(NS_NewRunnableFunction(\n"
      "      \"nsGlobalWindowInner::FiredownPostHeldStorageEvents\",\n"
      "      [self = RefPtr{this}]() {\n"
      "        if (!self->IsSuspended()) {\n"
      "          self->FiredownDeliverHeldStorageEvents(50);\n"
      "        }\n"
      "      }));\n"
      "}\n"
      "\n"
    + anchor,
    "Suspend()", C)

anchor = (
    "  if (mWindowGlobalChild) {\n"
    "    mWindowGlobalChild->UnblockBFCacheFor(BFCacheStatus::SUSPENDED);\n"
    "  }\n")
cpp = replace_once(
    cpp, anchor,
    anchor
    + "\n"
      "  FiredownPostHeldStorageEvents();  // %s\n" % marker,
    "Resume()", C)

open(hdr_path, "w", encoding="utf-8").write(hdr)
open(cpp_path, "w", encoding="utf-8").write(cpp)
PY
cp "$HERE/0013-FiredownStorageHold.h" "$NEW"
echo "[ok] 0013 storage event storm: a suspended window is spared a storm of them"

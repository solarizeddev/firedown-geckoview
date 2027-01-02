# CLAUDE.md — firedown-geckoview

Guidance for Claude (and other agents) working in this repo. It builds a
**patched GeckoView** for the Firedown Android app from Firefox source (the
IronFox/Mull approach). The app repo (`firedown`) consumes the resulting AAR;
its `CLAUDE.md` has the media-capture/download context. The native ffmpeg fork
lives in `firedown-ffmpeg`.

## Session handoff — READ FIRST

This repo lives at **`solarizeddev/firedown-geckoview`**. It was bootstrapped in a
prior session.

- **Canonical branch: `main`.** Continue work there (one working branch — don't
  cut a new one per task, same rule as the other Firedown repos). The
  `claude/jolly-dirac-mSEby` branch also exists and holds the same tree; keep the
  two in lockstep if you touch both, but `main` is the source of truth.
- Push with `git push -u origin main` (retry with exponential backoff on network
  errors). Don't open a PR unless asked.
- **Shipping the result to another machine is `./build.sh publish`** (a GitHub
  Release of the `~/.m2` entry) — see "Shipping the AAR" below. The source tree
  and toolchain caches never migrate; only the published AAR does.
- The build/patch design is below. **Do not run a full `mach build` in-session.**
  If asked to verify, the cheap gate is `./build.sh fetch && ./build.sh patch`
  (confirms the patch anchors still match the target Firefox version before any
  multi-hour compile).
- **Build status:** driven on the user's Arch box. The reuse-existing-SDK/NDK
  path (FF 151, NDK r29) cleared configure and compiled ~4 min of Gecko, then hit
  a **hard wall**: the host's bleeding-edge **glibc** breaks Firefox's vendored
  `glsl-optimizer` (`once_flag`/`call_once` redefinition) — *not* a toolchain
  problem, and unfixable from the mozconfig (see the glibc lesson below). **The
  resolution is `./build.sh docker`** — build in a stable-glibc container. Prefer
  that on Arch / any too-new-glibc host. The elaborate skip-bootstrap
  compensations below still apply on a host whose glibc isn't too new.

## What this repo does

`build.sh` drives five stages (`scripts/0X-*.sh`): fetch Firefox source →
`mach bootstrap` the Android toolchain → apply Firedown's modifications →
build each ABI + fat-AAR them and publish to `~/.m2` (mavenLocal) → print/apply
the app's gradle wiring. Settings live in `config/build.env` (version,
`ANDROID_TARGETS`, source method, app path). We ship **arm64-v8a + x86_64**
(device + emulator), so the phase-2 fat-AAR merge applies. `ANDROID_TARGETS` is
env-overridable (and forwarded into the container), so a one-ABI build — which
skips the fat pass — is a variable away; see `config/build.env`.

We build from source **because these changes can't be made from the embedding
app** — they're inside GeckoView's own compiled code or default prefs. The
flagship one is routing WebAuthn through Android Credential Manager instead of
the cert-allowlist-gated GMS FIDO2 path (see the app repo's WebAuthn notes).

## The Firedown modifications (`firedown/`)

Two delivery mechanisms, mirroring `firedown-ffmpeg`'s **idempotent,
marker-gated** convention (`apply-firedown-patches.sh` is safe to re-run; each
patch is gated on a marker or canonical content):

| kind | file | purpose |
|------|------|---------|
| Java edit | `firedown/patches/0001-webauthn-credential-manager.sh` | Force `WebAuthnTokenManager` to use Android Credential Manager — rewrites the `if (!BuildConfig.MOZILLA_OFFICIAL)` gate(s) to `if (true)`. Marker `FIREDOWN-WEBAUTHN-CREDMAN`. **Fails loudly** if the anchor moved. |
| pref append | `firedown/patches/0002-default-prefs.sh` + `firedown/prefs/firedown-geckoview.js` | Append default prefs (DRM-off, telemetry-off, Pocket/sponsored-off, hardened privacy, plus IronFox-derived connection/add-on-probe + phone-home-endpoint prefs) to `mobile/android/app/geckoview-prefs.js`. Marker `FIREDOWN-GECKO-PREFS`. |
| Java/C++ edit | `firedown/patches/0003-disable-network-id.sh` | Make `nsAndroidNetworkLinkService::GetNetworkID` return an empty network ID (drops the network-change fingerprint/correlation signal). IronFox-derived (`gecko-disable-network-id`), Android-only. Marker `FIREDOWN-NETWORK-ID`. **Fails loudly** if the method body anchor moved. |
| Rust edit | `firedown/patches/0004-noop-glean-endpoints.sh` | Blank the Glean/FOG telemetry + OHTTP **upload endpoints** in `toolkit/components/glean/src/init/{mod.rs,viaduct_uploader.rs}` (→ `""`), so the compiled-in telemetry SDK has nowhere to POST. Defense-in-depth atop the runtime `uploadEnabled=false` pref; mirrors IronFox's `noop_mozilla_endpoints.sh` for the FOG layer. Marker `FIREDOWN-GLEAN-NOOP`. **Fails loudly** if an endpoint string moved. |
| C++ edit | `firedown/patches/0005-prevent-fp-via-chrome-resources.sh` | In `nsScriptSecurityManager::CheckLoadURIFlags`, deny an http/https page loading the build's `chrome://` UI resources (fingerprint probe). IronFox-derived (`gecko-prevent-fingerprinting-via-chrome-resources`) but **self-contained** — a `SchemeIs` source check (no `nsINetUtil`/extra `#include`) + generic resource-prefix allowlist (no IronFox branding paths). Marker `FIREDOWN-CHROME-FP`. **Fails loudly** if the anchor moved. |
| C++ edit | `firedown/patches/0006-serviceworker-webrequest-visibility.sh` | Fire `http-on-examine-response` from `InterceptedHttpChannel::OnStartRequest` so **ServiceWorker-synthesized responses become visible to `webRequest`** (`onHeadersReceived` + `filterResponseData`) — a capture-reach patch (NOT IronFox; ours). Marker `FIREDOWN-SW-WEBREQUEST`. **Fails loudly** if the anchor moved. See "ServiceWorker capture" below. |
| Java + build edit | `firedown/patches/0007-webauthn-drop-gms-fido.sh` | Remove the GMS FIDO (`play-services-fido`) **runtime** dependency entirely (complements `0001`). Makes `WebAuthnTokenManager`'s `SUPPORTED_ALGORITHMS` lazy (the `<clinit>` GMS load that crashed) and `if (true)`-guards the three live GMS entry points (`isUVPAA`, `makeCredential`/`getAssertion` GMS fallbacks) so no GMS code runs; flips `geckoview/build.gradle` `play-services-fido` to `compileOnly` (compiles, not bundled). The app then drops the dep → **zero Google FIDO binary in the APK**, WebAuthn is Credential-Manager-only. Marker `FIREDOWN-WEBAUTHN-NOGMS`. **Fails loudly** if any anchor moved. See WebAuthn section. |
| C++ edit | `firedown/patches/0010-eme-disabled-notice.sh` | When a page asks for Widevine while `media.eme.enabled` is false, `MediaKeySystemAccessManager::RequestMediaKeySystemAccess` refuses it before the app-approval step, so GeckoView never tells the app. This makes that branch ALSO start a `MediaKeySystemAccessPermissionRequest` (once per window, only under `media.eme.require-app-approval`, not when the pref is locked, and AFTER the rejection so the page's path up to it is byte-identical to stock) whose answer is ignored: the page is refused exactly as before. The app turns it into "This page needs DRM, which is turned off · Turn on". Marker `FIREDOWN-EME-DISABLED-NOTICE` (both the `.cpp` and the `.h`). **Fails loudly** if an anchor moved. See "DRM / EME" below. |
| build-script edit | `firedown/patches/0011-fat-aar-allow-license.sh` | Add `chrome/toolkit/content/global/license.html` (about:license) to `fat_aar.py`'s allow list of per-ABI differences. Our arm64 and x86_64 builds differ there, and the merge stopped with "Disallowed" the first time it was fed our own AARs instead of Mozilla's downloads (fat-AAR 3b below). Harmless: the merge takes only `jni/**` and the per-ABI prefs from its inputs; the fat AAR's own `license.html` comes from the fat pass. Marker `FIREDOWN-FAT-AAR-LICENSE`. **Fails loudly** if the allow list moved. If another file shows up as `Disallowed`, check that it is compared only, never copied from the inputs, before allowing it. |
| Java edit | `firedown/patches/0012-geckoinputstream-wake-reader.sh` | Make `GeckoInputStream.read()` (the stream behind `WebResponse.body`) honour `close()` and an interrupt from another thread: `close()` calls `notifyAll()`, the wait loop re-checks `mClosed` (→ `IOException("Stream is closed")`), and an `InterruptedException` keeps the thread's interrupt status and throws `InterruptedIOException` instead of being swallowed. Stock, a reader blocked waiting for data wakes only on the next buffer, EOF or the read timeout (`WebResponse` sets 30 s; ~60 s if an interrupt lands, the swallowed interrupt restarting the wait), so the app's Delete/Finish of a direct file download waited for the server (~0.9 s measured with data flowing, up to the timeout on a stall). Why a patch: the class is package-private and the only waking calls (`sendEof`/`sendError`) are Gecko's JNI entry points, which throw on a second EOF; the app-side alternative (poll with a short read timeout and match `IOException("Timed out")` by message) works but rests on a message string. Behaviour change: an interrupt now ends the read with `InterruptedIOException` — the app's engine interrupts after sealing the task (log noise only; a stray interrupt now errors a Gecko-stream download like every other strategy), and GeckoView's own `HttpChannelDataSource` (HLS via media3, which cancels by interrupting) now cancels at once. Data, EOF, `sendError`, the read timeout and `appendBuffer` after close are unchanged. Marker `FIREDOWN-GIS-WAKE`. **Fails loudly** if an anchor moved. **Verify with `firedown/tests/geckoinputstream/run.sh`** (JDK + python3 only, no Gecko build, ~30 s): it takes the stock class from a fetched tree or the published sources jar, applies `0012` to a stand-in tree (anchors + `[skip]` rerun), and runs 14 checks against the patched class (all pass) and the stock one (exactly the 8 `WAKE` checks fail, so the harness keeps its teeth across bumps). Re-run it on every Firefox bump. |
| C++ edit | `firedown/patches/0013-storage-event-storm.sh` + `0013-FiredownStorageHold.h` | A tab that Gecko has suspended (not on screen) stops taking part in a `storage` event storm between two tabs of a site. Marker `FIREDOWN-STORAGE-STORM` (three files). **Fails loudly** if an anchor moved. See "Storage event storm" below. **Verify with `firedown/tests/storagestorm/run.sh [<gecko tree>]`** (C++ compiler + python3, no Gecko build). |
| Java edit | `firedown/patches/0014-safe-area-under-toolbar.sh` | In `GeckoView.Display.onGlobalLayout`, report no bottom safe-area inset while any part of the dynamic toolbar is on screen. Mozilla bug 2057232 (open, since Firefox 150): the page was told to clear a navigation bar our chrome already covers, an empty strip under the tab bars of Instagram and m.youtube.com. Marker `FIREDOWN-SAFE-AREA`; fails loudly if an anchor moved. Checked with only this class swapped into a private copy of the AAR, on an A53 with 3-button navigation: strip gone on both sites, same as stock with the bars hidden, steady at 0 through a slow scroll. Fullscreen and keyboard ran with an earlier form only. Not run: landscape, gesture navigation, picture-in-picture, a full engine build. Drop it when D319388 + D319389 land; if only D319389 does, test again first. |
| C++ edit | `firedown/patches/0015-image-decode-size.sh` | In `widget/android/ImageDecoderSupport.cpp`, `org.mozilla.gecko.util.ImageDecoder.decode(uri, length)` decodes a still raster picture at `length` on its longest side, aspect kept (`GetFrameAtSize` with `FLAG_HIGH_QUALITY_SCALING`, downscaled during decode, so no full-size surface), straight from `OnImageReady`. Stock ignored the length for raster pictures and returned full size (a square for SVG only). The app hands this decoder the JPEG XL and AVIF pictures Android cannot read (`glide/GeckoImageFallback`); a 16 MP photo was a 64 MB surface and a 64 MB Bitmap for a 512 px tile. Vector pictures (the WebExtension icons), no length, pictures already that small keep the stock path; animated ones are never downscaled during decode and come back full size, first frame, as before. A DECODE_COMPLETE after the answer is ignored. Marker `FIREDOWN-IMAGE-DECODE-SIZE`; fails loudly if an anchor moved. Applied to the 162.0.2 source; not yet built or run. After a rebase: a 4000 px JPEG XL decoded at 512 must come back 512 on its longest side. |
| C++ + Java edit | `firedown/patches/0016-closed-session-leak.sh` | `nsWindow::Destroy()` ends the session's native accessibility and keyboard objects, where stock ends them for a window a page closed. For a session the app closed, `GeckoViewSupport::Close()` has nulled `mWindow` by then, so stock skips `DetachNatives()` and their `GlobalRef`s keep every closed `GeckoSession` for the life of the process (80 tabs opened and closed = 80 held, ~0.6 MB each, measured on a device). Ending them opens five rare holes, listed in the script's header with how each is closed (a screen reader's call waiting for the main thread, a session reopened at once, a late call on an ended object, attaching after `Close()`, ended while in use): don't simplify one away. Edits `nsWindow.cpp`, `GeckoEditableSupport.h`, `jni/Natives.h`, `SessionAccessibility.java`, `GeckoSession.java`; marker `FIREDOWN-CLOSED-SESSION` in each, nothing is written when an anchor moved. Reviewed by Fable on the 162.0.2 source; not yet built or run. After a rebase: open and close 20 tabs, `adb shell am dumpheap`, no closed `GeckoSession` left; again with a text field used in each; the keyboard goes when its tab closes; with TalkBack on, close tabs and reopen one. |
| gradle edit | `firedown/patches/0009-restore-release-publication.sh` | Restore the geckoview **`release` Maven publication** FF153 dropped (upstream now publishes debug-only, so `publishReleasePublicationToMavenLocal` — which phase-2 drives — vanished). Appends a **POM-only** release publication (sources + javadoc jars, **no** `from components.release`) that reproduces the 151/152 contract phase-2 depends on: POM + sources + javadoc, no main `.aar` (packaging stamped `pom`), no `.module`. Marker `FIREDOWN-RELEASE-PUBLICATION`. **Fails loudly** if the debug-publication anchor moved. See phase-2 mechanics below. |
| build flags | `mozconfig/geckoview-release.mozconfig` | Build-level switches: `--enable-geckoview-lite` (artifactId `geckoview` not `geckoview-omni`, and drops the Glean dep), `--disable-crashreporter`, `--disable-parental-controls`, `--enable-strip`/`--enable-install-strip` (shrink libxul), release/Android target. (`--disable-eme` and the telemetry/healthreport/normandy `MOZ_*` vars were removed — FF 151 configure rejects them, "can not be set by mozconfig … accepted from: implied"; those layers are covered by runtime prefs + the non-official build.) |

Division of labor: **prefs are defaults** (Firedown's `GeckoPreferenceController`
can still override at runtime, so nothing hard-conflicts); **build flags** remove
code/endpoints at compile time (belt-and-suspenders with the prefs); the **Java
edit** is the one thing that must be a code patch (it's a guarded branch, not a
pref).

### IronFox patch triage — what we deliberately did NOT take

Firedown is a **downloader first**; the cardinal constraint is that media capture
keeps working (see the app repo's CLAUDE.md on the scoped-not-global
fingerprinting story). IronFox (gitlab.com/ironfox-oss/IronFox) is a hardened
*general-purpose* browser, so a lot of its engine patches are neutral-to-harmful
here. When pulling more from IronFox, keep these **deliberate skips** in mind —
each one would break capture or the app, so don't "rediscover" them:

- **`gecko-fix-canvas-randomization`** — makes canvas noise more aggressive
  (applies under `EfficientRandomize`, stops skipping uniform pixel groups). This
  collides head-on with the app's *scoped* TikTok canvas-randomization override;
  taking it globally risks the very "Something went wrong" throttle the app works
  to dodge. **Never.**
- **`geckoview-disable-network-connectivity-monitoring`** — strips
  `ACCESS_NETWORK_STATE` + `GeckoNetworkManager`. A downloader wants network-state
  awareness. **No.**
- **`gecko-remove-privileged-addon-signing-status`** — could de-privilege the
  bundled built-in WebExtensions (parser/uBO). **No.**
- **`gecko-support-safe-browsing-download-protection`** — sends download URLs to
  Google's reputation service. Anti-privacy for a no-telemetry build. **No.**
- **`gecko-rs-blocker` / `gecko-certificate-pinning`** — the RS allowlist can
  break cert-revocation/CRLite; the pins are IronFox's own domains. **No.**
- **`geckoview-liberate`** (microG `play-services-fido` swap) — superseded by
  `0001` (Credential Manager doesn't use FIDO2/GMS at all). The app's notes even
  say to *revert* the experimental microG FIDO swap once the source build lands.
- Already covered by our prefs / mozconfig and skipped as redundant:
  `gecko-stub-beacon` (`beacon.enabled=false`), the Nimbus/Normandy patches
  (`app.normandy.*`, `messaging-system.rsexperimentloader.enabled`),
  `geckoview-disable-crash-reporting` (`--disable-crashreporter`).

What we **did** take from IronFox: `0003` (network-id), `0004` (FOG endpoint
neuter), `0005` (chrome-resource FP block, self-contained rewrite), the
speculative-connection / mozAddonManager / phone-home-endpoint prefs in
`firedown-geckoview.js`, and (as ever) the WebAuthn→CredManager change that `0001`
already implemented independently.

### Why the appliers fail loudly, not silently

A silent no-op here ships an **unpatched engine** — e.g. passkeys quietly back to
the GMS allowlist. So `0001` errors if `if (!BuildConfig.MOZILLA_OFFICIAL)` isn't
found and `0002` errors if `geckoview-prefs.js` moved. On a version bump that's
the signal to re-verify the anchor, not to relax the check.

## DRM / EME — runtime pref (the build flag is gone)

DRM-off is a two-layer design — `--disable-eme` (mozconfig, build) + `media.eme.enabled
= false` (prefs, runtime) — but **FF 151's mobile/android configure REJECTS
`--disable-eme`** (`InvalidOptionError: --disable-eme is not available in this
configuration`), so the build flag is **removed** from the mozconfig. DRM/EME is
still fully off via the runtime pref (plus the app's `setDRM`), which is why
DRM-off was never allowed to depend on the build flag alone. If a future Firefox
version accepts the flag again, re-add it for belt-and-suspenders compile-time
removal; until then the pref is load-bearing. (Update the modifications table's
"build flags" row too if you change this.)

### Telling the app a page wanted DRM (`0010`)

With the pref off Gecko notifies `mediakeys-request` / `api-disabled`, which
only desktop Firefox listens to (`EncryptedMediaChild`); GeckoView forwards
nothing, and its app-approval request comes AFTER the pref check. `0010`
starts that approval request from the pref-off branch too, as a notice. Why
not leave EME on and let the app refuse instead: the approval runs after
`GetSupportedConfig`, so a refused page could tell "configuration not
supported" from "app said no" and learn the phone's DRM capabilities; with the
pref off every request gets the same refusal, and `0010` keeps it that way.
The app answers the notice with PROMPT; GeckoView's `promptPermission` stores
every answer, so that is a PROMPT row for the site, which nothing reads (Gecko
asks the app every time). Reviewed 2026-11 against 159.0.1: the request keeps
itself alive through `RemotePermissionRequest` until the app answers, its
promise holder is never `Ensure()`d so Allow/Cancel are no-ops, and the
manager is per inner window, so "once per window" is once per document. Re-verify the anchor on a bump: the pref-off block
in `MediaKeySystemAccessManager.cpp` and `mAddedObservers` in the header.

## Telemetry / Glean — compiled in, neutered two ways

Glean (the Rust `glean-core` + `firefox-on-glean`/FOG) is Mozilla's telemetry SDK.
**`--enable-geckoview-lite` (set in the mozconfig) drops the Glean dependency** —
its help is literally "Removes unnecessary dependencies like Glean" — so the lite
AAR shouldn't carry it. (FOG is wired through many call sites; if a future change
still pulls some of it in, it stays neutered by the two layers below.) It's
neutered on two more layers regardless:
1. **Runtime pref** — `datareporting.healthreport.uploadEnabled=false` (Glean's
   master upload switch) + `toolkit.telemetry.*` off, in `firedown-geckoview.js`.
   From a fresh profile that's never enabled, Glean collects/sends nothing (not
   even the one-time deletion-request ping).
2. **Source neuter (`0004`)** — blanks the FOG upload + OHTTP endpoint URLs to
   `""`, so even if upload were somehow enabled there is **no server to POST to**.

Scope note (don't "rediscover" this): IronFox disables Glean far more
aggressively, but most of it is **app-layer** — Kotlin `glean-core` overlay stubs
(`upload()→Incapable`, `Glean.initialize(){return}`) and Fenix/android-components/
app-services "liberate" patches that remove the *callers*. **None of that is in a
bare GeckoView AAR** (Firedown supplies its own app shell). The only IronFox Glean
technique that maps onto our build is the FOG endpoint neuter, which is exactly
what `0004` does. IronFox sets **no** `datareporting.*`/`toolkit.telemetry.*` prefs
(it relies on the structural removal); we keep the prefs **and** add the source
neuter, so our build is strictly at-or-beyond IronFox on actual Glean behavior.

## ServiceWorker capture visibility (`0006`) — a capture-reach patch

This one is **ours, not IronFox**, and it's for the downloader's media capture, not
privacy. A page's ServiceWorker can answer a `fetch` from its Cache or with a
constructed `Response` (`event.respondWith`); that response never hits the
network. The **request** side is already visible to `webRequest` — the
originating `nsHttpChannel` fires `http-on-modify-request` *before* it internally
redirects to the `InterceptedHttpChannel` that runs the SW — so `onBeforeRequest`
already sees a SW-fetch URL. But the **response** side is invisible:
`InterceptedHttpChannel` pumps the synthesized body straight to its listener and
**never fires `http-on-examine-response`**, so `onHeadersReceived` doesn't fire
and `filterResponseData` is never offered. That's the engine reason the app needs
per-site page-world injects to read SW-served bodies (the TikTok item_list JSON).

`0006` adds the one notification `nsHttpChannel` already makes, in
`InterceptedHttpChannel::OnStartRequest` just before `mListener->OnStartRequest`:
`gHttpHandler->OnExamineResponse(static_cast<nsIHttpChannel*>(this))`. That funnel
covers both the `respondWith` and pre-synthesized-body paths; the
reset-to-network fallthrough redirects to a *different* channel and never reaches
here, so no double-notification. **Caveat:** header visibility (`onHeadersReceived`)
is low-risk; `filterResponseData` over the synthesized stream is the higher-risk,
higher-value part (it's what lets the app read SW response bodies) and wants
on-device validation before any per-site inject is retired in its favour — the
patch *enables* that migration, it doesn't perform it. Cannot be done app-side.

## Storage event storm (`0013`)

On Android Gecko suspends a hidden tab (`dom.suspend_inactive.enabled`), but
`storage` events still reach it and run its script. A site that writes
localStorage from its `storage` listener then loops for ever between two of its
tabs. Seen on niconico (Dec 2026, Galaxy A42): 8,500 events a second, the shared
content process at 100 % CPU, the third niconico page stuck on about:blank.
Upstream has the same code up to 164.0a1; keyword searches of Bugzilla, GitHub
and the web (Dec 31 2026) found no report of it.

`0013`: past 100 localStorage events in a second a SUSPENDED window holds the
rest (a repeat once, 1024 / 1M characters at most) until it resumes or the storm
is over (5 s with no event, or a 5 s span with at most 100). Untouched: a
visible tab (outside its own alert() or sync XHR, which suspend it too), a tab
kept awake by media, a popup and its opener while one of them is on screen (a
group is suspended only as a whole), and a hidden tab below that rate: it must still answer another tab's question through storage. Do not
"simplify" it to dropping or parking every event of a suspended tab; that breaks
sites that share a session this way. Known limit: a question asked within 5 s of
such a burst waits for the next change, or for the tab to be shown.

Checked: the harness (decision + a model of the loop), and
`nsGlobalWindowInner.cpp` compiled against 162.0.2 (x86_64 Linux headers). **Not
yet run in a real engine.** After the next build, on a phone: two niconico tabs
plus a third (it must paint, and the content process go idle within seconds:
`top`), switching between them, and two example.com tabs where the hidden one
answers a `storage` question.

## WebAuthn → Credential Manager (the important patch)

GeckoView delegates WebAuthn to Google Play Services' FIDO2 **browser** API,
gated by a package+signing-cert allowlist Google doesn't grant indie forks
(Firedown's cert is rejected by `FidoBrowserApiChimeraService`). GeckoView also
has an **Android Credential Manager** path (`androidx.credentials`, **not**
allowlist-gated), guarded by `if (!BuildConfig.MOZILLA_OFFICIAL)` — false in an
official prebuilt AAR. `0001` forces that gate true so every WebAuthn op uses
Credential Manager and the user's passkey provider prompts. This is exactly why
the prebuilt-AAR route can't fix it (the constant is compiled in) and a source
build can. See the app repo's CLAUDE.md "passkey/WebAuthn" notes for the full
investigation (the GMS allowlist rejection, why reflection/prefs can't bypass it).

### What actually makes passkeys prompt (the full chain — don't stop at 0001)

Getting a provider prompt took FOUR things, not just `0001`. Learned on-device the
hard way (passkeys "should work" after `0001` but didn't):

1. **`0001` is effectively a NO-OP for our build.** In FF151 the only
   `if (!BuildConfig.MOZILLA_OFFICIAL)` gate is in `hasCredentialInGMS`, and for a
   **non-official** build (ours) `!MOZILLA_OFFICIAL` is *already* true — so the
   CredManager path is the default with or without `0001`. `0001` only matters for
   an official build (and is harmless to keep). Don't expect `0001` alone to "turn
   on" passkeys here; it doesn't change our routing.
2. **`0007`** — without it `WebAuthnTokenManager` can't even class-load (`<clinit>`
   GMS static field) → native SIGSEGV before any prompt. See the `0007` notes.
3. **The app must hold `CREDENTIAL_MANAGER_SET_ORIGIN`** (manifest).
   `WebAuthnCredentialManager.prepareGetAssertion`/`makeCredential` call
   `setOrigin(websiteOrigin)` to act on behalf of the page — a privileged op. With
   the permission absent, `setOrigin` throws `SecurityException`, which GeckoView
   **swallows** (`catch SecurityException → return null`) → null handle → no
   `getCredential()` → **provider never prompts** (symptom: the site shows "your
   device will ask for fingerprint…" then nothing; IronFox prompts on the same
   device because it declares the permission). Firedown's manifest now declares
   `CREDENTIAL_MANAGER_SET_ORIGIN` + `CREDENTIAL_MANAGER_QUERY_CANDIDATE_CREDENTIALS`
   (install-time, like Fenix/IronFox). This was the actual last blocker — an
   app-manifest fix, no engine change.
4. Device must be **API 34+** with a Credential Manager provider configured
   (`WebAuthnCredentialManager` hard-gates on `UPSIDE_DOWN_CAKE` +
   `FEATURE_CREDENTIALS`). On a provider-less / pre-34 device there is no prompt
   and (post-`0007`) no GMS fallback — by design.

### play-services-fido: gone entirely as of `0007` (was a load-only requirement)

History worth keeping: `0001` routes WebAuthn to Credential Manager at runtime, so
the GMS FIDO2 API is never *called* — but it did **not** remove
`WebAuthnTokenManager`'s compile-time *references* to GMS FIDO types. The killer was
the static field `SUPPORTED_ALGORITHMS = {EC2Algorithm…, RSAAlgorithm…}`: a static
initializer runs at `<clinit>`, so the class couldn't even **load** without
`play-services-fido` on the classpath — the first WebAuthn trigger
(accounts.google.com) threw `NoClassDefFoundError: …fido…Algorithm` in `<clinit>`,
the native caller didn't handle it, and libxul **SIGSEGV**'d (a native crash whose
real cause was a missing Java class — don't chase the native stack). The stopgap was
for the **app** to bundle `play-services-fido:21.2.0` link-only (classes present so
the class loads; CredManager still runs; no GMS called).

**`0007` removes the dependency for real** so the APK ships **zero Google FIDO
binary**: it makes `SUPPORTED_ALGORITHMS` lazy (no GMS at `<clinit>` → class loads)
and `if (true)`-guards the three GMS code paths that are actually *live* on a
non-official build — `webAuthnIsUserVerifyingPlatformAuthenticatorAvailable`
(always GMS; what accounts.google.com hits on load), and the `makeCredential`/
`getAssertion` **GMS fallbacks** the CredManager wrappers drop to. Everything else
GMS (`getRequestOptionsFor*`, `parseErrorResponse`, the GMS body of
`hasCredentialInGMS` [`0001` returns before it], `WebAuthnUtils.getTransportsForByte`)
is then reachable only from dead code; ART soft-fails dead methods that reference
absent classes, so the class still loads. `geckoview/build.gradle` flips
`play-services-fido` to `compileOnly` (compiles, not bundled/declared).

Net behaviour: WebAuthn is **Credential-Manager-only**; `isUVPAA` reports available
(sites offer passkeys, CredManager runs the ceremony); the GMS fallback — which
never worked for an indie fork anyway (the allowlist rejection `0001` exists for) —
returns `NOT_SUPPORTED_ERR` instead of crashing. **The app drops its
`play-services-fido` dep** (both sides must drop it — the app bundling it would put
the classes back in the APK). **Keep the app's `-dontwarn com.google.android.gms.
fido.**`/`.tasks.**`** though: GeckoView's `classes.jar` still *contains* the dead
methods referencing GMS, so the app's release R8 still sees the (now-absent)
references and would fail without the rule. Re-verify `0007`'s anchors on a Firefox
bump — `WebAuthnTokenManager.java` is the kind of file that drifts.

## Skip-bootstrap toolchain compensations (reuse-existing-SDK/NDK path)

Setting `ANDROID_SDK_ROOT`/`ANDROID_NDK_ROOT` in `config/build.env` (they also
honour exported `ANDROID_HOME`/`ANDROID_NDK_HOME`) makes `02-bootstrap.sh` **skip
`mach bootstrap`** and its multi-GB download. But bootstrap provisions the *whole*
toolchain, so reusing your own SDK/NDK means you must supply everything else.
`04-build.sh` injects the rest into each per-ABI mozconfig (all **gated on the
reuse path** — a normal `mach bootstrap` build is untouched: Mozilla clang+sysroot,
fetched wasi-sysroot, RLBox on). The full list, learned the hard way (each one was
a distinct configure/compile failure):

| bootstrap provides | reuse-path replacement (in `04-build.sh` unless noted) | symptom if missing |
|---|---|---|
| Android SDK/NDK | `--with-android-sdk` / `--with-android-ndk` | "You must install the Android platforms…" |
| target compiler | `CC`/`CXX` = the **NDK's** clang | system clang lacks Android `compiler-rt`/`libunwind` → link conftest fails |
| host compiler | `HOST_CC`/`HOST_CXX` = **system** clang | setting only `CC` makes host build tools (glslopt) use the NDK clang too |
| host sysroot | `--enable-bootstrap=+sysroot-x86_64-linux-gnu` (small fetch) | **glslopt vs new glibc** — see below |
| wasi-sysroot (RLBox) | `WASI_SYSROOT` → `--with-wasi-sysroot` + `WASM_CC`/`WASM_CXX`=system clang | "Cannot find wasi headers"; then wasm-ld can't find `libclang_rt.builtins-wasm32.a` (NDK clang has no wasm builtins; system clang + Arch `wasi-compiler-rt` does) |
| vendored JDK | `--with-java-bin-path` = `$JAVA_HOME`/Arch openjdk-17 | "Could not locate Java at ~/.mozbuild/jdk/…" |
| bundletool.jar | `02-bootstrap.sh` fetches it to `~/.mozbuild` (`BUNDLETOOL_VERSION`) | "You must install Bundletool" |
| Rust std targets | `04-build.sh` + `00-prereqs` `rustup target add` per ABI | "can't find crate for std" |
| host tools (llvm-objdump, cbindgen) | `00-prereqs-arch.sh` packages (`llvm`, `rust-cbindgen`) | "Cannot find llvm-objdump", missing cbindgen |

Still **manual** (version-pinned by Firefox, so we don't fetch blindly): the SDK
**platform** — `sdkmanager "platforms;android-37.2"` (FF158–162 pin compileSdk
major `37` + minor `2` + build-tools `37.0.0` in
`build/moz.configure/android-sdk.configure`; it was `android-37.1` on FF154–157,
`android-37.0` on FF153 and `android-36.1` on FF151, so re-check this string on
a milestone bump) — and the **NDK must be the exact version FF pins: r30 on
FF158–162** (r29 from FF151 through FF157 — the first NDK move in this repo's
history; `python/mozboot/mozboot/android.py` `NDK_VERSION`); configure validates
it. The Docker path is unaffected by either: `mach bootstrap` is idempotent and
provisions the newly pinned NDK + platform into `.docker-build/mozbuild` beside
the old ones. **The compileSdk minor bump DOES reach the app**: the AAR's
metadata demands consumers compile against ≥ 37.2, so the app's
`compileSdkMinor` must move from 1 to 2 (symptom otherwise: "requires libraries
and applications that depend on it to compile against version 37.2 or later").

### The big lesson: bleeding-edge distro glibc vs vendored C

The one issue that *isn't* about tool location: the vendored **`glsl-optimizer`**
(behind the `glslopt` host build crate) won't compile against a very new glibc —
glibc now declares C11/C23 `once_flag`/`call_once` (in `stdlib.h` /
`bits/types/once_flag.h`) that collide with glsl-optimizer's bundled `c11/threads`
shim (`typedef redefinition`, `static declaration of call_once follows
non-static`). It is **compiler-independent** (system clang hits it too), so
`HOST_CC` doesn't fix it. Mozilla's CI never sees it because it compiles host code
against a **pinned older-glibc sysroot**.

Things that were tried on the host and **did NOT work** (don't repeat them):
`HOST_CC`=system clang (host now used system clang — same error); and
`--enable-bootstrap[=+sysroot-x86_64-linux-gnu]` — configure accepts it, but the
host sysroot is **not propagated to cargo build-scripts** (cc-rs invokes
`/usr/bin/clang … -I…/dist/include` with `CFLAGS_<host>` that carries **no
`--sysroot`**), so glslopt still compiles against the system glibc. The reliable
fix is **`./build.sh docker`** — a stable-glibc container running the normal
bootstrap (see the Docker section). Patching the vendored glsl-optimizer was the
only no-container alternative and is fragile (more glibc conflicts downstream).

RLBox note: `WASI_SYSROOT` empty → `--without-wasm-sandboxed-libraries` (libs run
native, *faster* but un-sandboxed — sandboxing is a security feature, not a perf
one). Set it (Arch `wasi-libc` at `/usr/share/wasi-sysroot`, plus
`wasi-compiler-rt`) to keep RLBox.

## Building in Docker (the glibc fix — RECOMMENDED on Arch)

`./build.sh docker` (→ `docker/build-in-docker.sh`, image from `docker/Dockerfile`)
builds inside **Ubuntu 22.04** (stable, older glibc). This is the clean fix for the
glibc-vs-`glsl-optimizer` wall the host build hits, and it's reproducible. Key
design choices:

- **It runs the FULL `mach bootstrap` path, not the reuse path.** The container
  deliberately does *not* set `ANDROID_SDK_ROOT`/`ANDROID_NDK_ROOT`/`WASI_SYSROOT`,
  so bootstrap provisions **Mozilla's tested clang + host sysroot + wasi-sysroot +
  SDK + NDK + JDK**. glslopt compiles (Mozilla's older-glibc host sysroot), RLBox
  works (Mozilla's wasi), and none of the skip-bootstrap compensations are needed.
  So inside Docker the whole "supply your own toolchain" saga simply doesn't apply.
- **Caches are host-owned bind mounts under `.docker-build/`** (gitignored):
  `gecko/` (the checkout), `mozbuild/` (toolchain + SDK/NDK), `cargo/`. Re-runs are
  incremental; nothing huge re-downloads. The image's `builder` user is created with
  the host UID/GID (`--build-arg`) so those mounts stay writable both sides.
- **The AAR publishes to the host's `~/.m2`** (mounted in), so the firedown **app**
  build still runs on the host (gradle/Java don't care about glibc) and resolves it
  via `mavenLocal()` — `./build.sh sync` as usual.
- Pass stages through: `./build.sh docker` = `all`; `./build.sh docker build` runs a
  single stage in the container.
- **Memory, not cores, bounds the build (Dec 2026 OOM).** The old fixed
  `BUILD_JOBS=16` ran 15 clang++ (~3 GB each on unified sources) beside the
  gkrust link (one rustc, ~18 GB) and exhausted a 64 GB / 32-thread box,
  desktop included. Two guards now: the container runs with
  `--memory=<cap> --memory-swap=<cap>` (default host RAM − 16 GiB, 46g on
  64 GB; `DOCKER_MEMORY=40g` or `=none`), so an overrun is OOM-killed inside
  it and the build just fails and re-runs incrementally; and with
  `BUILD_JOBS` empty (the default) `04-build.sh` sizes `-j`/`CARGO_BUILD_JOBS`
  from that cap, read back from the container's cgroup (host build: RAM −
  8 GiB): `(budget − 20 GiB) / 3 GiB`, within 2..nproc, so 8 on that box. A
  pinned `BUILD_JOBS` still wins. If it OOMs again, lower `BUILD_JOBS` first;
  the per-job 3 GB and the 20 GB rustc reserve are the knobs in
  `04-build.sh`.

Our app-facing mozconfig choices (version pin, `--enable-strip`, telemetry/DRM
prefs, patches `0001`–`0003`, `BUILD_JOBS`) all still apply inside the container —
only the *toolchain-acquisition* differs (bootstrap vs reuse).

## Why the build is LOCAL-ONLY (hosted CI evaluated and rejected, Aug 2026)

Don't re-open this without new information — it was measured, not guessed. A
GitHub Actions probe (four runs, `build-cost-probe.yml`, since removed) got as far
as configure on a hosted runner and never compiled a line. The blockers, in order
of how hard they are to move:

- **This repo is private and on a personal account, so it gets 2-core runners.**
  GitHub's larger runners are an *organization* feature (Team / Enterprise Cloud) —
  **no personal-account plan unlocks them**, Pro included. 2 vCPU against the build
  box's 32 threads is ~16x, i.e. hours per ABI against a **6-hour hard job cap**.
- **Disk.** Hosted runners guarantee ~14 GB free on `/`, and the SKU we get has NO
  separate `/mnt` temp disk (both mounts report `/dev/root`). Even after deleting
  the preinstalled toolchains (~26 GB reclaimed) and bootstrap's emulator +
  system images (~8-10 GB it provisions for *running* tests), one objdir barely
  fits. Two objdirs plus the fat pass — which needs every ABI on ONE machine —
  do not.
- **Nothing caches.** `actions/cache` tops out at 10 GB, below the ~6 GB toolchain
  *or* the 5.8 GB source tree. Every hosted run is a clean build, so a buildid-only
  re-pin costs the same as a milestone bump. Locally that same bump is an
  incremental relink.
- The runner image also actively fights this build: it presets
  `ANDROID_HOME`/`ANDROID_NDK_HOME` (which `config/build.env` honours → silently
  takes the reuse-SDK path with an NDK Firefox doesn't pin) and ships a Rust that
  bootstrap "upgrades" rather than replaces, after which configure dies with
  `Don't know how to translate x86_64-pc-linux-gnu for rustc`.

Paying doesn't fix the economics: an org on Team plus 16-32 vCPU larger runners is
**~$11-21 per full build** (billed per job-minute, no included-minutes allowance),
and GitLab's 2xlarge — the 32 vCPU/128 GB/200 GB machine IronFox uses — carries a
**12x compute-minute cost factor**, i.e. ~$24 per build on Premium. The one free
option is **GitLab for Open Source** (free Ultimate + 50,000 compute minutes, which
is how IronFox does exactly this build), and it requires the project to be public,
OSI-licensed and non-commercial.

If scheduled/triggered builds are ever wanted, the answer is a **self-hosted
runner on the build box** — free on both GitHub and GitLab, keeps the
`.docker-build/*` caches warm, no job cap, and it runs the same `./build.sh docker`
documented above. Registering it needs repo-admin hands on the machine.

Kept from that experiment because they're useful locally: `ANDROID_TARGETS` and
`BUILD_JOBS` are overridable from the environment (and forwarded into the
container), and `04-build.sh` skips the fat pass when only one ABI is requested.

## Build / publish mechanics

- **Phase 1 (per ABI):** `mach build` cross-compiles Gecko (C++/Rust) for each
  triple in `ANDROID_TARGETS` into its own objdir; the heavy first-time step.
  Then `./mach gradle geckoview:assembleRelease` yields a per-ABI
  `geckoview*-release.aar`. **GeckoView dropped the
  `withGeckoBinaries`/`withoutGeckoBinaries` product flavors** — binaries are now
  configured onto the plain `release` variant, so the old
  `assembleWithGeckoBinariesRelease` task and the `…-withGeckoBinaries-release.aar`
  name are **gone** (symptom: gradle "task not found"). Tasks/AAR are now just
  `…Release` / `geckoview*-release.aar`.
- **Phase 2 — SKIPPED when `ANDROID_TARGETS` names ONE ABI** (not the default;
  see `config/build.env`). With one target there is nothing to
  merge, so `04-build.sh` publishes phase 1's own AAR (its objdir has a compile
  environment, and `$MOZCONFIG` still points at it) and skips everything below:
  no second objdir, no `--disable-compile-environment` mozconfig, no host-tool
  overrides, and no gradle configuration-cache collision between
  `objdir-gv-<abi>` and `objdir-gv-fat`. The publish + `.aar` install + POM
  packaging rewrite + dependency injection are shared by both paths. Everything
  that follows applies only when `ANDROID_TARGETS` names MORE than one ABI.
- **Phase 2 (fat-AAR), multi-ABI only:** a `--disable-compile-environment` pass
  (repackage only,
  fast) with `MOZ_ANDROID_FAT_AAR_ARCHITECTURES` + `MOZ_ANDROID_FAT_AAR_<ABI>`
  combines the per-ABI AARs and publishes via `./mach gradle
  geckoview:publishReleasePublicationToMavenLocal` (publication is named after the
  variant, `release`). **FF153 note:** upstream reworked geckoview publishing to
  **debug-only** (`android.publishing { singleVariant('debug') }` + a lone
  `create('debug', …)`), which **deletes** the `release` publication and its
  `publishReleasePublicationToMavenLocal` task — symptom on 152→153: the compile +
  `GeckoView version = 153.0.<buildid>` succeed, then this publish step alone dies
  with "task 'publishReleasePublicationToMavenLocal' not found in project
  ':geckoview'." **Patch `0009` restores** a POM-only `release` publication so the
  task exists again and behaves exactly as below (POM + sources + javadoc, no main
  `.aar`, no `.module`) — the whole three-step dance is unchanged by it. A
  mavenLocal publish carries the **POM with transitive deps** (a bare `.aar` in
  `app/libs` would miss them). **The `.aar` install is a THREE-STEP dance — the
  publish task alone does NOT produce a usable artifact:**
  1. `./mach gradle geckoview:assembleRelease` — builds the fat release AAR
     (`objdir-gv-fat/gradle/build/.../outputs/aar/geckoview-release.aar`); this is
     the pass where `MOZ_ANDROID_FAT_AAR_ARCHITECTURES` merges every ABI's native
     libs. The phase-2 `./mach build` only drives the DEBUG variant
     (`bundleDebugAar` + `publishDebugPublicationToMavenRepository`), so release
     must be assembled explicitly, exactly as phase 1 does per-ABI.
  2. `./mach gradle geckoview:publishReleasePublicationToMavenLocal` — writes the
     POM + sources/javadoc jars and creates the `~/.m2` GAV dir.
  3. **`cp` the assembled AAR into `~/.m2` beside that POM** (as
     `<artifactId>-<version>.aar`) **AND rewrite the POM's
     `<packaging>pom</packaging>` → `<packaging>aar</packaging>`.** BOTH are
     required: GeckoView's `release` MavenPublication has **no `bundleReleaseAar`
     dependency**, so the publish installs only the POM + sources + javadoc —
     **never the `.aar`** (verified in the build log: the publish task graph lists
     `generatePomFileForReleasePublication`/`sourcesJarRelease`/`javadocJarRelease`
     and no AAR task). And because no main artifact was attached, maven-publish
     stamps the POM `<packaging>pom</packaging>` — so even with the `.aar` on disk,
     gradle treats the module as **metadata-only** and never resolves it (consumer:
     `package org.mozilla.geckoview does not exist`, despite a 164 MB AAR sitting
     right there). The `sed` to `aar` makes gradle resolve `<artifactId>-<ver>.aar`
     as the main artifact (AGP registers the `aar` type; no `.module` is produced,
     so the POM is authoritative; mavenLocal needs no checksums). Without BOTH the
     app can't resolve `org.mozilla.geckoview` (and falls through to Mozilla's
     Maven, or fails loudly under the app's `exclusiveContent` pin). Don't "fix"
     this by re-running assemble — assembling works; the *publication* just omits
     the artifact and mislabels the packaging. `04-build.sh` reads the artifactId
     from the POM gradle wrote (don't hardcode `geckoview-default` — it changes
     with channel/lite). Verify
     with `unzip -l <aar> | grep classes.jar` after the build.
  3b. **The fat merge must be FED our per-ABI builds, or it downloads
     Mozilla's.** The merge is a make rule in Gecko's top `Makefile.in`
     (`recurse_android-fat-aar-artifact` → `fat_aar.py`). It reads one input per
     ABI from the MAKE variables `MOZ_ANDROID_FAT_AAR_<ABI>`, each a Maven zip
     holding the AAR at `org/mozilla/geckoview/**/geckoview-*.aar` (the
     `target.maven.zip` Mozilla CI's per-arch builds publish). Until 2026-11 the
     script set those variables only as mozconfig `export`s, which reach
     configure and NOT that rule; with the variable empty, `fat_aar.py` silently
     runs `mach artifact install --job android-<arch>-opt` and **downloads
     Mozilla's CI build of that ABI** into `objdir-gv-fat/dist/fat-aar/input/`.
     So every fat AAR built before then carried Mozilla's native code (libxul,
     and the prefs in `omni.ja`) under our Java: the Java patches shipped, the
     native ones (0003–0006, 0010) did not, while About still showed our build
     id (it comes from the Java `BuildConfig`). Found on 0010: compiled into both
     per-ABI `libxul.so`, absent from the fat AAR, the same "wrong" hash on two
     clean rebuilds, and `dist/fat-aar/input/<abi>/target.maven.zip` present.
     Now `04-build.sh` wraps each per-ABI release AAR in a Maven-layout zip
     (`objdir-gv-fat-inputs/<abi>/target.maven.zip`), exports the variables in
     the shell that runs `./mach build`, clears `dist/fat-aar` and `gradle/build`
     first, fails if `dist/fat-aar/input` exists afterwards (a download
     happened), and requires every ABI's `jni/<abi>/libxul.so` in the fat AAR to
     match phase 1's per-ABI AAR byte for byte. To check any AAR for a patch by
     hand: `unzip -p <aar> jni/arm64-v8a/libxul.so | strings | grep -c "<a log
     string the patch adds>"`.
  4. **Inject GeckoView's transitive runtime deps into the POM** (`<dependencies>`)
     — the publish wrote an EMPTY `<dependencies>`, so unlike Mozilla's POM ours
     gives consumers nothing; every dep the app lacks otherwise has to be hand-pinned
     and a Firefox bump silently adds new ones (we hit androidx.core, snakeyaml,
     media3-exoplayer-hls one crash at a time). `04-build.sh` injects a curated set,
     reading versions from gecko's `gradle/libs.versions.toml` (self-updating),
     idempotent + fail-loud. **Curated, NOT the full official list:** the **androidx
     set (annotation/collection/core/lifecycle) + media3 set + snakeyaml**. EXCLUDED on
     purpose: `play-services-fido` (0007 removed it — would re-add the Google FIDO
     binary) and `exoplayer2` (not in lite). **The androidx set is a compileSdk-gated
     decision:** GeckoView 151's catalog pins androidx NEWER than older Android SDKs
     (`androidx.core 1.18.0` needs compileSdk 36.1; `lifecycle 2.10.0` drags core up),
     and gradle resolves a version conflict to the HIGHEST, so these win over any older
     app pin. That was UNSAFE while the app was compileSdk 36 (it would reintroduce the
     "requires compileSdk 36.1/37" AAR-metadata error) — so androidx was excluded then.
     The app is now **compileSdk 37**, which satisfies core 1.18.0 / lifecycle 2.10.0,
     so the full set is injected and the app can drop its hand-pins. **CAUTION: if the
     app ever reverts to compileSdk 36, re-exclude androidx here** (highest-wins would
     bring back the metadata error). After this the app may drop its `androidx.core` +
     `snakeyaml` + `media3-exoplayer-hls` pins (the POM supplies them); it KEEPS its
     `media3-exoplayer` / `media3-ui` pins (its own player aligns those to 1.10.1).
     Re-verify the `WANT` list vs `geckoview/build.gradle` on a bump.

  **This phase does NOT use
  the mozconfig template** — `--disable-compile-environment` makes configure reject
  the template's compile-only flags (`--disable-rust-tests`, `--enable-strip`, …,
  "not available in this configuration"), so `04-build.sh` writes a MINIMAL
  mozconfig: application + release + **`--enable-geckoview-lite`** (required here
  too, or the fat-AAR publishes `geckoview-omni`) + the fat-AAR inputs. The version
  pin rides along via the exported `MOZ_BUILD_DATE`. It ALSO needs the
  host tools `embedded-uniffi-bindgen` + `nimbus-fml` — a
  `--disable-compile-environment` Android pass *uses* them to assemble but can't
  *build* them, so configure's `check_host_bin_prog` errors ("Cannot find
  embedded-uniffi-bindgen"). `04-build.sh` sets `EMBEDDED_UNIFFI_BINDGEN` /
  `NIMBUS_FML` env overrides pointing at the copies **phase 1 built** in
  `<per-ABI objdir>/dist/host/bin/` (they're host tools → arch-independent, either
  objdir's copy works; same tools Mozilla CI fetches for its fat-AAR task).
  **FF155 trap:** `nimbus-fml` is still a plain `HOST_RUST_PROGRAMS` entry and
  falls out of a normal `./mach build`, but `embedded-uniffi-bindgen` was rewritten
  to `HostRustProgram(..., output_category="uniffi-target")`. An `output_category`
  marks the program **non-default** (the backend emits `uniffi-target:: <program>`
  + `MOZBUILD_NON_DEFAULT_TARGETS`), so the default phase-1 build silently stops
  producing it — symptom: phase 1 succeeds, then the fat-AAR configure dies on
  "Cannot find embedded-uniffi-bindgen", with only uniffi *libraries* (`.rlib`) in
  the objdir and no binary. Phase 1 therefore requests the category explicitly:
  `./mach build services/app-services-tools/embedded-uniffi-bindgen/uniffi-target`
  (the build system's own `<relobjdir>/<output_category>` target, which mach
  resolves to `make -C <that dir> uniffi-target`), then fails loudly if the binary
  still isn't in `dist/host/bin/`. Re-check that `moz.build` on a milestone bump.
- **Quick single-ABI test:** `./build.sh publish-abi <triple>` (e.g.
  `./build.sh docker publish-abi aarch64-linux-android`) publishes ONE already-built
  per-ABI AAR to mavenLocal, skipping the fat-AAR entirely — it reuses that ABI's
  compile-environment objdir (so the host tools are present) and is ideal for
  testing on a matching device/emulator before the multi-ABI artifact is ready.
- The published **artifactId** must be **`geckoview`** (what the app depends on /
  what we pulled from Mozilla's Maven). `computeArtifactId` appends `-omni` UNLESS
  `MOZ_ANDROID_GECKOVIEW_LITE` — so the mozconfig sets **`--enable-geckoview-lite`**
  to get `geckoview` (without it you'd publish `geckoview-omni` and the app
  wouldn't resolve). `05-sync-to-app.sh` still detects whatever was published from
  `~/.m2` rather than hardcoding, and prints/edits the app's `settings.gradle`
  (`mavenLocal()`) + `app/build.gradle` (the geckoview line).

## Shipping the AAR — `./build.sh publish` (GitHub Releases)

The built AAR lives in `~/.m2` (mavenLocal) and used to live ONLY there, on
the build box; the app's `exclusiveContent { mavenLocal() }` pin meant no other
machine could build the app. `./build.sh publish` (`scripts/06-publish-release.sh`)
tars the published GAV directory — `org/mozilla/geckoview/<artifactId>/
<GECKOVIEW_VERSION>/` (aar, the packaging-rewritten + deps-injected POM, sources
and javadoc jars), paths relative to `org/mozilla/geckoview` — and uploads it
as a Release tagged **`geckoview-<version>`** with a `.sha256`. The app's
`scripts/fetch-prebuilts.sh` (run from its `settings.gradle` on every sync)
extracts it straight into the same `~/.m2` path when the pinned version
(`firedown.geckoviewVersion` in firedown's `gradle.properties`) is missing —
byte-for-byte what 04-build.sh would have installed, so the app cannot tell a
fetched GeckoView from a locally built one. Checklist: firedown's
`docs/NEW-MACHINE.md`.

- **One string names everything**: the Maven version = `GECKOVIEW_VERSION`
  here = the release tag minus `geckoview-` = the app pin. Nothing to keep in
  step; `./build.sh bump` already moves the first.
- **A coordinate is published ONCE.** The script refuses when the release
  exists: a different AAR under the same version would silently diverge from
  what other machines already hold. Any rebuild that should ship gets a new
  `GECKOVIEW_BUILD_DATE` (`./build.sh bump <milestone>.<newbuildid>`), even on
  the same Firefox tag.
- **Which buildid: Mozilla's own, so our version reads as the upstream one.**
  Bump with the buildid of Mozilla's official build of that tag (it starts
  anywhere from ~20 s to ~30 min after the tag's commit — 160.0: 29 min,
  158.0: 23 min; buildhub.moz.tools lists it), never a
  hand-picked round time. Then `159.0.20261102144711` here *is* upstream
  159.0.1 plus our patches, with nothing to look up. **Only exception — a
  corrective rebuild of a tag whose upstream buildid we already published:**
  use that buildid **+1 second** (`…144711` → `…144712`, then `…144713`), so
  the version still sorts right after and visibly derives from upstream. Why:
  159.0.1 shipped as `159.0.20261102144711` with Mozilla's downloaded libxul
  (the fat-merge bug), so the fix had to ship under another number, and the
  hand-picked `159.0.20261105170000` it got looked unrelated to upstream.
  **A buildid days after the `FIREFOX_` tag is usually an Android-only
  respin**, tagged `FIREFOX-ANDROID_<v>_BUILD<n>` / `FIREFOX-ANDROID_<v>_RELEASE`
  (no matching `FIREFOX_` tag moves). 162.0: `FIREFOX_162_0_RELEASE` was
  committed 2026-12-02 18:41, but the shipped GeckoView is `…20261204170453`,
  built from `FIREFOX-ANDROID_162_0_BUILD2` (37 s after its commit). List them
  with `git ls-remote --tags <firefox> 'refs/tags/FIREFOX-ANDROID_<v>*'` and
  `git diff --stat` the two tags: if only `mobile/android/fenix|focus|
  android-components` moved (162.0: one Fenix onboarding file), the
  `FIREFOX_` tag `bump` derives builds the identical GeckoView, so keep it and
  just take the respin's buildid. If the respin touches GeckoView or Gecko
  code, the build must use the `FIREFOX-ANDROID_` tag, which `bump` can't
  pin yet (it always derives `FIREFOX_<v>_RELEASE`): add a tag override first.
- It refuses the two half-installed states the publish mechanics above
  describe (no `.aar` beside the POM; `<packaging>pom</packaging>`), warns on
  an empty `<dependencies>` and on a dirty tree (the git tag records the patch
  set at HEAD), and needs `GECKOVIEW_BUILD_DATE` pinned — a wall-clock version
  is unreferenceable. `--package-only` writes `dist/` without tagging/uploading.
- Why Releases: the AAR is ~165 MB. LFS keeps every revision in every clone
  and meters private-repo bandwidth; GitHub Packages' free private tier holds
  ~3 of them; a Release asset is free, unmetered, 2 GB, and `gh` carries the
  private-repo login on both ends.

## After changing a patch / bumping the version

- **Bumping the version is one command: `./build.sh bump <coordinate>`** (e.g.
  `./build.sh bump 152.0.20260612001812`, or `./build.sh bump 153.0 <buildid>`,
  or `./build.sh bump 153.0` to keep the current buildid pin). It rewrites
  `config/build.env`'s `FIREFOX_VERSION` + `FIREFOX_TAG` (derived as
  `FIREFOX_<milestone>_RELEASE`) + `GECKOVIEW_BUILD_DATE`, AND invalidates the two
  pieces of stale state a bump silently makes wrong (see the 151→152 saga): every
  source checkout whose milestone differs from the new one — **both** the host
  top-level `gecko/` AND the Docker flow's `.docker-build/gecko` (separate trees,
  the trap) — so fetch re-clones, plus the published `~/.m2` geckoview entry so
  `sync` can't read back the old coordinate. Toolchain caches
  (`.docker-build/mozbuild`, `cargo-*`) are left intact. After it, just
  `./build.sh docker` (or `all`) + `./build.sh sync`.
- **The Docker build compiles a DIFFERENT tree than the host.**
  `docker/build-in-docker.sh` mounts `.docker-build/gecko` over
  `/work/src/gecko`, so `./build.sh docker …` fetches/patches/builds
  `.docker-build/gecko`, NOT the host top-level `gecko/` that a bare
  `./build.sh patch` touches. Don't patch one and build the other. `bump` clears
  both; if you bump by hand, run the fetch/patch stages **inside** Docker
  (`./build.sh docker fetch patch build`) so they hit the tree Docker compiles.
- To bump by hand instead: set `FIREFOX_VERSION`/`FIREFOX_TAG` in
  `config/build.env`, then `rm -rf` the stale checkout(s); `01-fetch-source.sh`
  now **fails loudly** if a non-empty `$GECKO_SRC` doesn't match `FIREFOX_VERSION`
  (a shallow tag clone can't be retargeted in place), so it won't silently build
  the old version.
- Re-run `./build.sh patch` and confirm each applier reports `[ok]` (not an
  anchor error). Re-running is idempotent (`[skip]` once markers are present).
- Rebuild, re-`sync`, then `./build.sh publish` and pin the new version in the
  app's `gradle.properties` (`firedown.geckoviewVersion`) so other machines
  fetch it. Revert the app's experimental microG `play-services-fido` swap (the
  source build supersedes it).

### Pinning the GeckoView version (`MOZ_BUILD_DATE`)

The published Maven coordinate is `<milestone>.<buildid>`, e.g.
`151.0.20260601110758`. **The "milestone" in the coordinate is only the
major.minor of `MOZ_APP_VERSION`**: the root `build.gradle`'s
`getVersionNumber()` splits `MOZ_APP_VERSION` on `.` and keeps parts `[0]`
and `[1]` before appending the buildid. (`config/milestone.txt` is NOT where
this comes from — on 159.0.1 it reads `159.0.1`; the truncation happens in
gradle.) So a **dot release publishes under the SAME major.minor**:
Firefox 158.0.1 source publishes `158.0.<buildid>`, never `158.0.1.<buildid>`.
The coordinate cannot distinguish 158.0 from 158.0.1; only the buildid can.
`config/build.env` therefore derives `GECKOVIEW_VERSION` from
`FIREFOX_VERSION` reduced to major.minor (`GECKOVIEW_MILESTONE`), while
`FIREFOX_VERSION`/`FIREFOX_TAG` keep the full dot-release string so fetch pulls
the right tag. Learned on 158.0.1: deriving the coordinate from
`FIREFOX_VERSION` made the POM-install step look under `158.0.1.<buildid>` while
gradle had published `158.0.<buildid>` — "no published POM found", and `sync`
reported a mismatch. To build a dot release: `./build.sh bump 158.0.1 <buildid>`
(tag → `FIREFOX_158_0_1_RELEASE`, coordinate → `158.0.<buildid>`). The buildid is
normally the build's wall clock (non-reproducible). `config/build.env`'s
`GECKOVIEW_BUILD_DATE` (14-digit `YYYYMMDDHHMMSS`) pins it — `04-build.sh`
exports it as `MOZ_BUILD_DATE` for **every** mach build (each per-ABI pass *and*
the fat-AAR repackage) so all artifacts agree on the version, and `05-sync`
warns if the published version doesn't match `GECKOVIEW_VERSION`. This is the
coordinate the app's `app/build.gradle` `geckoviewVersion` must reference.
Pinning only changes the version **label** — to ship newer engine code you must
also bump `FIREFOX_VERSION`/`FIREFOX_TAG`. ABIs (`ANDROID_TARGETS`) are
arm64-v8a + x86_64 (`aarch64-linux-android x86_64-linux-android`); narrowing to
one target skips the fat pass automatically.

**Bumping the pin against EXISTING objdirs (learned the hard way):** exporting
`MOZ_BUILD_DATE` is NOT enough on an incremental rebuild — outside Mozilla
automation `<objdir>/buildid.h` is not regenerated (the generated-file stub
isn't FORCEd and the env var isn't a tracked input), and gradle reads
`buildid.h` for the version. Symptom: `GeckoView version = 151.0.<old>` in the
gradle log, the publish lands under the old coordinate, and the POM-install
step fails loudly on the missing new-version dir. `04-build.sh`'s
`refresh_buildid` handles it: before each mach build (per-ABI AND fat) it
deletes the objdir's `buildid.h`(+stub) whenever it doesn't carry the pin, so
the build restamps it — per-ABI too, since the Java `BuildConfig` buildid (fat
gradle) and each ABI's libxul-embedded buildid must agree. No-op when already
pinned; a pin change costs one libxul relink per ABI.

**Bumping the MILESTONE against EXISTING objdirs (the 151→152 trap):** the
coordinate is `<milestone>.<buildid>` and the milestone has the *same* staleness
trap as the buildid, one level up. The milestone (`MOZ_APP_VERSION` /
`MOZILLA_VERSION`) is derived by **configure** from the source version files that
`FIREFOX_VERSION` selects, baked into `<objdir>/config.status` **once**, and the
gradle plugin reads it back from there — it is NOT re-derived from source per
build. So bumping `FIREFOX_VERSION`/`FIREFOX_TAG` and re-fetching the new tag
**in place** (which rewrites the source files but leaves the untracked objdirs)
keeps the OLD milestone: gradle assembles/publishes `<old-milestone>.<newbuildid>`
and the POM-install step fails loudly on the missing `<new-milestone>.*` dir.
Symptom seen on 151→152: `GeckoView version = 151.0.<newbuildid>` even though the
source was 152 (the `0006` patch anchor had already moved to its 152 `nsCOMPtr`
shape — proof the tree was 152). Unlike the buildid (an env var, untracked), the
version IS a tracked configure input, so the cure is to force a **reconfigure**:
`04-build.sh`'s `refresh_configure` deletes a stale objdir's `config.status`
before each mach build (per-ABI AND fat) whenever its recorded version doesn't
match `FIREFOX_VERSION`, so mach reconfigures and cascades the new version into the
generated files + one libxul relink. No-op when already current. (If a major bump
also crosses a `CLOBBER` boundary, the reconfigure-triggered build demands a full
clobber loudly — also correct. Manual recovery for an already-stale objdir:
`rm -f gecko/objdir-gv-*/config.status` and clear the stale
`~/.m2/repository/org/mozilla/geckoview` entry before rebuilding.)

### UTC timezone spoofing is an app toggle, not a build patch

IronFox spoofs the timezone to UTC with a code patch (a custom bool pref read in
`nsRFPService.cpp` that forces `RFPTarget::JSDateTimeUTC`). Firedown needs none
of that: FPP is already on, so `JSDateTimeUTC` is a stock target the app flips at
runtime via `privacy.fingerprintingProtection.overrides` (`+JSDateTimeUTC` on,
clear/`-JSDateTimeUTC` off). It's additive to and independent of the per-site
`granularOverrides` used to scope CanvasRandomization to tiktok.com. Default OFF
(UTC clocks confuse calendar sites; it's a user choice). See the comment block in
`firedown/prefs/firedown-geckoview.js`. Don't add a code patch for this.

## Conventions

- Don't commit the Gecko source tree or build outputs (`.gitignore`).
- Keep appliers idempotent and marker-gated; prefer appending prefs or a precise
  anchored edit over fragile context-diff `.patch` files.
- Develop on `main` (the canonical branch); open a PR only when asked.
- Match the surrounding comment density — explain *why* (including dead-ends),
  same as the other two repos.

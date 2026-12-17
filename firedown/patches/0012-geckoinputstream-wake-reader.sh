#!/usr/bin/env bash
# 0012 — Let close() and an interrupt release a reader blocked in
#        GeckoInputStream.read().
#
# WHY: GeckoInputStream (the InputStream behind WebResponse.body, e.g. a file
# the browser hands to the embedder through onExternalResponse) blocks a
# reader in read() with
#
#     while (!mEOF && mBuffers.size() == 0) { ... wait(mReadTimeout); }
#
# and nothing but the NEXT BUFFER, EOF or the read timeout ends that wait:
#   - close() sets mClosed but neither calls notifyAll() nor is mClosed checked
#     by the loop, so closing the stream from another thread does not wake the
#     reader;
#   - an InterruptedException from wait() is caught and dropped, so the
#     thread's interrupt is swallowed and the loop waits on.
# WebResponse gives every body a 30 s read timeout (DEFAULT_READ_TIMEOUT_MS),
# so a stalled request holds the reader up to ~30 s, and up to ~60 s when an
# interrupt arrives (the swallowed interrupt restarts the full wait); with a
# timeout of 0 it would wait forever. Firedown cancels a download from
# another thread (the user's Delete / Finish, which also interrupts the
# thread): for a direct file download that measured ~0.9 s on a device with
# data flowing, and up to the timeout on a stalled server.
#
# Why a patch and not app-side: the class is package-private, and the only
# calls that wake the reader (sendEof / sendError) are Gecko's own JNI entry
# points (abort exception mode, called from OnStopRequest), which throw on a
# second EOF — forcing one from the app could abort the process. The one
# app-side alternative is to poll: a short WebResponse read timeout, catch
# IOException("Timed out") by its MESSAGE, check the stop flag, read again
# (the stream stays usable after a timeout), and keep an own stall deadline.
# It works but rests on matching an exception message; the patch gives the
# stream the standard java.io behaviour instead.
#
# Behaviour change for embedders that interrupt their reader: the interrupt
# now ends the read with InterruptedIOException (stock swallowed it and
# cleared the flag). Firedown's engine interrupts on Delete/Finish/timeout
# after sealing the task, so it only changes the log line there; a STRAY
# interrupt now fails a Gecko-stream download like every other strategy.
# Inside GeckoView the other reader is HttpChannelDataSource (HLS via
# media3), whose loader cancels by interrupting: that cancel now takes
# effect at once, the same InterruptedIOException DefaultHttpDataSource
# throws.
#
# FIX (standard java.io semantics):
#   - close() calls notifyAll();
#   - the wait loop re-checks mClosed (→ IOException "Stream is closed");
#   - an interrupt keeps the thread's interrupt status and throws
#     InterruptedIOException instead of being swallowed.
# Data, EOF, sendError, the read timeout and appendBuffer after close behave
# exactly as before.
#
# Idempotent + marker-gated. Fails LOUDLY if an anchor moved.
set -euo pipefail

SRC="${1:?usage: 0012-geckoinputstream-wake-reader.sh <gecko-src-root>}"
F="$SRC/mobile/android/geckoview/src/main/java/org/mozilla/geckoview/GeckoInputStream.java"
MARKER="FIREDOWN-GIS-WAKE"

if [ ! -f "$F" ]; then
  echo "ERROR(0012): $F not found — source layout changed for this version." >&2
  exit 1
fi
if grep -q "$MARKER" "$F"; then
  echo "[skip] 0012 GeckoInputStream wake-reader already applied"
  exit 0
fi

python3 - "$F" "$MARKER" <<'PY'
import sys
path, marker = sys.argv[1], sys.argv[2]
src = open(path, encoding="utf-8").read()

def replace_once(anchor, replacement, what):
    global src
    if anchor not in src:
        sys.stderr.write(
            "ERROR(0012): anchor for %s not found in GeckoInputStream.java — "
            "the code moved; inspect it and update this script.\n" % what)
        sys.exit(1)
    if src.count(anchor) != 1:
        sys.stderr.write(
            "ERROR(0012): anchor for %s is not unique in GeckoInputStream.java "
            "— tighten the anchor.\n" % what)
        sys.exit(1)
    src = src.replace(anchor, replacement, 1)

# ── 1. import ─────────────────────────────────────────────────────────────────
replace_once(
    "import java.io.InputStream;\n",
    "import java.io.InputStream;\n"
    "import java.io.InterruptedIOException;\n",
    "java.io imports")

# ── 2. close() wakes a blocked reader ─────────────────────────────────────────
replace_once(
    "  public synchronized void close() throws IOException {\n"
    "    super.close();\n"
    "    mClosed = true;\n",
    "  public synchronized void close() throws IOException {\n"
    "    super.close();\n"
    "    mClosed = true;\n"
    "    // %s: wake a reader blocked in read(). close() is how another\n" % marker
    + "    // thread cancels a read in progress; without this the reader waits for\n"
      "    // the next buffer, EOF or the read timeout (a stalled request: forever).\n"
      "    notifyAll();\n",
    "close()")

# ── 3. the wait loop re-checks mClosed ────────────────────────────────────────
replace_once(
    "    while (!mEOF && mBuffers.size() == 0) {\n"
    "      if (mReadTimeout > 0 && (System.currentTimeMillis() - startTime) >= mReadTimeout) {\n",
    "    while (!mEOF && mBuffers.size() == 0) {\n"
    "      // %s: closed (by another thread) while this read waited.\n" % marker
    + "      ensureNotClosed();\n"
      "\n"
      "      if (mReadTimeout > 0 && (System.currentTimeMillis() - startTime) >= mReadTimeout) {\n",
    "read() wait loop")

# ── 4. the interrupt is honoured, not swallowed ───────────────────────────────
replace_once(
    "      try {\n"
    "        wait(mReadTimeout);\n"
    "      } catch (final InterruptedException e) {\n"
    "      }\n",
    "      try {\n"
    "        wait(mReadTimeout);\n"
    "      } catch (final InterruptedException e) {\n"
    "        // %s: honour the interrupt like any blocking java.io read:\n" % marker
    + "        // keep the thread's interrupt status and give up, instead of\n"
      "        // swallowing it and waiting on.\n"
      "        Thread.currentThread().interrupt();\n"
      "        throw new InterruptedIOException(\"Interrupted while waiting for data\");\n"
      "      }\n",
    "read() InterruptedException")

open(path, "w", encoding="utf-8").write(src)
PY

grep -q "$MARKER" "$F" || { echo "ERROR(0012): marker missing after edit." >&2; exit 1; }
echo "[ok] 0012 GeckoInputStream: close() and interrupts release a blocked read()"

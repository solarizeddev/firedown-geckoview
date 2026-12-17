package org.mozilla.geckoview;

import java.io.BufferedInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Pins patch 0012 (FIREDOWN-GIS-WAKE): a reader blocked in GeckoInputStream.read()
 * is released by close() and by an interrupt from another thread, and nothing
 * else about the stream changes (data, EOF, sendError, the read timeout, Gecko's
 * callbacks after a close).
 *
 * Checks tagged WAKE are the ones the patch exists for: they FAIL on the stock
 * class. `run.sh` runs this twice — against the patched class (everything must
 * pass) and against the stock class with the argument "stock" (every WAKE check
 * must fail and every other check pass) — so the harness cannot silently lose
 * its teeth on a GeckoView bump.
 *
 * Reader threads are daemons and every join is bounded: on the stock class a
 * timeout-0 reader never returns, and must not hang the run.
 */
public final class GeckoInputStreamHarness {
  private static final long WAKE_LIMIT_MS = 1000;   // "released promptly"
  private static final long JOIN_MS = 4000;          // a reader still blocked after this failed

  private static boolean stockMode;
  private static int pass, fail;

  private static void check(boolean wake, String name, boolean ok, String detail) {
    // On the stock class a WAKE check is EXPECTED to fail (that is the bug).
    boolean expected = stockMode && wake ? !ok : ok;
    String tag = wake ? "WAKE " : "     ";
    if (expected) {
      pass++;
      System.out.println("PASS  " + tag + name + (stockMode && wake ? "  (fails on stock, as it must)" : "") + "  [" + detail + "]");
    } else {
      fail++;
      System.out.println("FAIL  " + tag + name + "  [" + detail + "]");
    }
  }

  /** A reader on its own daemon thread. */
  private static final class Reader {
    final AtomicReference<Object> result = new AtomicReference<>();
    volatile long elapsed = -1;
    volatile boolean interruptedAfter;
    final Thread thread;

    Reader(InputStream s, boolean singleByte) {
      thread = new Thread(() -> {
        long t0 = System.currentTimeMillis();
        try {
          result.set(singleByte ? s.read() : s.read(new byte[16], 0, 16));
        } catch (Throwable e) {
          result.set(e);
        }
        elapsed = System.currentTimeMillis() - t0;
        interruptedAfter = Thread.currentThread().isInterrupted();
      });
      thread.setDaemon(true);
      thread.start();
    }

    Reader(InputStream s) {
      this(s, false);
    }

    void await() throws InterruptedException {
      thread.join(JOIN_MS);
    }

    boolean closedPromptly() {
      Object r = result.get();
      return r instanceof IOException && !(r instanceof InterruptedIOException)
          && "Stream is closed".equals(((IOException) r).getMessage())
          && elapsed >= 0 && elapsed < WAKE_LIMIT_MS;
    }

    boolean interruptedPromptly() {
      return result.get() instanceof InterruptedIOException
          && elapsed >= 0 && elapsed < WAKE_LIMIT_MS && interruptedAfter;
    }

    String describe() {
      return thread.isAlive() ? "still blocked after " + JOIN_MS + "ms"
          : result.get() + " after " + elapsed + "ms" + (interruptedAfter ? " (interrupt kept)" : "");
    }
  }

  private static GeckoInputStream stream(long timeoutMs) {
    GeckoInputStream s = new GeckoInputStream(null);
    s.setReadTimeoutMillis(timeoutMs);
    return s;
  }

  public static void main(String[] args) throws Exception {
    stockMode = args.length > 0 && "stock".equals(args[0]);
    System.out.println("== GeckoInputStream harness (" + (stockMode ? "STOCK class: WAKE checks must fail" : "PATCHED class") + ")");
    final long timeout = 3000;   // longer than WAKE_LIMIT_MS: a timeout is not a wake

    // ── WAKE: close() and interrupts release a blocked reader ───────────────────
    {
      GeckoInputStream s = stream(timeout);
      Reader r = new Reader(s);
      Thread.sleep(200);
      s.close();
      r.await();
      check(true, "close() from another thread releases a blocked read()", r.closedPromptly(), r.describe());
    }
    {
      GeckoInputStream s = stream(timeout);
      Reader r = new Reader(s);
      Thread.sleep(200);
      r.thread.interrupt();
      r.await();
      check(true, "an interrupt releases a blocked read() (InterruptedIOException, status kept)",
          r.interruptedPromptly(), r.describe());
    }
    {
      GeckoInputStream s = stream(0);   // no timeout: stock waits forever
      Reader r = new Reader(s);
      Thread.sleep(200);
      s.close();
      r.await();
      check(true, "with NO read timeout, close() still releases the reader", r.closedPromptly(), r.describe());
    }
    {
      GeckoInputStream s = stream(0);
      Reader r = new Reader(s);
      Thread.sleep(200);
      r.thread.interrupt();
      r.await();
      check(true, "with NO read timeout, an interrupt still releases the reader", r.interruptedPromptly(), r.describe());
    }
    {
      GeckoInputStream s = stream(timeout);
      Reader r = new Reader(s, true);
      Thread.sleep(200);
      s.close();
      r.await();
      check(true, "the single-byte read() is released by close() too", r.closedPromptly(), r.describe());
    }
    {
      // The app reads through a BufferedInputStream; it must close the RAW stream.
      GeckoInputStream raw = stream(timeout);
      Reader r = new Reader(new BufferedInputStream(raw));
      Thread.sleep(200);
      long t0 = System.currentTimeMillis();
      raw.close();
      long closeTook = System.currentTimeMillis() - t0;
      r.await();
      check(true, "through a BufferedInputStream, closing the raw stream releases the reader (close itself does not block)",
          r.closedPromptly() && closeTook < 100, r.describe() + ", close took " + closeTook + "ms");
    }
    {
      GeckoInputStream s = stream(timeout);
      Reader r1 = new Reader(s), r2 = new Reader(s);
      Thread.sleep(200);
      s.close();
      r1.await();
      r2.await();
      check(true, "two blocked readers are both released by close()", r1.closedPromptly() && r2.closedPromptly(),
          r1.describe() + " / " + r2.describe());
    }
    {
      // A pending interrupt does not throw away data already buffered; the next
      // read that would have to wait gives up at once.
      GeckoInputStream s = stream(timeout);
      s.appendBuffer(new byte[]{7, 7, 7});
      AtomicReference<String> out = new AtomicReference<>();
      Thread t = new Thread(() -> {
        Thread.currentThread().interrupt();
        StringBuilder sb = new StringBuilder();
        try {
          sb.append(s.read(new byte[8], 0, 8));
          long t0 = System.currentTimeMillis();
          try {
            s.read(new byte[8], 0, 8);
            sb.append(" then returned");
          } catch (InterruptedIOException e) {
            sb.append(" then InterruptedIOException after ").append(System.currentTimeMillis() - t0).append("ms");
          }
        } catch (Throwable e) {
          sb.append(e);
        }
        out.set(sb.toString());
      });
      t.setDaemon(true);
      t.start();
      t.join(JOIN_MS);
      String o = String.valueOf(out.get());
      check(true, "a pending interrupt: buffered data is still returned, the next waiting read gives up at once",
          o.startsWith("3 then InterruptedIOException"), o);
    }

    // ── unchanged behaviour (passes on stock AND patched) ───────────────────────
    {
      GeckoInputStream s = stream(timeout);
      s.appendBuffer(new byte[]{1, 2, 3});
      s.sendEof();
      byte[] b = new byte[8];
      int n1 = s.read(b, 0, 8), n2 = s.read(b, 0, 8);
      check(false, "buffered data is read, then -1 at EOF", n1 == 3 && b[2] == 3 && n2 == -1, n1 + "," + n2);
    }
    {
      GeckoInputStream s = stream(timeout);
      Reader r = new Reader(s);
      Thread.sleep(200);
      s.appendBuffer(new byte[]{9, 9, 9, 9});
      r.await();
      check(false, "a buffer arriving while the reader waits is returned", Integer.valueOf(4).equals(r.result.get()), r.describe());
    }
    {
      GeckoInputStream s = stream(timeout);
      s.close();
      Throwable e1 = null, e2 = null;
      try { s.read(new byte[4], 0, 4); } catch (Throwable e) { e1 = e; }
      try { s.appendBuffer(new byte[]{1}); } catch (Throwable e) { e2 = e; }
      check(false, "read after close throws; Gecko's appendBuffer after close is refused",
          e1 instanceof IOException && e2 instanceof IllegalStateException, e1 + " / " + e2);
    }
    {
      GeckoInputStream s = stream(timeout);
      s.sendError();
      Throwable e1 = null;
      try { s.read(new byte[4], 0, 4); } catch (Throwable e) { e1 = e; }
      check(false, "sendError surfaces as IOException(\"Unknown error\")",
          e1 instanceof IOException && "Unknown error".equals(e1.getMessage()), String.valueOf(e1));
    }
    {
      GeckoInputStream s = stream(300);
      long t0 = System.currentTimeMillis();
      Throwable e1 = null;
      try { s.read(new byte[4], 0, 4); } catch (Throwable e) { e1 = e; }
      long dt = System.currentTimeMillis() - t0;
      s.appendBuffer(new byte[]{5});
      int after = s.read(new byte[4], 0, 4);
      check(false, "the read timeout still fires, and the stream stays usable after it",
          e1 instanceof IOException && "Timed out".equals(e1.getMessage()) && dt >= 290 && dt < 1500 && after == 1,
          e1 + " after " + dt + "ms, next read " + after);
    }
    {
      // Gecko's callbacks after the reader side closed must stay exception-free
      // (they run in JNI calls from native code).
      GeckoInputStream s = stream(timeout);
      s.close();
      s.close();
      Throwable e1 = null;
      try { s.sendError(); } catch (Throwable e) { e1 = e; }
      GeckoInputStream s2 = stream(timeout);
      s2.close();
      Throwable e2 = null;
      try { s2.sendEof(); } catch (Throwable e) { e2 = e; }
      check(false, "Gecko's sendError/sendEof after a (double) close do not throw; shouldSuspend false, isStreamClosed true",
          e1 == null && e2 == null && !s.shouldSuspend() && s.isStreamClosed(), e1 + " / " + e2);
    }

    System.out.println(pass + " passed, " + fail + " failed");
    System.exit(fail == 0 ? 0 : 1);
  }
}

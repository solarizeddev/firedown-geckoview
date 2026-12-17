package org.mozilla.gecko.mozglue;

/** Stand-in: GeckoInputStream.Support extends it; the harness never creates one. */
public abstract class JNIObject {
  protected abstract void disposeNative();
}

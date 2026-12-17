package org.mozilla.gecko.annotation;

import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;

/** Stand-in for GeckoView's JNI annotation (the harness compiles the class alone). */
@Retention(RetentionPolicy.CLASS)
public @interface WrapForJNI {
  String calledFrom() default "";
  String dispatchTo() default "";
  String exceptionMode() default "";
}

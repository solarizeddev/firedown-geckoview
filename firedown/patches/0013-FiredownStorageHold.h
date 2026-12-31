/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

// FIREDOWN-STORAGE-STORM (firedown-geckoview patch 0013)

#ifndef FiredownStorageHold_h
#define FiredownStorageHold_h

#include <cstddef>
#include <cstdint>
#include <utility>

#include "mozilla/TimeStamp.h"
#include "nsCOMPtr.h"
#include "nsIPrincipal.h"
#include "nsString.h"
#include "nsTArray.h"

// The localStorage changes a suspended window has not been told about.
//
// Changes pass until more than kBurst arrive within kWindowSeconds: a storm.
// From then on they are held, an exact repeat once at its last place, until
// the window resumes or the storm is over: nothing for kCalmSeconds, or no
// more than kBurst in that time. A loop between two tabs is broken by the
// first change held, so it is over at once; the page is then a normal one
// again and can answer another tab.
class FiredownStorageHold final {
 public:
  static constexpr uint32_t kBurst = 100;
  static constexpr double kWindowSeconds = 1.0;
  static constexpr double kCalmSeconds = 5.0;
  static constexpr size_t kMaxHeld = 1024;
  static constexpr size_t kMaxChars = 1024 * 1024;

  struct Change {
    nsString mKey;       // void: localStorage.clear()
    nsString mOldValue;  // void: the key was not there
    nsString mNewValue;  // void: the key was removed
    nsString mUrl;

    size_t Chars() const {
      return size_t(mKey.Length()) + mOldValue.Length() + mNewValue.Length() +
             mUrl.Length();
    }
    bool Same(const Change& aOther) const {
      return Same(mKey, aOther.mKey) && Same(mOldValue, aOther.mOldValue) &&
             Same(mNewValue, aOther.mNewValue) && Same(mUrl, aOther.mUrl);
    }

   private:
    // A void string equals an empty one, but null and "" differ to a page.
    static bool Same(const nsString& aOne, const nsString& aTwo) {
      return aOne.IsVoid() == aTwo.IsVoid() && aOne.Equals(aTwo);
    }
  };

  enum class Verdict {
    Deliver,           // as usual
    DeliverHeldFirst,  // the storm is over: what is held, then this one
    Held,
  };

  Verdict Decide(const mozilla::TimeStamp& aNow, Change&& aChange) {
    if (mStorm) {
      bool calm = (aNow - mLast).ToSeconds() >= kCalmSeconds;
      if (!calm && (aNow - mSince).ToSeconds() >= kCalmSeconds) {
        calm = mCount <= kBurst;
        mSince = aNow;
        mCount = 0;
      }
      mStorm = !calm;
      if (calm) {
        mSince = mozilla::TimeStamp();
      }
    }
    if (!mStorm && (mSince.IsNull() ||
                    (aNow - mSince).ToSeconds() >= kWindowSeconds)) {
      mSince = aNow;
      mCount = 0;
    }
    mLast = aNow;
    mCount++;
    if (!mStorm && mCount > kBurst) {
      mStorm = true;
      mSince = aNow;
      mCount = 0;
    }
    if (!mStorm) {
      return mHeld.IsEmpty() ? Verdict::Deliver : Verdict::DeliverHeldFirst;
    }

    for (size_t i = 0; i < mHeld.Length(); i++) {
      if (mHeld[i].Same(aChange)) {
        Remove(i);
        break;
      }
    }
    mChars += aChange.Chars();
    mHeld.AppendElement(std::move(aChange));
    // The newest always stays, however large.
    while (mHeld.Length() > 1 &&
           (mHeld.Length() > kMaxHeld || mChars > kMaxChars)) {
      Remove(0);
    }
    return Verdict::Held;
  }

  bool TakeFirst(Change& aChange) {
    if (mHeld.IsEmpty()) {
      return false;
    }
    aChange = mHeld[0];
    Remove(0);
    return true;
  }

  bool IsEmpty() const { return mHeld.IsEmpty(); }

  // Whose storage the held changes belong to.
  nsCOMPtr<nsIPrincipal> mPrincipal;

 private:
  void Remove(size_t aIndex) {
    mChars -= mHeld[aIndex].Chars();
    mHeld.RemoveElementAt(aIndex);
  }

  nsTArray<Change> mHeld;
  size_t mChars = 0;
  bool mStorm = false;
  mozilla::TimeStamp mLast;   // the last change seen
  mozilla::TimeStamp mSince;  // mCount changes since then
  uint32_t mCount = 0;
};

#endif  // FiredownStorageHold_h

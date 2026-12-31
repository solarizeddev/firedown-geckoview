// Stand-in for the harness: only what FiredownStorageHold.h uses.
#pragma once
namespace mozilla {
struct TimeDuration {
  double mSeconds;
  double ToSeconds() const { return mSeconds; }
};
struct TimeStamp {
  double mSeconds = -1;  // null
  bool IsNull() const { return mSeconds < 0; }
  TimeDuration operator-(const TimeStamp& aOther) const {
    return {mSeconds - aOther.mSeconds};
  }
};
}  // namespace mozilla

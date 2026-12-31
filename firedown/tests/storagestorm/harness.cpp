// Checks for patch 0013's decision (FiredownStorageHold.h), and a model of the
// loop it breaks. What this cannot test is the wiring in nsGlobalWindowInner:
// see "Storage event storm" in CLAUDE.md for the browser check.
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "FiredownStorageHold.h"

using Change = FiredownStorageHold::Change;
using Verdict = FiredownStorageHold::Verdict;
using mozilla::TimeStamp;

// Stops at the first failure: after one, a loop may well be endless.
static void Check(bool aOk, const char* aWhat) {
  if (!aOk) {
    printf("FAIL %s\n", aWhat);
    fflush(stdout);
    _Exit(1);
  }
}
static nsString N(int i) {
  std::string s = std::to_string(i);
  return nsString(std::u16string(s.begin(), s.end()));
}
static Change Make(nsString aKey, nsString aOld, nsString aNew) {
  Change c;
  c.mKey = aKey;
  c.mOldValue = aOld;
  c.mNewValue = aNew;
  c.mUrl = u"https://example.com/";
  return c;
}
static bool Held(FiredownStorageHold& aHold, TimeStamp aNow, Change&& aChange) {
  return aHold.Decide(aNow, std::move(aChange)) == Verdict::Held;
}
static TimeStamp At(double aSeconds) { return TimeStamp{aSeconds}; }
static std::vector<Change> Drain(FiredownStorageHold& aHold) {
  std::vector<Change> all;
  Change c;
  while (aHold.TakeFirst(c)) all.push_back(c);
  return all;
}
/** Holds from now on, for as long as no second passes; nothing is held yet. */
static void Trip(FiredownStorageHold& aHold, double aAt) {
  for (int i = 0; i <= 100; i++) Held(aHold, At(aAt), Make(u"trip", N(i), N(i + 1)));
  Drain(aHold);
}

static void Rate() {
  FiredownStorageHold h;
  int passed = 0;
  for (int i = 0; i < 100; i++) passed += h.Decide(At(5), Make(u"k", N(i), N(i + 1))) == Verdict::Deliver;
  Check(passed == 100 && h.IsEmpty(), "100 changes in a second pass");
  Check(Held(h, At(5.9), Make(u"k", u"a", u"b")), "the 101st is held");
  Check(Held(h, At(6.5), Make(u"k", u"b", u"c")), "a second later too: order is kept");
  auto all = Drain(h);
  Check(all.size() == 2 && all[0].mNewValue.Equals(u"b") && all[1].mNewValue.Equals(u"c"), "delivered in order");

  FiredownStorageHold slow;
  bool any = false;
  for (int i = 0; i < 5000; i++) any |= Held(slow, At(i / 90.0), Make(u"k", N(i), N(i + 1)));
  Check(!any, "90 a second for a minute pass");
}

static void Calm() {
  // Quiet: the next change is delivered, after what was held.
  FiredownStorageHold quiet;
  Trip(quiet, 1);
  Held(quiet, At(1), Make(u"k", u"a", u"b"));
  Check(Held(quiet, At(5.9), Make(u"k", u"b", u"c")), "held while not yet calm");
  Check(quiet.Decide(At(900), Make(u"getSession", nsString::Void(), u"1")) == Verdict::DeliverHeldFirst, "calm again: held first, then the new one");
  Check(Drain(quiet).size() == 2, "nothing held was lost");
  Check(quiet.Decide(At(900), Make(u"k", u"c", u"d")) == Verdict::Deliver, "then as usual");
  int passed = 0;
  while (passed < 1000 && !Held(quiet, At(900.1), Make(u"k", N(passed), N(passed + 1)))) passed++;
  Check(passed == 98, "with a full new allowance");

  // A site that writes something every second must not keep it held.
  FiredownStorageHold beat;
  Trip(beat, 1);
  for (int i = 0; i < 400; i++) Held(beat, At(1.1), Make(u"x", N(i), N(i + 1)));
  int until = 0;
  while (until < 100 && Held(beat, At(2 + until), Make(u"beat", N(until), N(until + 1)))) until++;
  Check(until > 3 && until <= 11, "a heartbeat does not keep it held");

  // A storm that goes on stays held.
  FiredownStorageHold on;
  Trip(on, 1);
  bool all = true;
  for (int i = 0; i < 60000; i++) all &= Held(on, At(1 + i / 1000.0), Make(u"k", N(i), N(i + 1)));
  Check(all, "a storm that goes on stays held");
}

static void Repeats() {
  FiredownStorageHold h;
  Trip(h, 20);
  for (int i = 0; i < 100; i++) Held(h, At(20), Make(u"x", u"1", u"2"));
  Held(h, At(20), Make(u"probe", nsString::Void(), u"test"));
  Held(h, At(20), Make(u"probe", u"test", nsString::Void()));
  Held(h, At(20), Make(u"logout", nsString::Void(), u"now"));
  Held(h, At(20), Make(u"probe", nsString::Void(), u"test"));
  auto all = Drain(h);
  Check(all.size() == 4, "an exact repeat is kept once");
  Check(all.size() == 4 && all[3].mKey.Equals(u"probe") && all[3].mNewValue.Equals(u"test"), "at its last place");
  Check(all.size() == 4 && all[2].mKey.Equals(u"logout"), "another key's change stays");
}

static void NullIsNotEmpty() {
  FiredownStorageHold h;
  Trip(h, 5);
  Held(h, At(5), Make(u"x", u"1", u"2"));
  Held(h, At(5), Make(nsString::Void(), nsString::Void(), nsString::Void()));
  Held(h, At(5), Make(u"", nsString::Void(), nsString::Void()));
  Held(h, At(5), Make(u"", u"", nsString::Void()));
  auto all = Drain(h);
  Check(all.size() == 4, "null and \"\" are different changes");
  Check(all.size() == 4 && all[1].mKey.IsVoid() && !all[2].mKey.IsVoid(), "clear() keeps its null key");
}

static void Bounds() {
  FiredownStorageHold h;
  for (int i = 0; i < 5000; i++) Held(h, At(1), Make(N(i), nsString::Void(), u"v"));
  auto all = Drain(h);
  Check(all.size() == FiredownStorageHold::kMaxHeld, "at most kMaxHeld are kept");
  Check(!all.empty() && all.back().mKey.Equals(N(4999)), "the newest are kept");

  FiredownStorageHold big;
  nsString half(std::u16string(FiredownStorageHold::kMaxChars * 2 / 5, u'x'));
  Trip(big, 1);
  for (int i = 0; i < 20; i++) Held(big, At(1), Make(N(i), nsString::Void(), half));
  all = Drain(big);
  Check(all.size() == 2 && all[1].mKey.Equals(N(19)), "large values are bounded by their size");
  Trip(big, 5);
  nsString huge(std::u16string(FiredownStorageHold::kMaxChars * 3, u'x'));
  Held(big, At(5), Make(u"huge", nsString::Void(), huge));
  all = Drain(big);
  Check(all.size() == 1 && all[0].mKey.Equals(u"huge"), "one huge change is kept, alone");
  // The size count must be back at zero, or later changes are dropped.
  Trip(big, 9);
  for (int i = 0; i < 50; i++) Held(big, At(9), Make(N(i), nsString::Void(), u"v"));
  Check(Drain(big).size() == 50, "the size is counted back down");
}

/** Tabs of one site, one task queue. Returns the events delivered. */
struct Site {
  struct Tab {
    bool asleep = true;
    std::unique_ptr<FiredownStorageHold> hold;
    std::vector<std::string> heard;
    std::function<void(int, const Change&)> listener;
  };
  std::vector<Tab> tabs;
  std::deque<std::pair<int, Change>> queue;
  bool patched;
  double now = 0;
  int delivered = 0;
  Site(int aCount, bool aPatched) : tabs(size_t(aCount)), patched(aPatched) { tabs[0].asleep = false; }
  void Write(int aFrom, const Change& c) {
    for (int i = 0; i < int(tabs.size()); i++) if (i != aFrom) queue.push_back({i, c});
  }
  void Deliver(int i, const Change& c) { delivered++; tabs[size_t(i)].listener(i, c); }
  int Run(int aLimit) {
    int start = delivered;
    while (!queue.empty() && delivered - start < aLimit) {
      auto [i, c] = queue.front();
      queue.pop_front();
      now += 0.0001;
      Tab& t = tabs[size_t(i)];
      if (patched && t.asleep) {
        if (!t.hold) t.hold = std::make_unique<FiredownStorageHold>();
        Change copy = c;
        Verdict verdict = t.hold->Decide(At(now), std::move(copy));
        if (verdict == Verdict::Held) continue;
        if (verdict == Verdict::DeliverHeldFirst) Flush(i);
      }
      Deliver(i, c);
    }
    return delivered - start;
  }
  void Flush(int i) {
    Tab& t = tabs[size_t(i)];
    Change c;
    while (t.hold && t.hold->TakeFirst(c)) Deliver(i, c);
  }
  void Show(int i) {
    for (auto& t : tabs) t.asleep = true;
    tabs[size_t(i)].asleep = false;
    Flush(i);
    tabs[size_t(i)].hold = nullptr;
  }
};

static void Loop() {
  const int kEndless = 20000;
  for (int count : {2, 3, 6}) {
    for (bool patched : {false, true}) {
      Site s(count, patched);
      for (auto& t : s.tabs) t.listener = [&](int i, const Change&) {
        s.Write(i, Make(u"probe", nsString::Void(), u"test"));
        s.Write(i, Make(u"probe", u"test", nsString::Void()));
      };
      s.Write(0, Make(u"setting", u"off", u"on"));
      int events = s.Run(kEndless);
      if (!patched) { Check(events == kEndless, "the model loops without the patch"); continue; }
      Check(events < kEndless, "the loop ends");
      // Each poke or tab switch may start it again; it must end again.
      for (int poke = 0; poke < 10; poke++) {
        s.now += 5;
        s.Write(0, Make(u"setting", N(poke), N(poke + 1)));
        Check(s.Run(kEndless) < kEndless, "the loop ends after a poke");
      }
      for (int round = 0; round < 10; round++) {
        s.now += 5;
        s.Show(round % count);
        Check(s.Run(kEndless) < kEndless, "the loop ends after a tab switch");
      }
    }
  }
}

static void SessionQuestion() {
  // A new tab asks the sleeping ones for the session; they must answer now.
  Site s(3, true);
  bool answered = false;
  s.tabs[0].listener = [&](int, const Change& c) { answered |= c.mKey.Equals(u"session"); };
  for (int i : {1, 2}) s.tabs[size_t(i)].listener = [&](int self, const Change& c) {
    if (c.mKey.Equals(u"getSession") && !c.mNewValue.IsVoid()) s.Write(self, Make(u"session", nsString::Void(), u"token"));
  };
  s.Write(0, Make(u"getSession", nsString::Void(), u"1"));
  s.Run(1000);
  Check(answered, "a sleeping tab answers another tab at once");

  // Also long after a page wrote a lot at once (a cache filled at start).
  for (int i = 0; i < 300; i++) s.Write(0, Make(N(i), nsString::Void(), u"v"));
  s.Run(10000);
  answered = false;
  s.now += 60;
  s.Write(0, Make(u"getSession", u"1", u"2"));
  s.Run(10000);
  Check(answered, "and again after a storm has passed");

  // The known limit: asked right after the burst, answered with the next change
  // once it is calm (or when the tab is shown), not lost.
  for (int i = 0; i < 300; i++) s.Write(0, Make(N(i), u"v", u"w"));
  s.Write(0, Make(u"getSession", u"2", u"3"));
  answered = false;
  s.Run(10000);
  Check(!answered, "a question inside the storm waits");
  s.now += 6;
  s.Write(0, Make(u"other", u"1", u"2"));
  s.Run(10000);
  Check(answered, "and is answered with the next change");
}

int main() {
  Rate();
  Calm();
  Repeats();
  NullIsNotEmpty();
  Bounds();
  Loop();
  SessionQuestion();
  return 0;
}

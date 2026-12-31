// Stand-in for the harness. Like Gecko's: a void string equals an empty one,
// and assignment keeps the void flag.
#pragma once
#include <cstdint>
#include <string>
class nsString {
 public:
  nsString() = default;
  nsString(const char16_t* aText) : mText(aText) {}
  explicit nsString(std::u16string aText) : mText(std::move(aText)) {}
  static nsString Void() { nsString s; s.mVoid = true; return s; }
  bool IsVoid() const { return mVoid; }
  uint32_t Length() const { return uint32_t(mText.size()); }
  bool Equals(const nsString& aOther) const { return mText == aOther.mText; }
 private:
  std::u16string mText;
  bool mVoid = false;
};

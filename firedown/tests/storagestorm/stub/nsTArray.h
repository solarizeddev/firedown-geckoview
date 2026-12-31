// Stand-in for the harness; out-of-range access aborts, as in Gecko.
#pragma once
#include <cstdlib>
#include <utility>
#include <vector>
template <class T>
class nsTArray {
 public:
  size_t Length() const { return mItems.size(); }
  bool IsEmpty() const { return mItems.empty(); }
  T& operator[](size_t i) { if (i >= mItems.size()) abort(); return mItems[i]; }
  void AppendElement(T&& aItem) { mItems.push_back(std::move(aItem)); }
  void RemoveElementAt(size_t i) { if (i >= mItems.size()) abort(); mItems.erase(mItems.begin() + long(i)); }
 private:
  std::vector<T> mItems;
};

#!/usr/bin/env bash
# 0015 — GeckoView's ImageDecoder decodes a still picture at the size asked.
#
# WHY: the app hands Gecko the pictures Android cannot decode (JPEG XL, and
# AVIF before Android 12 or in forms Android 12 refuses) through
# org.mozilla.gecko.util.ImageDecoder, the decoder Firefox uses for favicons.
# Its desiredLength is ignored for raster pictures: SendBitmap asks
# GetFrameAtSize for a SQUARE L x L without FLAG_HIGH_QUALITY_SCALING, and
# RasterImage::CanDownscaleDuringDecode refuses without that flag, so the
# picture comes back at full size (a 16 MP photo is a 64 MB surface in Gecko
# and a 64 MB Bitmap in the app, for a 512 px tile). Only SVG honoured the
# length, as a square.
#
# FIX: for a raster picture whose size is known and whose longest side is
# over the length asked, decode straight to that length with the aspect kept
# (GetFrameAtSize with FLAG_HIGH_QUALITY_SCALING: downscale during decode,
# row by row, so no full-size surface is made), in OnImageReady, where the
# data is complete and the stock code decodes synchronously too. Everything
# else keeps the stock path: no length, SVG (GeckoView's WebExtension icons
# ask for a square), a picture already that small, and an animated one
# (Gecko never downscales those during decode; it returns the first frame at
# full size, as before). A notification that comes after the answer is
# ignored (the result is completed once).
#
# Check after a rebase: decode a 4000 px JPEG XL at 512 and assert the
# longest side is 512, not 4000 (the flag can apply and still be ignored).
#
# Idempotent and marker-gated. Fails loudly when an anchor moved: then re-read
# widget/android/ImageDecoderSupport.cpp before touching this.
set -euo pipefail

SRC="${1:?usage: 0015-image-decode-size.sh <gecko-src-root>}"
F="$SRC/widget/android/ImageDecoderSupport.cpp"
MARKER="FIREDOWN-IMAGE-DECODE-SIZE"

if [ ! -f "$F" ]; then
  echo "ERROR(0015): $F not found — source layout changed for this version." >&2
  exit 1
fi
if grep -q "$MARKER" "$F"; then
  echo "[skip] 0015 image decode size already patched"
  exit 0
fi

python3 - "$F" "$MARKER" <<'PY'
import sys
path, marker = sys.argv[1], sys.argv[2]
s = open(path, encoding='utf-8').read()

def swap(old, new):
    global s
    if s.count(old) != 1:
        sys.exit(f"ERROR(0015): expected one match, got {s.count(old)}: {old[:70]!r}")
    s = s.replace(old, new)

swap('#include "nsNetUtil.h"\n',
     '#include "nsNetUtil.h"\n\n#include <algorithm>\n')

swap("""    mImage = aImage;
    return mImage->StartDecoding(
        imgIContainer::FLAG_SYNC_DECODE | imgIContainer::FLAG_ASYNC_NOTIFY,
        imgIContainer::FRAME_FIRST);
  }
""", f"""    mImage = aImage;

    // {marker}: a still raster picture asked at a length is decoded
    // straight to that length, its aspect kept (see firedown patch 0015).
    if (mDesiredLength > 0 && TargetSize(mTargetSize)) {{
      RefPtr<ImageCallbackHelper> grip(this);
      // Set first: a notification inside the decode must not answer twice.
      mDone = true;
      nsresult status = SendBitmap();
      mImage = nullptr;
      if (NS_FAILED(status)) {{
        CompleteExceptionally(status);
      }}
      return NS_OK;
    }}

    return mImage->StartDecoding(
        imgIContainer::FLAG_SYNC_DECODE | imgIContainer::FLAG_ASYNC_NOTIFY,
        imgIContainer::FRAME_FIRST);
  }}

  // The size to decode a raster picture at: its longest side at
  // mDesiredLength, the aspect kept. False for a vector picture, an
  // unknown size, or one no larger than the length.
  bool TargetSize(gfx::IntSize& aOut) {{
    uint16_t type = imgIContainer::TYPE_RASTER;
    if (NS_FAILED(mImage->GetType(&type)) || type != imgIContainer::TYPE_RASTER) {{
      return false;
    }}
    int32_t width = 0;
    int32_t height = 0;
    if (NS_FAILED(mImage->GetWidth(&width)) || NS_FAILED(mImage->GetHeight(&height)) ||
        width <= 0 || height <= 0) {{
      return false;
    }}
    int32_t longest = std::max(width, height);
    if (mDesiredLength >= longest) {{
      return false;
    }}
    double factor = double(mDesiredLength) / double(longest);
    aOut = gfx::IntSize(std::max(1, int32_t(width * factor + 0.5)),
                        std::max(1, int32_t(height * factor + 0.5)));
    return true;
  }}
""")

swap("""    NS_ENSURE_TRUE(mImage, NS_ERROR_FAILURE);
    if (mDesiredLength > 0) {""", """    NS_ENSURE_TRUE(mImage, NS_ERROR_FAILURE);
    if (mTargetSize.width > 0) {
      surface = mImage->GetFrameAtSize(
          mTargetSize, imgIContainer::FRAME_FIRST,
          imgIContainer::FLAG_SYNC_DECODE | imgIContainer::FLAG_ASYNC_NOTIFY |
              imgIContainer::FLAG_HIGH_QUALITY_SCALING);
    } else if (mDesiredLength > 0) {""")

swap("""    if (aType == imgINotificationObserver::DECODE_COMPLETE) {""",
     """    if (aType == imgINotificationObserver::DECODE_COMPLETE && !mDone) {""")

swap("""  int32_t mDesiredLength;
  nsCOMPtr<imgIContainer> mImage;""", """  int32_t mDesiredLength;
  nsCOMPtr<imgIContainer> mImage;
  // The size a downscaled decode asked for, 0 x 0 on the stock path.
  gfx::IntSize mTargetSize;
  // The result is completed: a later notification sends nothing.
  bool mDone = false;""")

open(path, 'w', encoding='utf-8').write(s)
PY
echo "[ok]   0015 ImageDecoder decodes a still picture at the size asked"

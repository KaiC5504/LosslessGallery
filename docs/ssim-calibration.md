# SSIM calibration

The phone checks a converted video by comparing sampled frames with the original and scoring
them with `SSIM.mean` (`Packages/GalleryCore/Sources/GalleryCore/SSIM.swift`). A result passes
when the mean of the samples is at least `VerificationPolicy.ssimMeanMin` and the worst sample is
at least `ssimWorstMin`. This page records where those two defaults come from and how to redo it.

## The measure

- Luma only, 10-bit values (`maxValue` 1023), mean over non-overlapping 8x8 windows;
  `C1 = (0.01 * max)^2`, `C2 = (0.03 * max)^2`, population variance.
- ffmpeg's `ssim` filter slides its 8x8 window in steps of 4, so its numbers differ from ours in
  the third decimal. The thresholds below come from our own implementation, never from ffmpeg's.
- An 8-bit source is promoted to 10 bits before measuring, as the phone's reader does by asking
  for 10-bit frames from both sides.

## The desk-test sample

One 1080x1920, 30 fps, 11,067-frame phone recording (H.264, 487.2 MB, with audio), encoded six
ways. The last two were made on purpose to be poor:

| Encode | Size | SSIM mean | SSIM worst |
| --- | --- | --- | --- |
| SVT-AV1 CRF 26 | 158.5 MB | 0.9903 | 0.9864 |
| SVT-AV1 CRF 30 | 118.0 MB | 0.9891 | 0.9853 |
| NVENC AV1 | 125.4 MB | 0.9904 | 0.9865 |
| SVT-AV1 CRF 34 | 84.0 MB | 0.9878 | 0.9840 |
| SVT-AV1 CRF 46 (poor) | 28.2 MB | 0.9796 | 0.9652 |
| SVT-AV1 CRF 58 (bad) | 10.5 MB | 0.9710 | 0.9537 |

Measured on frames 0, 150, 300 and so on (74 frames) with `ssim-cal`, 2026-11-29. SVT-AV1 runs
used `-preset 6 -g 300 -pix_fmt yuv420p10le` for CRF 26 to 34 and `-preset 10` for CRF 46 and 58;
NVENC used `-preset p7 -tune hq` aimed at about the video bitrate of the CRF 30 file.

## The defaults

Each default is the midpoint between the CRF 34 row (the last encode we call good) and the CRF 46
row (the first poor one), rounded to three places:

| Threshold | CRF 34 | CRF 46 | Midpoint | Default |
| --- | --- | --- | --- | --- |
| `ssimMeanMin` | 0.987754 | 0.979595 | 0.983675 | 0.984 |
| `ssimWorstMin` | 0.983955 | 0.965193 | 0.974574 | 0.975 |

CRF 26, 30, 34 and NVENC pass both; CRF 46 and 58 fail both.

The app samples every 15th frame, ten times as many as this table, and the lowest of more samples
is lower. ffmpeg's SSIM, which reads a little differently, gave the CRF 34 file a worst of 0.9828
over every 15th frame; if the app lands there, that file still clears 0.975 by about 0.008.

This is one clip. SSIM shifts with content: noisy or fast-moving footage scores lower at the same
visual quality, so a false reject is possible. It is safe, because the original is kept, and
both thresholds are adjustable in Settings.

## Results the PC brought to its target

The two defaults above come from one clip, and SSIM is not steady across footage. Two videos the
PC had brought to its VMAF target were turned down by them on 2026-11-29:

| Video | PC result | VMAF mean / worst 1% | SSIM mean | SSIM worst |
| --- | --- | --- | --- | --- |
| `67806.mov`, 1080p, 15 min | Balanced, cq 28 | 97.59 / 95.74 | 0.9842 | 0.9774 |
| `67806.mov` | cq 34, what Smaller aims at | 95.96 / 93.84 | 0.9735 | 0.9651 |
| `8523_raw.mp4`, 720x1280, 20 s | Smaller, cq 31 | 99.26 / 95.32 | 0.9852 | 0.9625 |

The `67806.mov` rows are from four 20 s samples (the phone measured 0.9839 on the whole Balanced
result). The `8523_raw.mp4` row is the whole file; its low frame, 195, sits in a fast stretch
(0.979, 0.9625, 0.970, 0.981 on neighbouring samples) and `ssim-cal` on the PC gives the phone's
number exactly. At cq 31 `67806.mov` reads 0.9789 with VMAF 96.87, the SSIM of the clip above at
CRF 46, its poor encode. No pair of fixed values separates the two.

So the owner decided that the PC's target decides how good a PC result is. When the helper
reports that it met the preset's target, the phone holds the result to
`damageSsimMeanMin` 0.96 and `damageSsimWorstMin` 0.93 instead: low enough for the rows above,
and there to catch a result that is broken rather than slightly soft. A result the PC did not
score, or one that missed its target, and every video converted on the phone, still has to reach
the two defaults above.

## Colour bounds

SSIM here is luma only, so a result that lost its colour would still score well. The verdict
therefore also compares the CbCr planes with `ChromaDifference.mean` (mean absolute difference of
the interleaved CbCr values, in 10-bit code values) and bounds the mean and the worst sampled
frame with `VerificationPolicy.chromaMeanMax` and `chromaWorstMax`.

Measured on the same frames and encodes as above (`ssim-cal --chroma`, raw `yuv420p10le`), plus two
synthetic results made from the reference with ffmpeg:

| Result | Chroma mean | Chroma worst |
| --- | --- | --- |
| SVT-AV1 CRF 26 | 2.4111 | 4.9713 |
| SVT-AV1 CRF 30 | 2.5306 | 5.0534 |
| NVENC AV1 | 2.0882 | 2.5956 |
| SVT-AV1 CRF 34 | 2.6618 | 5.1347 |
| SVT-AV1 CRF 46 (poor) | 2.6542 | 3.4081 |
| SVT-AV1 CRF 58 (bad) | 3.2905 | 4.1842 |
| All colour removed (`hue=s=0`) | 13.2238 | 17.1199 |
| Hue rotated 10 degrees (`hue=h=10`) | 2.0615 | 2.7648 |

Rule: each bound is twice the largest value among the six encodes (the mean bound from the
means, the worst bound from the worst frames), rounded up to one decimal:
2 x 3.2905 = 6.58, so `chromaMeanMax` is **6.6**; 2 x 5.1347 = 10.27, so `chromaWorstMax` is
**10.3**.

The colourless result fails both bounds (13.2 and 17.1). The 10 degree hue rotation does not:
its 2.06 and 2.76 sit inside the range of the real encodes, so this check does not catch a small
hue shift on this clip. Nothing was loosened or tightened to change that; the bounds catch lost or
badly damaged colour, not a slight tint.

## Redoing it

1. Build the tool in release mode: `swift build -c release --product ssim-cal --package-path Packages/GalleryCore`.
2. Extract the luma of every 150th frame of the reference once, and of each encode, one file at a
   time (a raw file is about 300 MB):

   ```
   ffmpeg -i <video> -an -vf "select='not(mod(n\,150))',format=yuv420p10le,extractplanes=y" \
     -pix_fmt gray10le -fps_mode passthrough -f rawvideo <out.raw>
   ```

3. `ssim-cal <reference.raw> <distorted.raw> <width> <height>` prints
   `frames=N mean=M worst=W`. The mean is the mean of the per-frame scores and the worst is the
   lowest one, which is what the app's verdict compares.
4. Apply the midpoint rule to the two rows you want to separate, update `VerificationPolicy`, and
   replace the table above.

For the colour bounds, extract `yuv420p10le` frames instead
(`-vf "select='not(mod(n\,150))',format=yuv420p10le" -pix_fmt yuv420p10le -f rawvideo`, add
`,hue=s=0` or `,hue=h=10` after the select for the synthetic results) and run
`ssim-cal --chroma <reference.raw> <distorted.raw> <width> <height>`, which prints the mean and
the largest per-frame difference. Apply the rule above.

To check the app against the PC for the same pair, run `ssim-cal` on the original and the result
extracted this way; the app's `ssimMean` should be within 0.003 of it.

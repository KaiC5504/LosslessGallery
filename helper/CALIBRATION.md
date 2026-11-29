# Start-quality calibration

`encode_to_target` starts each encode at `START_QUALITY[encoder][preset]` and only lowers the
number (higher quality) when VMAF misses the target, so a good start value saves whole
encodes. Targets: `balanced` VMAF mean >= 97.0 and worst 1% >= 94.5; `smaller` mean >= 96.0 and
worst 1% >= 93.5.

## Speed changes (2026-11-29)

Measured on the owner's PC (RTX 4070 Laptop, 20 logical cores) at the helper's defaults:
background priority, 10 threads, never `--full-speed`, one measurement at a time, with no other
ffmpeg running during any of the runs below. Preset `balanced`, `av1_nvenc`, start cq 31. Clips:
three of the owner's camera originals from the backup folder (HEVC 8-bit SDR, 1080x1920, about
6 minutes each; `20548_raw.mp4` has variable frame timing, gaps of 20 to 42 ms) and a generated
10-bit clip (5 minutes of an HEVC Main10 1440p video re-encoded with `hevc_nvenc`, tagged
`bt2020nc`, limited range).

### GPU decode and preset p5

Old: CPU decode, `-preset p7 -multipass fullres`. New: `-hwaccel cuda -hwaccel_output_format cuda`,
`-vf scale_cuda=format=p010le`, `-preset p5`, single pass. Same cq, both with
`-enc_time_base demux`. Scores are whole-file VMAF on every 5th frame.

| Clip | Encode s old / new | Size MB old / new | Mean old / new | Worst 1% old / new |
| --- | --- | --- | --- | --- |
| 10-bit generated, 140 MB | 54.4 / 31.5 | 72.69 / 73.42 (+1.0%) | 96.664 / 96.672 | 95.253 / 95.317 |
| 20548_raw.mp4, 471 MB | 49.3 / 28.7 | 191.39 / 193.87 (+1.3%) | 97.094 / 97.104 | 94.115 / 94.138 |
| 1188_raw.mp4, 536 MB | 46.6 / 27.2 | 224.12 / 225.09 (+0.4%) | 96.897 / 96.878 | 94.547 / 94.564 |
| 3856_raw.mp4, 522 MB | 47.6 / 27.9 | 237.74 / 239.66 (+0.8%) | 96.923 / 96.918 | 94.616 / 94.573 |

Rule: p5 stays only if every size is within 3% and every score within 0.2 of p7 two-pass. Largest
differences: size +1.3%, score 0.064. p5 stays. The 10-bit result stays `yuv420p10le` with the
source's tags. A separate check with fully tagged HLG and PQ clips (`bt2020`, `arib-std-b67` and
`smpte2084`) kept all four colour tags and 10-bit on both decode paths.

### Quick test before the full encode

Eight 3-second samples (four evenly spaced, four where the source spends the most bits) encoded
at cq 34, 31 and 28 and scored on every frame. The full encode starts at the highest value whose
samples clear the target by 0.3 (mean) and 0.5 (worst 1%), and never higher than 34.

| Clip | Fixed start: full encodes (cq), total s | Quick test: full encodes (cq), total s, of which quick test | Samples at 34 / 31 / 28 (mean, worst 1%) |
| --- | --- | --- | --- |
| 10-bit generated | 2 (31, 28), 189.3 | 2 (31, 28), 226.1, 38.3 | 97.39/94.24, 97.93/95.13, not run |
| 20548_raw.mp4 | 2 (31, 28), 182.8 | 1 (28), 132.4, 39.6 | 96.83/92.52, 97.99/94.32, 98.71/95.39 |
| 1188_raw.mp4 | 2 (31, 28), 177.2 | 1 (28), 128.5, 38.9 | 96.12/93.52, 97.42/94.96, 98.35/96.12 |
| 3856_raw.mp4 | 2 (31, 28), 180.4 | 1 (28), 129.2, 38.2 | 96.02/93.27, 97.28/94.53, 98.15/95.47 |

Rule: the quick test stays only if no clip needs more full encodes and the total drops by at least
one. Totals: 8 full encodes with the fixed start, 5 with the quick test; no clip needed more. The
quick test stays. Every result is the same file either way, because both end at cq 28. On the
generated clip the samples overestimated the full score (97.93 at cq 31 against 96.67 for the
whole file), so it cost 38 s and saved nothing. The margins were set before these runs and were
not tuned on them. Scoring the samples kept about 10 to 11 of the 20 logical cores busy.

A miss now steps down by `ceil(max(mean miss / 1.0, worst-1% miss / 1.3))` steps of 3, at
least one and at most two. The divisors are roughly what one step bought back near the start
values in the av1_nvenc table below. Every miss in these runs was narrow and stepped by one.

### Windowed scoring: tried and removed

Scoring time windows side by side was dropped. It matched a single pass exactly (generated clip
96.672 / 95.317 both ways; `1188_raw.mp4` 96.878 / 94.564 both ways). But it was faster only
because it used more of the CPU, which the default (half the cores, the laptop stays usable) does
not allow. CPU time comes from every ffmpeg's process times, on `1188_raw.mp4` with the PC idle:

| Scoring | Wall s | Logical cores busy |
| --- | --- | --- |
| One pass, 10 threads (kept) | 59.5 | 13.1 |
| 5 windows x 2 threads | 52.1 | 18.5 |
| 10 windows x 1 thread | 53.7 | 17.5 |
| 3 windows x 2 threads | 60.5 | 14.0 |
| 4 windows x 1 thread | 82.5 | 7.9 |
| 3 windows x 1 thread | 93.4 | 6.0 |

At about the same real CPU as the single pass (3 x 2) it was no faster. Do not add it back unless
a measurement at equal real CPU shows a gain. The single pass with "10 threads" already keeps
about 13 of the 20 logical cores busy: the thread flags do not cap what the decoders and filters
use.

### Frames paired by position, and frame times kept

The gate runs found two bugs that the old helper also had:

- **VMAF paired frames by timestamp.** Whenever the result's frame times differed from the
  original's, libvmaf's frame sync matched frames with their neighbours. On `20548_raw.mp4`
  one cq 31 encode scored mean 71.29, worst 1% 0.00 that way, and 97.10 / 94.14 with frames
  paired by position. Such a clip "missed" every attempt and grew past its original (three
  encodes, cq 31, 25 and 19, 665 MB from 471 MB). VMAF now pairs frames by position
  (`settb=1/30,setpts=N`, `shortest=1`). Before scoring, both files must list the same number of
  packets. With `shortest=1` libvmaf stops at the end of the shorter side, so the number of
  frame pairs ffmpeg's `-progress` reports out of libvmaf is the smaller of the two decoded
  counts. The score fails unless that number equals the packet count. So one frame lost in
  decoding on either side fails the score, even where every-5th-frame scoring would hide it
  (199 pairs still give 40 scored frames, as 200 do). Quick-test samples get the same check
  against the sample's packet count.
- **The encoder moved frame times.** With `-fps_mode passthrough` ffmpeg still gave the encoder
  a 1/frame-rate time base. On `20548_raw.mp4` (stream time base 1/1000000, guessed rate
  60000/1001) the result's times sat on a 1001/30000 grid: 500 of the first 601 frames were off
  by more than 1 ms, at most 6.6 ms (8.3 ms over the file), with GPU and CPU decode alike. Both
  files start at 0, so this was real presentation time, not an offset. The phone rejects a
  result whose frame times differ by more than 1 ms. `-enc_time_base demux` keeps every frame
  time exactly (0.000 ms over all 11459 frames, both decode paths). With it, timestamp pairing
  on that clip also gives 97.104 / 94.138.

### Unevenly spaced frames are encoded in display order

With the file's frame times exact, the iPhone (17 Pro Max, iOS 27.2.1) still rejected
`20548_raw.mp4`: its decoder reported every frame at its time rounded to the nearest
1001/60000 s, a frame rate that is nowhere in the file. 10079 of the 11459 frames were off by
more than 1 ms, at most 8.3 ms; rounding the original's times to that grid on the PC gives the
same count, the same first frame (2) and the same worst frame (6515). The clip's frames are
33.3 ms apart with some 20 and 35 ms gaps. A video whose frames are evenly spaced lands on the
grid already, which is why no other clip failed.

av1_nvenc codes some frames ahead of when they are shown (`show_frame=0`, shown later by
`show_existing_frame=1`). Without them (`-bf 0`) the phone reports the stored times and the
clip passes. So when the gaps between a video's frames differ by more than 0.5 ms, it is
encoded with every frame shown as it is coded: `-bf 0` for the hardware encoders,
`pred-struct=1` for libsvtav1. Only the av1_nvenc case has been on a phone.

The cost, on this clip at cq 34: 176.8 MB (mean 97.02, worst 1% 94.54) in display order against
140.5 MB (95.92, 92.61) with reordering. Display order scores higher at the same cq, so at a
matched score the file is roughly 10 to 15% larger, not 26%.

### The audio keeps the original's edit list

The audio samples are copied, but ffmpeg writes its own edit list for them. `1635_raw.mp4` has
audio that starts 15 ms after the video and whose last 11.1 ms are trimmed: an empty edit of
9/600 s, then 179.990 s of the track. ffmpeg (9.0.2) wrote the delay and then 179.986 s, the
track's full length less the delay, so the audio ended 3.9 ms early and the phone, which allows
1 ms, rejected it. After each encode the helper now writes the original's audio edit list over
ffmpeg's, in the new file's timescale (`edits.py`). Only numbers change, in place: on that clip
5 bytes, with start and end then 0.000 ms from the original's. A list with a different number
of entries, or on a track that does not hold the same samples, is left as ffmpeg wrote it.

### Screen recordings: every stored frame, and the original's lists whole

An iPhone screen recording failed in the helper itself: "1909 frames but the original has 1910".
Its video edit list ends 12 microseconds into the last frame (1403630/44100 s against a frame at
19097/600 s). ffmpeg rounds the end onto the frame and drops it; an iPhone works in exact
fractions. Its audio list is a 12 ms delay followed by a skipped start, two entries that ffmpeg
folds into one, which would have moved the start of the audio by 12 ms.

- When ffprobe flags any video packet as cut off by the edit list, the encode and the VMAF pass
  read the file with `-advanced_editlist 0`, which keeps every stored frame.
- `edits.py` now gives the result the original's audio list whole, whatever its length, and the
  video list's durations when both lists have the same shape. A list that keeps its size is
  written in place. Otherwise the whole moov box is written again at the end of the file and
  the old one is turned into free space, so no sample moves and no offset changes.

On that recording the result then has the original's 1910 frames, every frame time (0.000 ms),
both edit lists, and the same audio bytes.

## av1_nvenc

Sample: the desk-test sample `1188_raw.MP4` (H.264 8-bit SDR, 1080x1920, 30 fps, 6:09,
487 MB, 11067 frames). Encoder flags as built by `build_command` at the time: `-preset p7 -tune
hq -rc vbr -cq N -b:v 0 -multipass fullres`, 10-bit `p010le`. The start values have not been
re-measured with p5, which the table above shows gives the same scores at the same cq. Run at background priority on 10 of 20
logical cores. VMAF on every 5th frame (2214 frames), 10-bit on both sides.

| cq | size (MB) | % of source | VMAF mean | worst 1% | encode (s) | balanced | smaller |
|----|-----------|-------------|-----------|----------|------------|----------|---------|
| 24 | 388.5 | 79.8% | 98.74 | 96.81 | 46.8 | meets | meets |
| 28 | 266.3 | 54.7% | 98.04 | 95.98 | 46.8 | meets | meets |
| 29 | 240.6 | 49.4% | 97.78 | 95.71 | 46.7 | meets | meets |
| 30 | 219.0 | 44.9% | 97.51 | 95.39 | 46.7 | meets | meets |
| 31 | 198.9 | 40.8% | 97.20 | 95.10 | 46.7 | meets | meets |
| 32 | 180.0 | 36.9% | 96.85 | 94.65 | 46.7 | misses (mean) | meets |
| 33 | 162.8 | 33.4% | 96.46 | 94.27 | 46.7 | misses | meets |
| 34 | 147.6 | 30.3% | 96.04 | 93.80 | 46.7 | misses | meets |
| 35 | 133.5 | 27.4% | 95.59 | 93.29 | 46.7 | misses | misses |
| 36 | 121.0 | 24.8% | 95.09 | 92.75 | 46.7 | misses | misses |

Percentages are of the 487.2 MB source. Rows 24, 28, 32 and 36 came from a first run; 29-31 and
33-35 were added to find the edges.

Highest cq that meets each target: `balanced` 31, `smaller` 34. These are the values in
`START_QUALITY["av1_nvenc"]`. Quality is nearly monotonic in cq, so the neighbours of each edge
(32 for balanced, 35 for smaller) are known to miss. These values are specific to this sample:
other footage can sit on either side, which is what the closed loop in `encode_to_target` is for.

Reference runs on the same sample, measured on every 2nd frame (not directly comparable):
SVT-AV1 preset 6 CRF 26 gave 158.5 MB, mean 97.16, worst 1% 94.75; CRF 30 gave 118.0 MB,
96.27 / 93.71. These match the libsvtav1 start values (26 balanced, 30 smaller).

## libsvtav1

Start values 26 (`balanced`) and 30 (`smaller`) come from the reference runs above, not from a
run of this helper.

## av1_qsv and av1_amf

Uncalibrated. They start from the av1_nvenc values (31 and 34) and use their own constant
quality flags (`-global_quality`, and `-rc cqp -qp_i -qp_p`), which mean different things than
NVENC's `-cq`. The closed loop corrects a bad start, at the cost of extra attempts. They need
a calibration run on a PC that has the hardware.

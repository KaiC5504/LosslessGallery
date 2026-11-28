# Start-quality calibration

`encode_to_target` starts each encode at `START_QUALITY[encoder][preset]` and only lowers the
number (higher quality) when VMAF misses the target, so a good start value saves whole
encodes. Targets: `balanced` VMAF mean >= 97.0 and worst 1% >= 94.5; `smaller` mean >= 96.0 and
worst 1% >= 93.5.

## av1_nvenc

Sample: the desk-test sample `1188_raw.MP4` (H.264 8-bit SDR, 1080x1920, 30 fps, 6:09,
487 MB, 11067 frames). Encoder flags as built by `build_command`: `-preset p7 -tune hq -rc vbr
-cq N -b:v 0 -multipass fullres`, 10-bit `p010le`. Run at background priority on 10 of 20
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

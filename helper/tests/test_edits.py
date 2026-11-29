import struct

import pytest

from lgallery_helper import edits
from lgallery_helper.edits import copy_edits

RATE = 0x10000
EMPTY = -1
MDAT = b"samples"


def box(kind: bytes, *parts: bytes) -> bytes:
    body = b"".join(parts)
    return struct.pack(">I4s", 8 + len(body), kind) + body


def full(version: int) -> bytes:
    return bytes([version, 0, 0, 0])


def trak(handler: bytes, media_timescale: int, media_duration: int, duration: int, entries, version: int = 0) -> bytes:
    wide = version == 1
    tkhd = box(
        b"tkhd", full(version), bytes(16 if wide else 8), bytes(8),
        struct.pack(">Q" if wide else ">I", duration), bytes(60),
    )
    entry = ">QqI" if wide else ">IiI"
    edts = b"" if entries is None else box(b"edts", box(
        b"elst", full(version), struct.pack(">I", len(entries)), *(struct.pack(entry, *e) for e in entries),
    ))
    mdhd = box(b"mdhd", full(0), bytes(8), struct.pack(">II", media_timescale, media_duration), bytes(4))
    hdlr = box(b"hdlr", bytes(8), handler, bytes(12))
    return box(b"trak", tkhd, edts, box(b"mdia", mdhd, hdlr))


def movie(path, timescale: int, duration: int, *traks: bytes, version: int = 0, moov_last: bool = False):
    wide = version == 1
    mvhd = box(
        b"mvhd", full(version), bytes(16 if wide else 8),
        struct.pack(">IQ" if wide else ">II", timescale, duration), bytes(80),
    )
    moov, mdat = box(b"moov", mvhd, *traks, box(b"udta", b"kept")), box(b"mdat", MDAT)
    path.write_bytes(box(b"ftyp", b"isom", bytes(4)) + (mdat + moov if moov_last else moov + mdat))
    return path


def video(track_duration: int, entries, version: int = 0) -> bytes:
    return trak(b"vide", 19_200, 3_456_128, track_duration, entries, version)


def audio(track_duration: int, entries, version: int = 0, media_duration: int = 7_938_048) -> bytes:
    return trak(b"soun", 44_100, media_duration, track_duration, entries, version)


# The numbers of a real video: the audio starts 15 ms after the video, and its last 11 ms are trimmed.
def original(tmp_path):
    return movie(
        tmp_path / "in.mp4", 600, 108_004,
        video(108_004, [(108_004, 0, RATE)]),
        audio(108_003, [(9, EMPTY, RATE), (107_994, 0, RATE)]),
    )


def encoded(tmp_path, version: int = 0, **changes):
    return movie(
        tmp_path / "out.mp4", 2_822_400, 508_050_816,
        video(508_050_816, [(508_050_816, 0, RATE)], version),
        audio(508_035_072, [(42_368, EMPTY, RATE), (507_992_704, 0, RATE)], version, **changes),
        version=version,
    )


# A real screen recording: the video's list ends inside the last frame, and the audio has a delay
# and a skipped start that ffmpeg folds into one entry.
def recording(tmp_path):
    return movie(
        tmp_path / "in.mp4", 44_100, 1_403_630,
        video(1_403_630, [(1_403_630, 0, RATE)]),
        audio(1_403_410, [(530, EMPTY, RATE), (1_402_880, 2_112, RATE)]),
    )


def encoded_recording(tmp_path, **layout):
    return movie(
        tmp_path / "out.mp4", 88_200, 2_808_740,
        video(2_808_729, [(2_808_729, 0, RATE)]),
        audio(2_808_740, [(2_808_740, 1_582, RATE)]),
        **layout,
    )


def read(path):
    parsed = edits._movie(path)
    return parsed.duration.value, [(t.duration.value, t.edits) for t in parsed.tracks]


def top_level(path) -> list[tuple[bytes, int]]:
    data = path.read_bytes()
    return [(kind, stop - start) for kind, start, _, stop in edits._boxes(data, 0, len(data))]


@pytest.mark.parametrize("version", [0, 1])
def test_the_audio_track_gets_the_originals_edits_in_its_own_timescale(tmp_path, version):
    src, dst = original(tmp_path), encoded(tmp_path, version)
    layout = top_level(dst)

    assert copy_edits(src, dst) is True

    movie_duration, (picture, sound) = read(dst)
    assert sound == (508_046_112, [(42_336, EMPTY, RATE), (508_003_776, 0, RATE)])
    assert picture == (508_050_816, [(508_050_816, 0, RATE)])
    assert movie_duration == 508_050_816
    assert top_level(dst) == layout, "a list that keeps its size is written in place"


def test_a_list_of_another_length_moves_the_moov_box_to_the_end_and_leaves_the_samples_where_they_were(tmp_path):
    src, dst = recording(tmp_path), encoded_recording(tmp_path)
    before = dst.read_bytes()
    (_, ftyp), (_, moov), (_, mdat) = top_level(dst)

    assert copy_edits(src, dst) is True

    movie_duration, (picture, sound) = read(dst)
    assert picture == (2_807_260, [(2_807_260, 0, RATE)])
    assert sound == (2_806_820, [(1_060, EMPTY, RATE), (2_805_760, 2_112, RATE)])
    assert movie_duration == 2_807_260
    assert top_level(dst) == [(b"ftyp", ftyp), (b"free", moov), (b"mdat", mdat), (b"moov", moov + 12)]
    after = dst.read_bytes()
    assert after[ftyp + moov:ftyp + moov + mdat] == before[ftyp + moov:ftyp + moov + mdat]
    assert box(b"udta", b"kept") in after[ftyp + moov + mdat:]


def test_a_moov_box_already_at_the_end_is_replaced_there(tmp_path):
    src, dst = recording(tmp_path), encoded_recording(tmp_path, moov_last=True)
    (_, ftyp), (_, mdat), (_, moov) = top_level(dst)

    assert copy_edits(src, dst) is True

    assert top_level(dst) == [(b"ftyp", ftyp), (b"mdat", mdat), (b"moov", moov + 12)]
    assert read(dst)[1][1] == (2_806_820, [(1_060, EMPTY, RATE), (2_805_760, 2_112, RATE)])


def test_a_track_without_an_edit_list_gets_the_originals(tmp_path):
    src = original(tmp_path)
    dst = movie(
        tmp_path / "out.mp4", 2_822_400, 508_050_816,
        video(508_050_816, [(508_050_816, 0, RATE)]), audio(508_035_072, None),
    )
    assert copy_edits(src, dst) is True
    assert read(dst)[1][1] == (508_046_112, [(42_336, EMPTY, RATE), (508_003_776, 0, RATE)])


def test_the_video_keeps_where_ffmpeg_starts_it_and_takes_how_long_the_original_shows_it(tmp_path):
    src = movie(tmp_path / "in.mp4", 600, 108_004, video(100_000, [(100_000, 1_200, RATE)]))
    dst = movie(tmp_path / "out.mp4", 2_822_400, 508_050_816, video(508_050_816, [(508_050_816, 0, RATE)]))
    assert copy_edits(src, dst) is True
    assert read(dst) == (470_400_000, [(470_400_000, [(470_400_000, 0, RATE)])])


def test_video_lists_of_different_shapes_are_left_alone(tmp_path):
    src = movie(tmp_path / "in.mp4", 600, 108_004, video(108_004, [(600, EMPTY, RATE), (107_404, 0, RATE)]))
    dst = movie(tmp_path / "out.mp4", 2_822_400, 508_050_816, video(508_050_816, [(508_050_816, 0, RATE)]))
    before = dst.read_bytes()
    assert copy_edits(src, dst) is False
    assert dst.read_bytes() == before


def test_the_movie_duration_follows_its_longest_track(tmp_path):
    src = original(tmp_path)
    dst = movie(
        tmp_path / "out.mp4", 2_822_400, 508_060_000,
        video(508_060_000, [(508_060_000, 0, RATE)]),
        audio(508_035_072, [(42_368, EMPTY, RATE), (507_992_704, 0, RATE)]),
    )
    copy_edits(src, dst)
    assert read(dst)[0] == 508_050_816


def test_a_file_that_already_has_the_originals_edits_is_not_written(tmp_path):
    src, dst = original(tmp_path), encoded(tmp_path)
    copy_edits(src, dst)
    assert copy_edits(src, dst) is False


def test_audio_edits_are_not_copied_onto_a_track_with_other_samples(tmp_path):
    src, dst = original(tmp_path), encoded(tmp_path, media_duration=7_937_024)
    before = dst.read_bytes()
    assert copy_edits(src, dst) is False
    assert dst.read_bytes() == before


def test_a_length_too_large_for_the_track_header_changes_nothing(tmp_path):
    src = movie(
        tmp_path / "in.mp4", 600, 6_000_000,
        audio(6_000_000, [(9, EMPTY, RATE), (5_999_991, 0, RATE)]),
    )
    dst = movie(
        tmp_path / "out.mp4", 2_822_400, 508_035_072,
        audio(508_035_072, [(42_368, EMPTY, RATE), (507_992_704, 0, RATE)]),
    )
    before = dst.read_bytes()
    assert copy_edits(src, dst) is False
    assert dst.read_bytes() == before


@pytest.mark.parametrize("content", [b"", b"not a video", box(b"ftyp", b"isom") + box(b"moov", b"\x00\x00\x00\x09trak")])
def test_a_file_that_is_not_a_readable_mp4_is_left_alone(tmp_path, content):
    src = original(tmp_path)
    dst = tmp_path / "out.mp4"
    dst.write_bytes(content)
    assert copy_edits(src, dst) is False
    assert dst.read_bytes() == content


def test_an_original_that_cannot_be_read_changes_nothing(tmp_path):
    src = tmp_path / "in.mp4"
    src.write_bytes(b"not a video")
    dst = encoded(tmp_path)
    before = dst.read_bytes()
    assert copy_edits(src, dst) is False
    assert dst.read_bytes() == before

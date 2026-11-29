import struct

import pytest

from lgallery_helper import edits
from lgallery_helper.edits import copy_audio_edits

RATE = 0x10000
EMPTY = -1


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
    elst = box(
        b"elst", full(version), struct.pack(">I", len(entries)),
        *(struct.pack(entry, *e) for e in entries),
    )
    mdhd = box(b"mdhd", full(0), bytes(8), struct.pack(">II", media_timescale, media_duration), bytes(4))
    hdlr = box(b"hdlr", bytes(8), handler, bytes(12))
    return box(b"trak", tkhd, box(b"edts", elst), box(b"mdia", mdhd, hdlr))


def movie(path, timescale: int, duration: int, *traks: bytes, version: int = 0):
    wide = version == 1
    mvhd = box(
        b"mvhd", full(version), bytes(16 if wide else 8),
        struct.pack(">IQ" if wide else ">II", timescale, duration), bytes(80),
    )
    path.write_bytes(box(b"ftyp", b"isom", bytes(4)) + box(b"moov", mvhd, *traks) + box(b"mdat", b"samples"))
    return path


def audio(track_duration: int, entries, version: int = 0, media_duration: int = 7_938_048) -> bytes:
    return trak(b"soun", 44_100, media_duration, track_duration, entries, version)


# The numbers of a real video: the audio starts 15 ms after the video, and its last 11 ms are trimmed.
def original(tmp_path):
    return movie(
        tmp_path / "in.mp4", 600, 108_004,
        trak(b"vide", 19_200, 3_456_128, 108_004, [(108_004, 0, RATE)]),
        audio(108_003, [(9, EMPTY, RATE), (107_994, 0, RATE)]),
    )


def encoded(tmp_path, version: int = 0, video: int = 508_050_816, movie_duration: int = 508_050_816, **changes):
    return movie(
        tmp_path / "out.mp4", 2_822_400, movie_duration,
        trak(b"vide", 19_200, 3_456_128, video, [(video, 0, RATE)], version),
        audio(508_035_072, [(42_368, EMPTY, RATE), (507_992_704, 0, RATE)], version, **changes),
        version=version,
    )


def read(path):
    parsed = edits._movie(path)
    return parsed.duration.value, [(t.duration.value, t.edits) for t in parsed.tracks]


@pytest.mark.parametrize("version", [0, 1])
def test_the_audio_track_gets_the_originals_edits_in_its_own_timescale(tmp_path, version):
    src, dst = original(tmp_path), encoded(tmp_path, version)
    size = dst.stat().st_size

    assert copy_audio_edits(src, dst) is True

    movie_duration, (video, sound) = read(dst)
    assert sound == (508_046_112, [(42_336, EMPTY, RATE), (508_003_776, 0, RATE)])
    assert video == (508_050_816, [(508_050_816, 0, RATE)])
    assert movie_duration == 508_050_816
    assert dst.stat().st_size == size
    assert dst.read_bytes().endswith(box(b"mdat", b"samples"))


def test_the_movie_duration_follows_when_the_audio_is_the_longest_track(tmp_path):
    src = original(tmp_path)
    dst = encoded(tmp_path, video=508_000_000, movie_duration=508_035_072)
    copy_audio_edits(src, dst)
    assert read(dst)[0] == 508_046_112


def test_a_file_that_already_has_the_originals_edits_is_not_written(tmp_path):
    src, dst = original(tmp_path), encoded(tmp_path)
    copy_audio_edits(src, dst)
    assert copy_audio_edits(src, dst) is False


def test_edits_are_not_copied_onto_a_track_with_other_samples(tmp_path):
    src, dst = original(tmp_path), encoded(tmp_path, media_duration=7_937_024)
    before = dst.read_bytes()
    assert copy_audio_edits(src, dst) is False
    assert dst.read_bytes() == before


def test_a_list_of_another_length_is_left_alone(tmp_path):
    src = original(tmp_path)
    dst = movie(
        tmp_path / "out.mp4", 2_822_400, 508_050_816,
        trak(b"vide", 19_200, 3_456_128, 508_050_816, [(508_050_816, 0, RATE)]),
        audio(508_035_072, [(508_035_072, 0, RATE)]),
    )
    before = dst.read_bytes()
    assert copy_audio_edits(src, dst) is False
    assert dst.read_bytes() == before


def test_a_value_too_large_for_the_field_is_left_alone(tmp_path):
    src = movie(
        tmp_path / "in.mp4", 600, 6_000_000,
        audio(6_000_000, [(9, EMPTY, RATE), (5_999_991, 0, RATE)]),
    )
    dst = movie(
        tmp_path / "out.mp4", 2_822_400, 508_035_072,
        audio(508_035_072, [(42_368, EMPTY, RATE), (507_992_704, 0, RATE)]),
    )
    before = dst.read_bytes()
    assert copy_audio_edits(src, dst) is False
    assert dst.read_bytes() == before


@pytest.mark.parametrize("content", [b"", b"not a video", box(b"ftyp", b"isom") + box(b"moov", b"\x00\x00\x00\x09trak")])
def test_a_file_that_is_not_a_readable_mp4_is_left_alone(tmp_path, content):
    src = original(tmp_path)
    dst = tmp_path / "out.mp4"
    dst.write_bytes(content)
    assert copy_audio_edits(src, dst) is False
    assert dst.read_bytes() == content


def test_an_original_that_cannot_be_read_changes_nothing(tmp_path):
    src = tmp_path / "in.mp4"
    src.write_bytes(b"not a video")
    dst = encoded(tmp_path)
    before = dst.read_bytes()
    assert copy_audio_edits(src, dst) is False
    assert dst.read_bytes() == before

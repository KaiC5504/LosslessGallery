"""Gives the encoded file the audio edit lists of the original.

The audio samples are copied, but ffmpeg writes its own edit list for them. For a track that
starts after the video it ends the list early by the size of that delay, and it does not keep an
end the original trimmed. Either moves where the audio ends, which the phone checks to 1 ms.
"""
import logging
import struct
from dataclasses import dataclass, field
from pathlib import Path

log = logging.getLogger("lgallery_helper.edits")

_AUDIO = b"soun"


@dataclass
class _Field:
    at: int  # offset in the file
    size: int  # 4 or 8 bytes
    value: int

    def packed(self, value: int) -> bytes:
        return struct.pack(">I" if self.size == 4 else ">Q", value)


@dataclass
class _Track:
    handler: bytes = b""
    media_timescale: int = 0
    media_duration: int = 0
    duration: _Field | None = None
    edits_at: int = 0
    edits_version: int = 0
    # (segment duration in the movie's timescale, media time or -1 for an empty edit, rate as 16.16)
    edits: list[tuple[int, int, int]] = field(default_factory=list)


@dataclass
class _Movie:
    timescale: int
    duration: _Field
    tracks: list[_Track]


def _boxes(data: bytes, start: int, end: int):
    at = start
    while at + 8 <= end:
        size, kind = struct.unpack_from(">I4s", data, at)
        header = 8
        if size == 1:
            size, header = struct.unpack_from(">Q", data, at + 8)[0], 16
        elif size == 0:
            size = end - at
        if size < header or at + size > end:
            raise ValueError("a box runs past its parent")
        yield kind, at + header, at + size
        at += size


def _timed(data: bytes, body: int, base: int, after: int) -> tuple[int, _Field]:
    """The timescale and duration of an mvhd or mdhd, or with `after` the duration of a tkhd."""
    wide = data[body] == 1
    at = body + 4 + (16 if wide else 8) + after
    timescale = 0
    if not after:
        timescale = struct.unpack_from(">I", data, at)[0]
        at += 4
    size = 8 if wide else 4
    value = struct.unpack_from(">Q" if wide else ">I", data, at)[0]
    return timescale, _Field(base + at, size, value)


def _edits(data: bytes, body: int, end: int, base: int, track: _Track) -> None:
    track.edits_version = data[body]
    count = struct.unpack_from(">I", data, body + 4)[0]
    entry = ">QqI" if track.edits_version == 1 else ">IiI"
    if body + 8 + count * struct.calcsize(entry) > end:
        raise ValueError("an edit list runs past its box")
    track.edits_at = base + body + 8
    track.edits = [struct.unpack_from(entry, data, body + 8 + i * struct.calcsize(entry)) for i in range(count)]


def _track(data: bytes, start: int, end: int, base: int) -> _Track:
    track = _Track()
    for kind, body, stop in _boxes(data, start, end):
        if kind == b"tkhd":
            track.duration = _timed(data, body, base, after=8)[1]
        elif kind == b"edts":
            for inner, inner_body, inner_stop in _boxes(data, body, stop):
                if inner == b"elst":
                    _edits(data, inner_body, inner_stop, base, track)
        elif kind == b"mdia":
            for inner, inner_body, _ in _boxes(data, body, stop):
                if inner == b"mdhd":
                    track.media_timescale, length = _timed(data, inner_body, base, after=0)
                    track.media_duration = length.value
                elif inner == b"hdlr":
                    track.handler = data[inner_body + 8:inner_body + 12]
    if track.duration is None:
        raise ValueError("a track has no header")
    return track


def _movie(path: Path) -> _Movie:
    with open(path, "rb") as f:
        size = f.seek(0, 2)
        at = 0
        while at + 8 <= size:
            f.seek(at)
            length, kind = struct.unpack(">I4s", f.read(8))
            header = 8
            if length == 1:
                length, header = struct.unpack(">Q", f.read(8))[0], 16
            elif length == 0:
                length = size - at
            if length < header:
                break
            if kind == b"moov":
                f.seek(at + header)
                data = f.read(length - header)
                return _parse(data, at + header)
            at += length
    raise ValueError("it has no moov box")


def _parse(data: bytes, base: int) -> _Movie:
    header, tracks = None, []
    for kind, body, stop in _boxes(data, 0, len(data)):
        if kind == b"mvhd":
            header = _timed(data, body, base, after=0)
        elif kind == b"trak":
            tracks.append(_track(data, body, stop, base))
    if header is None or not header[0]:
        raise ValueError("it has no movie header")
    return _Movie(header[0], header[1], tracks)


def _patches(original: _Movie, result: _Movie) -> list[tuple[int, bytes]]:
    wanted = [t for t in original.tracks if t.handler == _AUDIO]
    found = [t for t in result.tracks if t.handler == _AUDIO]
    if len(wanted) != len(found):
        return []
    before = max(t.duration.value for t in result.tracks)
    patches = []
    for source, track in zip(wanted, found):
        # The original's edits only mean the same on a track that holds the same samples.
        if (source.media_timescale, source.media_duration) != (track.media_timescale, track.media_duration):
            continue
        edits = [
            ((length * result.timescale + original.timescale // 2) // original.timescale, media, rate)
            for length, media, rate in source.edits
        ]
        if edits == track.edits:
            continue
        # A list of another length would move every box after it, and with them the samples.
        if not edits or len(edits) != len(track.edits):
            log.warning("the audio edit list was left as ffmpeg wrote it: the original's has %d entries, not %d",
                        len(edits), len(track.edits))
            continue
        entry = ">QqI" if track.edits_version == 1 else ">IiI"
        total = sum(length for length, _, _ in edits)
        try:
            packed = b"".join(struct.pack(entry, *edit) for edit in edits)
            patches += [(track.edits_at, packed), (track.duration.at, track.duration.packed(total))]
        except struct.error:
            log.warning("the audio edit list was left as ffmpeg wrote it: the original's does not fit its fields")
            continue
        track.duration.value = total
    after = max(t.duration.value for t in result.tracks)
    if patches and after != before and result.duration.value == before:
        patches.append((result.duration.at, result.duration.packed(after)))
    return patches


def copy_audio_edits(src: Path, dst: Path) -> bool:
    """Write the edit list of each audio track of `src` over the one in `dst`. True when `dst` changed.

    Only numbers are overwritten in place, so nothing in `dst` moves. A file that cannot be read
    as an MP4, or whose lists cannot take the original's, is left as it is: the phone's check
    decides about it.
    """
    try:
        patches = _patches(_movie(src), _movie(dst))
        if not patches:
            return False
        with open(dst, "r+b") as f:
            for at, data in patches:
                f.seek(at)
                f.write(data)
    except (OSError, ValueError, struct.error, IndexError) as exc:
        log.warning("the audio edit list was left as ffmpeg wrote it: %s", exc)
        return False
    return True

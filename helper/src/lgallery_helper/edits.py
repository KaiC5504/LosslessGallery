"""Gives the encoded file the edit lists of the original.

An edit list says which part of a track is shown and when it starts. ffmpeg writes its own: for
audio that starts after the video it ends the list early by the size of that delay, it folds a
delay and a skipped start into one entry, and it does not keep an end the original trimmed. The
phone compares where the audio starts and ends to 1 ms and counts the frames the list shows.
"""
import logging
import struct
from dataclasses import dataclass, field
from pathlib import Path

log = logging.getLogger("lgallery_helper.edits")

_AUDIO, _VIDEO = b"soun", b"vide"
_EMPTY = -1

# (length in the movie's timescale, media time or -1 for an empty edit, rate as 16.16)
Edit = tuple[int, int, int]


@dataclass
class _Field:
    at: int  # offset in the moov box
    size: int  # 4 or 8 bytes
    value: int

    def packed(self, value: int) -> bytes:
        return struct.pack(">I" if self.size == 4 else ">Q", value)


@dataclass
class _Track:
    start: int  # the trak box, as offsets in the moov box
    end: int
    handler: bytes = b""
    media_timescale: int = 0
    media_duration: int = 0
    duration: _Field | None = None
    header_end: int = 0
    edts: tuple[int, int] | None = None
    wide_edits: bool = False
    edits: list[Edit] = field(default_factory=list)


@dataclass
class _Movie:
    at: int  # the moov box in the file
    last: bool  # nothing follows it
    data: bytes  # the whole box
    timescale: int
    duration: _Field
    tracks: list[_Track]


def _boxes(data: bytes, start: int, end: int):
    """(type, where the box starts, where its content starts, where it ends) for each box in the range."""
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
        yield kind, at, at + header, at + size
        at += size


def _timed(data: bytes, body: int, skipped: int, has_timescale: bool) -> tuple[int, _Field]:
    """The timescale (0 when the box has none) and the duration field of an mvhd, mdhd or tkhd."""
    wide = data[body] == 1
    at = body + 4 + (16 if wide else 8) + skipped
    timescale = 0
    if has_timescale:
        timescale = struct.unpack_from(">I", data, at)[0]
        at += 4
    value = struct.unpack_from(">Q" if wide else ">I", data, at)[0]
    return timescale, _Field(at, 8 if wide else 4, value)


def _edits(data: bytes, body: int, end: int) -> list[Edit]:
    entry = ">QqI" if data[body] == 1 else ">IiI"
    count = struct.unpack_from(">I", data, body + 4)[0]
    if body + 8 + count * struct.calcsize(entry) > end:
        raise ValueError("an edit list runs past its box")
    return [struct.unpack_from(entry, data, body + 8 + i * struct.calcsize(entry)) for i in range(count)]


def _track(data: bytes, start: int, body: int, end: int) -> _Track:
    track = _Track(start, end)
    if body - start != 8:
        raise ValueError("a track box is larger than expected")
    for kind, at, inner, stop in _boxes(data, body, end):
        if kind == b"tkhd":
            track.duration = _timed(data, inner, skipped=8, has_timescale=False)[1]
            track.header_end = stop
        elif kind == b"edts":
            track.edts = (at, stop)
            for child, _, child_body, child_stop in _boxes(data, inner, stop):
                if child == b"elst":
                    track.wide_edits = data[child_body] == 1
                    track.edits = _edits(data, child_body, child_stop)
        elif kind == b"mdia":
            for child, _, child_body, _ in _boxes(data, inner, stop):
                if child == b"mdhd":
                    track.media_timescale, length = _timed(data, child_body, skipped=0, has_timescale=True)
                    track.media_duration = length.value
                elif child == b"hdlr":
                    track.handler = data[child_body + 8:child_body + 12]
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
            if length == 1:
                length = struct.unpack(">Q", f.read(8))[0]
                if kind == b"moov":
                    raise ValueError("its moov box is larger than expected")
            elif length == 0:
                length = size - at
            if length < 8:
                break
            if kind == b"moov":
                f.seek(at)
                return _parse(f.read(length), at, at + length == size)
            at += length
    raise ValueError("it has no moov box")


def _parse(data: bytes, at: int, last: bool) -> _Movie:
    header, tracks = None, []
    for kind, start, body, stop in _boxes(data, 8, len(data)):
        if kind == b"mvhd":
            header = _timed(data, body, skipped=0, has_timescale=True)
        elif kind == b"trak":
            tracks.append(_track(data, start, body, stop))
    if header is None or not header[0]:
        raise ValueError("it has no movie header")
    return _Movie(at, last, data, header[0], header[1], tracks)


def _lead(edits: list[Edit]) -> int:
    """How many empty edits the list starts with, when one edit of the track follows them; else -1."""
    empties = sum(1 for _, media, _ in edits[:-1] if media == _EMPTY)
    return empties if edits and empties == len(edits) - 1 and edits[-1][1] != _EMPTY else -1


def _wanted(original: _Movie, result: _Movie) -> dict[int, list[Edit]]:
    """The edit list each track of the result should have, by its place in `result.tracks`, where it differs."""

    def scaled(length: int) -> int:
        return (length * result.timescale + original.timescale // 2) // original.timescale

    wanted = {}
    for handler in (_AUDIO, _VIDEO):
        theirs = [t for t in original.tracks if t.handler == handler]
        ours = [(i, t) for i, t in enumerate(result.tracks) if t.handler == handler]
        if len(theirs) != len(ours):
            continue
        for source, (i, track) in zip(theirs, ours):
            if not source.edits:
                continue
            if handler == _AUDIO:
                # The samples are copied, so the original's list means the same on them.
                if (source.media_timescale, source.media_duration) != (track.media_timescale, track.media_duration):
                    continue
                edits = [(scaled(length), media, rate) for length, media, rate in source.edits]
            else:
                # The frames are new and ffmpeg has already moved them to start where the original's
                # list starts, so only how long each part lasts is taken over.
                if _lead(source.edits) < 0 or _lead(source.edits) != _lead(track.edits):
                    continue
                edits = [
                    (scaled(length), media, rate)
                    for (length, _, _), (_, media, rate) in zip(source.edits, track.edits)
                ]
            if edits != track.edits:
                wanted[i] = edits
    return wanted


def _box(kind: bytes, body: bytes) -> bytes:
    return struct.pack(">I4s", 8 + len(body), kind) + body


def _edts(edits: list[Edit], wide: bool) -> bytes:
    # A list that keeps its width and its length keeps its size, and the file is then changed in place.
    wide = wide or any(
        length > 0xFFFFFFFF or not -0x80000000 <= media <= 0x7FFFFFFF for length, media, _ in edits
    )
    entries = b"".join(struct.pack(">QqI" if wide else ">IiI", *edit) for edit in edits)
    return _box(b"edts", _box(b"elst", bytes([int(wide), 0, 0, 0]) + struct.pack(">I", len(edits)) + entries))


def _rebuilt(movie: _Movie, wanted: dict[int, list[Edit]]) -> bytes:
    data = bytearray(movie.data)
    before = max(t.duration.value for t in movie.tracks)
    for i, edits in wanted.items():
        length = movie.tracks[i].duration
        length.value = sum(part for part, _, _ in edits)
        data[length.at:length.at + length.size] = length.packed(length.value)
    after = max(t.duration.value for t in movie.tracks)
    if movie.duration.value == before:
        data[movie.duration.at:movie.duration.at + movie.duration.size] = movie.duration.packed(after)

    body, at = bytearray(), 8
    for i, track in enumerate(movie.tracks):
        body += data[at:track.start]
        at = track.end
        if i not in wanted:
            body += data[track.start:track.end]
            continue
        # The list goes where the old one was, or straight after the track header.
        cut = track.edts or (track.header_end, track.header_end)
        edts = _edts(wanted[i], track.wide_edits)
        body += _box(b"trak", bytes(data[track.start + 8:cut[0]]) + edts + bytes(data[cut[1]:track.end]))
    return _box(b"moov", bytes(body + data[at:]))


def copy_edits(src: Path, dst: Path) -> bool:
    """Give the audio and video tracks of `dst` the edit lists of `src`. True when `dst` changed.

    Audio takes the original's list whole. Video takes how long each part lasts, when both lists
    have the same shape. No sample moves: a moov box that keeps its size is written in place, one
    that does not is written at the end of the file and the old one becomes free space. A file
    that cannot be read as an MP4 is left as it is, for the phone's check to judge.
    """
    try:
        movie = _movie(dst)
        wanted = _wanted(_movie(src), movie)
        if not wanted:
            return False
        moov = _rebuilt(movie, wanted)
        with open(dst, "r+b") as f:
            if len(moov) == len(movie.data):
                f.seek(movie.at)
                f.write(moov)
            elif movie.last:
                f.seek(movie.at)
                f.truncate()
                f.write(moov)
            else:
                f.seek(0, 2)
                f.write(moov)
                f.flush()
                f.seek(movie.at + 4)
                f.write(b"free")
    except (OSError, ValueError, struct.error, IndexError) as exc:
        log.warning("the edit lists were left as ffmpeg wrote them: %s", exc)
        return False
    return True

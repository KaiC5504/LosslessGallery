import argparse
import json
import sys
from dataclasses import asdict
from pathlib import Path

from .encode import START_QUALITY, TARGETS, encode_to_target
from .ffmpeg import HelperError, probe


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="lgallery-helper", description="Lossless Gallery PC helper")
    commands = parser.add_subparsers(dest="command", required=True)

    show = commands.add_parser("probe", help="print what ffprobe finds in a video")
    show.add_argument("file", type=Path)

    enc = commands.add_parser("encode", help="encode a video to AV1 and measure the quality")
    enc.add_argument("input", type=Path)
    enc.add_argument("output", type=Path)
    enc.add_argument("--preset", choices=sorted(TARGETS), default="balanced")
    enc.add_argument("--encoder", choices=["auto", *START_QUALITY], default="auto")
    enc.add_argument(
        "--full-speed", action="store_true",
        help="use every core at normal priority instead of half the cores in the background",
    )
    return parser


def _progress_printer():
    if not sys.stderr.isatty():
        return None

    def show(fraction: float) -> None:
        print(f"\rencoding {fraction:4.0%}", end="", file=sys.stderr, flush=True)

    return show


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.command == "probe":
            print(json.dumps(asdict(probe(args.file)), indent=2))
        else:
            progress = _progress_printer()
            report = encode_to_target(
                args.input, args.output, args.preset, args.encoder, args.full_speed, progress
            )
            if progress:
                print(file=sys.stderr)
            print(json.dumps(asdict(report), indent=2))
    except HelperError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

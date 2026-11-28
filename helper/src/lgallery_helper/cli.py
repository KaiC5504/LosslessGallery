import argparse
import asyncio
import json
import logging
import socket
import sys
from dataclasses import asdict
from pathlib import Path

from . import jobs, netcheck, pairing, server
from .encode import START_QUALITY, TARGETS, encode_to_target
from .ffmpeg import HelperError, probe

CODE_NOTE = "It works once, for 10 minutes."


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

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--config-dir", type=Path, help="where the certificate, paired devices and work folder live")

    network = argparse.ArgumentParser(add_help=False)
    network.add_argument("--port", type=int, default=server.DEFAULT_PORT)
    network.add_argument("--host", help="the address of this PC to put in the QR code (default: the one on your Wi-Fi)")

    serve = commands.add_parser("serve", parents=[common, network], help="listen for your iPhone on the local network")
    serve.add_argument("--work-dir", type=Path, help="where videos are received and converted (default: work, in the config folder)")
    serve.add_argument("--bind", action="append", help="listen on this address only; repeat for several (default: every private address of this PC)")
    serve.add_argument("--encoder", choices=["auto", *START_QUALITY], default="auto")
    serve.add_argument(
        "--full-speed", action="store_true",
        help="use every core at normal priority instead of half the cores in the background",
    )

    commands.add_parser("pair", parents=[common, network], help="show a new QR code for pairing an iPhone")

    devices = commands.add_parser("devices", parents=[common], help="list the paired iPhones")
    devices.add_argument("--remove", metavar="NAME", help="forget a paired iPhone; its token stops working")
    return parser


def _progress_printer():
    if not sys.stderr.isatty():
        return None

    def show(fraction: float) -> None:
        print(f"\rencoding {fraction:4.0%}", end="", file=sys.stderr, flush=True)

    return show


def _show_qr(host: str, port: int, cert: pairing.CertInfo, code: str, name: str) -> None:
    reconfigure = getattr(sys.stdout, "reconfigure", None)
    if reconfigure:
        reconfigure(encoding="utf-8", errors="replace")
    print(pairing.qr_text(pairing.pairing_payload(host, port, cert.fingerprint, code, name)))
    print("On your iPhone, open Lossless Gallery > Settings > Pair with PC and scan this code.")
    print(CODE_NOTE)


def _check_private(addresses: list[str], what: str) -> None:
    for address in addresses:
        if not netcheck.is_allowed_peer(address):
            raise HelperError(f"{what} {address} is not a private network address; the helper never listens on the internet.")


def _certificate(config: Path, addresses: list[str]) -> pairing.CertInfo:
    return pairing.ensure_certificate(config, socket.gethostname(), addresses)


def _advertised_host(args: argparse.Namespace, candidates: list[str]) -> str:
    if args.host:
        _check_private([args.host], "The host")
        return args.host
    if not candidates:
        raise HelperError("This PC has no private network address. Connect to your Wi-Fi, or pass --host.")
    return candidates[0]


def _pair(args: argparse.Namespace) -> None:
    config = args.config_dir or pairing.config_dir()
    host = _advertised_host(args, netcheck.lan_addresses())
    cert = _certificate(config, [host])
    code = pairing.PairingCodes(config / "pairing-codes.json").issue()
    _show_qr(host, args.port, cert, code, socket.gethostname())


def _devices(args: argparse.Namespace) -> None:
    store = pairing.DeviceStore((args.config_dir or pairing.config_dir()) / "devices.json")
    if args.remove:
        if not store.remove(args.remove):
            raise HelperError(f"No paired device is called '{args.remove}'.")
        print(f"Removed {args.remove}.")
        return
    paired = store.devices()
    if not paired:
        print("No device is paired. Run `lgallery-helper pair` to pair one.")
    for device in paired:
        print(f"{device.name}  (paired {device.created})")


def _serve(args: argparse.Namespace) -> None:
    config = args.config_dir or pairing.config_dir()
    work = args.work_dir or config / "work"
    lan = netcheck.lan_addresses()
    addresses = args.bind or lan
    if not addresses:
        raise HelperError("This PC has no private network address. Connect to your Wi-Fi, or pass --bind.")
    _check_private(addresses, "The address")
    host = _advertised_host(args, addresses)
    name = socket.gethostname()
    cert = _certificate(config, sorted({*addresses, host}))

    store = jobs.JobStore(work)
    runner = jobs.JobRunner(store, encode_to_target, args.encoder, args.full_speed)
    encoders = server.detect_encoders()
    app = server.create_app(
        devices=pairing.DeviceStore(config / "devices.json"),
        codes=pairing.PairingCodes(config / "pairing-codes.json"),
        store=store, runner=runner, helper_name=name, encoders=encoders,
    )

    def ready() -> None:
        for address in addresses:
            print(f"Listening on https://{address}:{args.port}")
        print(f"Certificate fingerprint (SHA-256): {cert.fingerprint}")
        print(f"Work folder: {work}")
        found = encoders()
        print(f"AV1 encoders: {', '.join(found) if found else 'none found; is ffmpeg installed?'}")
        if pairing.DeviceStore(config / "devices.json").devices():
            print("Paired. To add another iPhone, run `lgallery-helper pair`.")
        else:
            _show_qr(host, args.port, cert, pairing.PairingCodes(config / "pairing-codes.json").issue(), name)
        print("Press Ctrl+C to stop.", flush=True)

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S")
    try:
        asyncio.run(server.serve(app, addresses, args.port, cert, ready))
    except KeyboardInterrupt:
        print("Stopped.")
    except OSError as exc:
        raise HelperError(f"The helper could not listen on port {args.port}: {exc}") from exc


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.command == "probe":
            print(json.dumps(asdict(probe(args.file)), indent=2))
        elif args.command == "serve":
            _serve(args)
        elif args.command == "pair":
            _pair(args)
        elif args.command == "devices":
            _devices(args)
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

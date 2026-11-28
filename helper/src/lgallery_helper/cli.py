import argparse
import asyncio
import ipaddress
import json
import logging
import socket
import sys
from dataclasses import asdict
from functools import partial
from pathlib import Path

from . import backup, config, jobs, netcheck, pairing, server
from .encode import DEBUG_PRESET, START_QUALITY, TARGETS, encode_to_target
from .ffmpeg import HelperError, probe

CODE_NOTE = "It works once, for 10 minutes."
DEBUG_FLAG_HELP = (
    f"accept the {DEBUG_PRESET} preset, which deliberately makes a poor encode "
    "to test that the phone rejects it"
)


def _allows_debug_presets(argv: list[str] | None) -> bool:
    # Read ahead so that without the flag the debug preset is just another unknown choice to argparse.
    scan = argparse.ArgumentParser(add_help=False)
    scan.add_argument("--allow-debug-presets", action="store_true")
    return scan.parse_known_args(argv)[0].allow_debug_presets


def _encoder_function(allow_debug_presets: bool):
    return partial(encode_to_target, allow_debug_presets=True) if allow_debug_presets else encode_to_target


def _parser(allow_debug_presets: bool = False) -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="lgallery-helper", description="Lossless Gallery PC helper")
    commands = parser.add_subparsers(dest="command", required=True)

    show = commands.add_parser("probe", help="print what ffprobe finds in a video")
    show.add_argument("file", type=Path)

    enc = commands.add_parser("encode", help="encode a video to AV1 and measure the quality")
    enc.add_argument("input", type=Path)
    enc.add_argument("output", type=Path)
    presets = [*sorted(TARGETS), *([DEBUG_PRESET] if allow_debug_presets else [])]
    enc.add_argument("--preset", choices=presets, default="balanced")
    enc.add_argument("--encoder", choices=["auto", *START_QUALITY], default="auto")
    enc.add_argument(
        "--full-speed", action="store_true",
        help="use every core at normal priority instead of half the cores in the background",
    )
    enc.add_argument("--allow-debug-presets", action="store_true", help=DEBUG_FLAG_HELP)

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
    serve.add_argument("--allow-debug-presets", action="store_true", help=DEBUG_FLAG_HELP)
    keeping = serve.add_mutually_exclusive_group()
    keeping.add_argument(
        "--backup-dir", type=Path, metavar="PATH",
        help="keep a copy of every original the phone sends in this folder; remembered for later starts",
    )
    keeping.add_argument("--no-backup", action="store_true", help="stop keeping originals (the folder is left as it is)")

    commands.add_parser("pair", parents=[common, network], help="show a new QR code for pairing an iPhone")

    kept = commands.add_parser("backup", help="the folder where originals are kept")
    kept_commands = kept.add_subparsers(dest="backup_command", required=True)
    kept_commands.add_parser("show", parents=[common], help="print the backup folder and its free space")
    kept_commands.add_parser(
        "verify", parents=[common], help="re-hash every backed-up original against its note; changes nothing"
    )

    devices = commands.add_parser("devices", parents=[common], help="list the paired iPhones")
    devices.add_argument(
        "--remove", metavar="ID", help="forget a paired iPhone by its id (or its name, if only one has it); its token stops working"
    )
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


def _check_host(host: str, binds: list[str] | None) -> None:
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    if isinstance(address, ipaddress.IPv4Address):
        if netcheck.is_private_address(host):
            return
        if address.is_loopback and any(netcheck.is_allowed_peer(b) and ipaddress.ip_address(b).is_loopback for b in binds or []):
            return
    raise HelperError(f"--host must be a private IPv4 address of this PC such as 192.168.1.20, not '{host}'.")


def _advertised_host(args: argparse.Namespace, candidates: list[str]) -> str:
    if args.host:
        _check_host(args.host, getattr(args, "bind", None))
        return args.host
    if not candidates:
        raise HelperError("This PC has no private network address. Connect to your Wi-Fi, or pass --host.")
    return candidates[0]


def _warn_if_unreachable(args: argparse.Namespace, listening: list[str]) -> None:
    if args.host and args.host not in listening:
        print(
            f"warning: {args.host} is not one of this PC's addresses the helper listens on "
            f"({', '.join(listening) or 'none'}); the phone may not reach it.",
            file=sys.stderr,
        )


def _pair(args: argparse.Namespace) -> None:
    config = args.config_dir or pairing.config_dir()
    lan = netcheck.lan_addresses()
    host = _advertised_host(args, lan)
    _warn_if_unreachable(args, lan)
    cert = _certificate(config, [host])
    code = pairing.PairingCodes(config / "pairing-codes.json").issue()
    _show_qr(host, args.port, cert, code, socket.gethostname())


def _devices(args: argparse.Namespace) -> None:
    store = pairing.DeviceStore((args.config_dir or pairing.config_dir()) / "devices.json")
    if args.remove:
        matches = store.find(args.remove)
        if not matches:
            raise HelperError(
                f"No paired device has the id or name '{args.remove}'. Run `lgallery-helper devices` to see them."
            )
        if len(matches) > 1:
            listed = "; ".join(f"{d.id} (paired {d.created})" for d in matches)
            raise HelperError(f"More than one device is called '{args.remove}'. Remove one by its id: {listed}.")
        store.remove(matches[0].id)
        print(f"Removed {matches[0].name} ({matches[0].id}).")
        return
    paired = store.devices()
    if not paired:
        print("No device is paired. Run `lgallery-helper pair` to pair one.")
    for device in paired:
        print(f"{device.id}  {device.name}  (paired {device.created})")


def _gigabytes(count: int) -> str:
    return f"{count / 1e9:.1f} GB"


def _check_apart(folder: Path, work: Path) -> None:
    folder, work = folder.resolve(), work.resolve()
    if folder == work or folder.is_relative_to(work) or work.is_relative_to(folder):
        raise HelperError(f"The backup folder {folder} must be outside the work folder {work}.")


def _backup_folder(args: argparse.Namespace, config_dir: Path, work: Path) -> backup.BackupFolder | None:
    if args.backup_dir is not None:
        chosen = args.backup_dir.expanduser().resolve()
        _check_apart(chosen, work)
        try:
            chosen.mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            raise HelperError(f"Could not create the backup folder {chosen}: {exc.strerror or exc}") from exc
        backup.check_usable(chosen)
        config.set_backup_dir(config_dir, chosen)
    elif args.no_backup:
        config.set_backup_dir(config_dir, None)
    folder = config.load(config_dir).backup_dir
    if folder is None:
        return None
    _check_apart(folder, work)
    backup.check_usable(folder)
    swept = backup.sweep_partials(folder)
    if swept:
        print(f"Removed {swept} partial file(s) an interrupted backup left in {folder}.")
    return backup.BackupFolder(folder, server.HELPER_VERSION)


def _backup(args: argparse.Namespace) -> int:
    folder = config.load(args.config_dir or pairing.config_dir()).backup_dir
    if args.backup_command == "show":
        if folder is None:
            print("No backup folder is set. Start the helper with `lgallery-helper serve --backup-dir PATH` to keep originals.")
            return 0
        print(f"Backup folder: {folder}")
        try:
            print(f"Free space: {_gigabytes(backup.free_bytes(folder))}")
        except OSError:
            print("Free space: unknown; the folder is not there. Is its drive connected?")
        return 0

    if folder is None:
        raise HelperError("No backup folder is set, so there is nothing to verify.")
    if not folder.is_dir():
        raise HelperError(f"The backup folder {folder} is not there. Is its drive connected?")
    report = backup.verify(folder)
    print(f"Checked {report.checked} backed-up original(s) in {folder}.")
    for path in report.mismatched:
        print(f"Changed since it was backed up: {path}")
    for path in report.missing:
        print(f"Missing (its note is there, the video is not): {path}")
    if report.unnoted:
        print("Videos with no note beside them (an interrupted backup, or a file put there by hand):")
        for path in report.unnoted:
            print(f"  {path}")
    if report.bad_notes:
        print("Notes that cannot be read, so whatever they describe was not checked:")
        for path in report.bad_notes:
            print(f"  {path}")
    if report.unlistable:
        print("Folders that could not be listed, so nothing inside them was checked:")
        for path in report.unlistable:
            print(f"  {path}")
    if report.mismatched or report.missing or report.unnoted or report.bad_notes or report.unlistable:
        return 1
    if report.checked == 0:
        print("There was nothing to check: no backed-up original has a note in this folder. Is it the right folder?")
        return 1
    print("Every one matches its note.")
    return 0


def _serve(args: argparse.Namespace) -> None:
    config_dir = args.config_dir or pairing.config_dir()
    work = args.work_dir or config_dir / "work"
    lan = netcheck.lan_addresses()
    addresses = args.bind or lan
    if not addresses:
        raise HelperError("This PC has no private network address. Connect to your Wi-Fi, or pass --bind.")
    _check_private(addresses, "The address")
    host = _advertised_host(args, addresses)
    _warn_if_unreachable(args, addresses)
    kept = _backup_folder(args, config_dir, work)
    name = socket.gethostname()
    cert = _certificate(config_dir, sorted({*addresses, host}))

    store = jobs.JobStore(work)
    runner = jobs.JobRunner(
        store, _encoder_function(args.allow_debug_presets), args.encoder, args.full_speed, backup=kept
    )
    encoders = server.detect_encoders()
    app = server.create_app(
        devices=pairing.DeviceStore(config_dir / "devices.json"),
        codes=pairing.PairingCodes(config_dir / "pairing-codes.json"),
        store=store, runner=runner, helper_name=name, encoders=encoders,
        allow_debug_presets=args.allow_debug_presets,
    )

    def ready() -> None:
        for address in addresses:
            print(f"Listening on https://{address}:{args.port}")
        print(f"Certificate fingerprint (SHA-256): {cert.fingerprint}")
        print(f"Work folder: {work}")
        if kept is not None:
            try:
                room = f"{_gigabytes(kept.free_bytes())} free"
            except OSError:
                room = "free space unknown"
            print(f"Backup folder: {kept.root} ({room}); every original sent for conversion is kept there.")
        found = encoders()
        print(f"AV1 encoders: {', '.join(found) if found else 'none found; is ffmpeg installed?'}")
        if args.allow_debug_presets:
            print(f"Debug presets are on: the {DEBUG_PRESET} preset makes a deliberately poor encode.")
        if pairing.DeviceStore(config_dir / "devices.json").devices():
            print("Paired. To add another iPhone, run `lgallery-helper pair`.")
        else:
            _show_qr(host, args.port, cert, pairing.PairingCodes(config_dir / "pairing-codes.json").issue(), name)
        print("Press Ctrl+C to stop.", flush=True)

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S")
    try:
        asyncio.run(server.serve(app, addresses, args.port, cert, ready))
    except KeyboardInterrupt:
        print("Stopped.")
    except OSError as exc:
        raise HelperError(f"The helper could not listen on port {args.port}: {exc}") from exc


def main(argv: list[str] | None = None) -> int:
    args = _parser(_allows_debug_presets(argv)).parse_args(argv)
    try:
        if args.command == "probe":
            print(json.dumps(asdict(probe(args.file)), indent=2))
        elif args.command == "serve":
            _serve(args)
        elif args.command == "pair":
            _pair(args)
        elif args.command == "devices":
            _devices(args)
        elif args.command == "backup":
            return _backup(args)
        else:
            progress = _progress_printer()
            report = _encoder_function(args.allow_debug_presets)(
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

#!/usr/bin/env python3
"""Build the ad hoc IPA on GitHub Actions and put it on the iPhone (.github/workflows/ipa.yml).

    python scripts/ipa.py build [--create-signing] [--checks-only]
    python scripts/ipa.py status [RUN_ID]    # one look at a run (default: the latest)
    python scripts/ipa.py install RUN_ID [--wifi]   # download, decrypt, install, clean up

There is no watch: the owner's GitHub account gets rate-limited, so a run is checked once
when its state matters (exit 0 passed, 1 failed, 2 still going), never polled.

build hands origin/main's head to the workflow, and refuses unless the tree is clean, HEAD is
origin/main, and the `signing` environment is locked to main with its secrets in place.
--create-signing registers the bundle id and creates the profile (first build) or renews an
expired certificate. --checks-only runs the checks and stops before signing.

install needs the IPA passphrase in LG_IPA_PASSPHRASE or in
~/.lossless-gallery/ipa-passphrase, and the iPhone connected and trusted. --wifi reaches an
unlocked iPhone on the same Wi-Fi instead of over USB (needs "Sync with this iPhone over Wi-Fi"
ticked once in iTunes or Apple Devices). It never prints the
passphrase, and removes the decrypted IPA and the download whether or not the install worked.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = "KaiC5504/LosslessGallery"
WORKFLOW = "ipa.yml"
ENVIRONMENT = "signing"
SECRETS = {
    "APP_STORE_CONNECT_ISSUER_ID",
    "APP_STORE_CONNECT_KEY_IDENTIFIER",
    "APP_STORE_CONNECT_PRIVATE_KEY",
    "CERT_KEY_B64",
    "SIGNING_NAME",
    "IPA_PASSPHRASE",
}
# The workflow's run-name starts with one of these.
BUILD = "IPA build"
CHECKS = "IPA checks"
FIELDS = "databaseId,displayTitle,status,conclusion,headSha,headBranch,event,url"

ROOT = Path(__file__).resolve().parents[1]
WORK_DIR = ROOT / "build" / "ipa"
ARTIFACT = "ipa-encrypted"
PASSPHRASE_FILE = Path.home() / ".lossless-gallery" / "ipa-passphrase"
# Pinned so a hijacked or broken release cannot arrive unseen; it runs with the iPhone attached.
PYMOBILEDEVICE3 = "pymobiledevice3==11.66.1"
SECRET_VARIABLES = ("LG_IPA_PASSPHRASE", "IPA_PASSPHRASE")

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")


def run(*args: str) -> str:
    result = subprocess.run(list(args), capture_output=True, text=True, encoding="utf-8",
                            errors="replace")
    if result.returncode != 0:
        raise SystemExit(f"{' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result.stdout


def git(*args: str) -> str:
    return run("git", "-C", str(ROOT), *args).strip()


def runs(limit: int = 20) -> list[dict]:
    return json.loads(run("gh", "run", "list", "-R", REPO, "--workflow", WORKFLOW,
                          "--limit", str(limit), "--json", FIELDS))


def view(run_id: int | str, fields: str = FIELDS) -> dict:
    return json.loads(run("gh", "run", "view", str(run_id), "-R", REPO, "--json", fields))


def failed(run_: dict) -> bool:
    return run_["status"] == "completed" and run_["conclusion"] != "success"


ANSI = re.compile(r"\x1b\[[0-9;]*m")
STAMP = re.compile(r"^﻿?\d{4}-\d\d-\d\dT[\d:.]+Z ")
ERROR = re.compile(r"\berror:|❌")
WORKSPACE = re.compile(r"/Users/runner/work/[^/]+/[^/]+/")


def failures(log: str) -> list[tuple[str, list[str], list[str]]]:
    """Each failed step of `gh run view --log-failed`: its name, every error line once, and
    its last lines for a step that printed no error line."""
    steps: dict[str, list[str]] = {}
    for raw in log.splitlines():
        job, _, rest = raw.partition("\t")
        step, _, text = rest.partition("\t")
        text = WORKSPACE.sub("", STAMP.sub("", ANSI.sub("", text))).rstrip()
        if text:
            steps.setdefault(f"{job} / {step}", []).append(text)
    return [(name, list(dict.fromkeys(line for line in lines if ERROR.search(line))), lines[-25:])
            for name, lines in steps.items()]


def report(run_: dict) -> None:
    state = run_["conclusion"] or run_["status"]
    print(f"run     {run_['databaseId']}  {state}")
    print(f"title   {run_['displayTitle']}")
    print(f"url     {run_['url']}")
    for job in view(run_["databaseId"], "jobs")["jobs"]:
        print(f"\n{job['name']}: {job['conclusion'] or job['status']}")
        for step in job["steps"]:
            step_state = step["conclusion"] or step["status"]
            marker = ("x" if step_state in {"failure", "cancelled", "timed_out"}
                      else "-" if step_state in {"skipped", "pending", "queued"} else "+")
            print(f"  {marker} {step['name']}: {step_state}")
    if failed(run_):
        log = subprocess.run(["gh", "run", "view", str(run_["databaseId"]), "-R", REPO,
                              "--log-failed"], capture_output=True, text=True,
                             encoding="utf-8", errors="replace").stdout
        for name, errors, tail in failures(log):
            if errors:
                print(f"\n--- {name}: {len(errors)} error line(s) ---")
                print("\n".join(errors))
            else:
                print(f"\n--- {name}: last {len(tail)} lines ---")
                print("\n".join(tail))
    elif run_["conclusion"] == "success" and run_["displayTitle"].startswith(BUILD):
        print(f"\nInstall it: python scripts/ipa.py install {run_['databaseId']}")


def environment_problems(need_secrets: bool) -> list[str]:
    """The secrets are only as safe as this environment's lock to main."""
    env = json.loads(run("gh", "api", f"repos/{REPO}/environments/{ENVIRONMENT}"))
    policy = env.get("deployment_branch_policy") or {}
    problems = []
    if not policy.get("custom_branch_policies") or policy.get("protected_branches"):
        problems.append(f"environment {ENVIRONMENT} isn't limited to chosen branches")
    else:
        branches = json.loads(run("gh", "api",
                                  f"repos/{REPO}/environments/{ENVIRONMENT}/deployment-branch-policies"))
        names = sorted(p["name"] for p in branches.get("branch_policies", []))
        if names != ["main"]:
            problems.append(f"environment {ENVIRONMENT} allows {names}, not just main")
    if need_secrets:
        names = {s["name"] for s in json.loads(run("gh", "secret", "list", "--env", ENVIRONMENT,
                                                    "-R", REPO, "--json", "name"))}
        problems += [f"environment {ENVIRONMENT} has no secret {n}" for n in sorted(SECRETS - names)]
    return problems


def source_problems() -> list[str]:
    """What is built is origin/main's head, so it must be exactly what is committed here."""
    problems = []
    if git("status", "--porcelain"):
        problems.append("the working tree has uncommitted changes")
    git("fetch", "-q", "origin", "main")
    head, main = git("rev-parse", "HEAD"), git("rev-parse", "origin/main")
    if head != main:
        problems.append(f"HEAD ({head[:8]}) is not origin/main ({main[:8]}): push or pull first")
    return problems


def dispatched_run(output: str, known: set[int], sha: str) -> dict | None:
    """The run `gh workflow run` just made. Its title is the bare workflow name until
    GitHub evaluates run-name, so wait for the sha to show up in it."""
    match = re.search(r"/actions/runs/(\d+)", output)
    for _ in range(40):
        try:
            if match:
                found = view(match.group(1))
                if sha in found["displayTitle"]:
                    return found
            else:
                new = [r for r in runs(10)
                       if r["databaseId"] not in known and sha in r["displayTitle"]]
                if new:
                    return new[0]
        except SystemExit:
            pass
        time.sleep(3)
    return None


def cmd_status(run_id: str | None) -> int:
    if run_id is None:
        latest = runs(1)
        if not latest:
            print("No IPA runs yet.")
            return 0
        current = latest[0]
    else:
        current = view(run_id)
    report(current)
    if current["status"] != "completed":
        return 2
    return 1 if failed(current) else 0


def cmd_build(create_signing: bool, checks_only: bool) -> int:
    problems = source_problems() + environment_problems(need_secrets=not checks_only)
    if problems:
        print("Not starting:\n" + "\n".join(f"  - {p}" for p in problems))
        return 1
    sha = git("rev-parse", "origin/main")
    before = runs(10)
    busy = [r for r in before if r["status"] != "completed"]
    if busy:
        print(f"run {busy[0]['databaseId']} is still {busy[0]['status']}: {busy[0]['url']}")
        return 1

    output = run("gh", "workflow", "run", WORKFLOW, "-R", REPO, "--ref", "main",
                 "-f", f"sha={sha}",
                 "-f", f"create_signing={'true' if create_signing else 'false'}",
                 "-f", f"checks_only={'true' if checks_only else 'false'}")
    new = dispatched_run(output, {r["databaseId"] for r in before}, sha)
    if not new:
        print("Dispatched, but the run hasn't appeared yet; check `ipa.py status` later.")
        return 0
    want = CHECKS if checks_only else BUILD
    if not new["displayTitle"].startswith(want):
        run("gh", "run", "cancel", str(new["databaseId"]), "-R", REPO)
        print(f"run {new['databaseId']} came up as {new['displayTitle']!r}, not {want!r}; "
              "cancelled it.")
        return 1
    print(f"started run {new['databaseId']} on {sha[:8]}" + (" (checks only)" if checks_only else ""))
    print(new["url"])
    return 0


def passphrase() -> str:
    value = os.environ.get("LG_IPA_PASSPHRASE")
    if not value and PASSPHRASE_FILE.is_file():
        value = PASSPHRASE_FILE.read_text(encoding="utf-8")
    value = (value or "").strip()
    if not value:
        raise SystemExit(f"No IPA passphrase: set LG_IPA_PASSPHRASE or put it in {PASSPHRASE_FILE}")
    return value


def openssl() -> str:
    found = shutil.which("openssl")
    if found:
        return found
    # Git for Windows ships OpenSSL 3 even when it is not on PATH.
    git_exe = shutil.which("git")
    if git_exe:
        bundled = Path(git_exe).resolve().parents[1] / "usr" / "bin" / "openssl.exe"
        if bundled.is_file():
            return str(bundled)
    raise SystemExit("openssl not found (Git for Windows includes one)")


def environment_without_secrets() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if k.upper() not in SECRET_VARIABLES}


def install_command(uvx: str, ipa: Path, wifi: bool = False) -> list[str]:
    command = [uvx, "--from", PYMOBILEDEVICE3, "pymobiledevice3", "apps", "install", str(ipa)]
    # Apple's Windows service does not list Wi-Fi devices, so they are found by Bonjour instead.
    return command + ["--mobdev2"] if wifi else command


def decrypt(encrypted: Path, plain: Path, secret: str) -> None:
    # The passphrase travels in the environment, never on a command line or in output.
    env = {**environment_without_secrets(), "IPA_PASSPHRASE": secret}
    result = subprocess.run(
        [openssl(), "enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "200000",
         "-in", str(encrypted), "-out", str(plain), "-pass", "env:IPA_PASSPHRASE"],
        capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
    if result.returncode != 0:
        reason = (result.stderr.strip().splitlines() or ["no output"])[0]
        raise SystemExit("Could not decrypt the artifact: wrong passphrase, or it was not made "
                         f"by this workflow ({reason}).")


def remove_leftovers() -> None:
    try:
        shutil.rmtree(WORK_DIR)
    except FileNotFoundError:
        pass
    except OSError as error:
        print(f"WARNING: could not delete {WORK_DIR}: {error}. Delete it by hand.", file=sys.stderr)


def cmd_install(run_id: str, wifi: bool = False) -> int:
    current = view(run_id)
    if current["status"] != "completed" or current["conclusion"] != "success":
        print(f"run {run_id} is {current['conclusion'] or current['status']}, not a finished "
              "success. Check it with `ipa.py status`.")
        return 1
    if not current["displayTitle"].startswith(BUILD):
        print(f"run {run_id} is {current['displayTitle']!r}: only a build has an IPA.")
        return 1
    secret = passphrase()
    uvx = shutil.which("uvx")
    if not uvx:
        raise SystemExit("uvx not found; install uv first")

    remove_leftovers()
    try:
        download = WORK_DIR / "download"
        print(f"Downloading the encrypted IPA from run {run_id}...")
        run("gh", "run", "download", str(run_id), "-R", REPO, "-n", ARTIFACT, "-D", str(download))
        encrypted = sorted(download.rglob("*.ipa.enc"))
        if len(encrypted) != 1:
            raise SystemExit(f"expected one .ipa.enc in the artifact, found {len(encrypted)}")
        ipa = WORK_DIR / "LosslessGallery.ipa"
        print("Decrypting...")
        decrypt(encrypted[0], ipa, secret)
        print("Installing on the iPhone over Wi-Fi..." if wifi else "Installing on the connected iPhone...")
        return subprocess.run(install_command(uvx, ipa, wifi), env=environment_without_secrets()).returncode
    finally:
        remove_leftovers()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="ipa.py", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", metavar="{build,status,install}")
    build = commands.add_parser("build", help="start a build on origin/main's head")
    build.add_argument("--create-signing", action="store_true",
                       help="register the bundle id / create the profile or certificate")
    build.add_argument("--checks-only", action="store_true",
                       help="run the checks and stop before signing")
    status = commands.add_parser("status", help="one look at a run (default: the latest)")
    status.add_argument("run_id", nargs="?")
    install = commands.add_parser("install", help="download, decrypt and install a build")
    install.add_argument("run_id")
    install.add_argument("--wifi", action="store_true",
                         help="install over Wi-Fi instead of USB")

    args = parser.parse_args(argv)
    if args.command == "build":
        return cmd_build(args.create_signing, args.checks_only)
    if args.command == "status":
        return cmd_status(args.run_id)
    if args.command == "install":
        return cmd_install(args.run_id, args.wifi)
    parser.print_help()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

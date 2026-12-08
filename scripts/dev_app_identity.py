#!/usr/bin/env python3
"""Sign or verify the stable Retrace Dev identity without changing permissions."""

import argparse
import os
from keychain_signing import sign_bundle, verify_bundle_entitlements
import plistlib
import subprocess
from pathlib import Path


# Keep this stable across Dev updates so existing privacy grants can carry forward.
DEV_IDENTIFIER = "io.retrace.app.dev"


def verify(app: Path) -> None:
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != DEV_IDENTIFIER:
        raise ValueError("Dev bundle identifier must be " + DEV_IDENTIFIER)
    signature = subprocess.run(
        ["codesign", "-dv", str(app)], capture_output=True, text=True, check=True
    )
    fields = dict(
        line.split("=", 1)
        for line in (signature.stdout + signature.stderr).splitlines()
        if "=" in line
    )
    if fields.get("Identifier") != DEV_IDENTIFIER:
        raise ValueError("Dev code-signing identifier must be " + DEV_IDENTIFIER)
    if fields.get("Signature") == "adhoc" or not fields.get("TeamIdentifier"):
        raise ValueError("Dev updates require an explicit certificate, not ad-hoc signing")
    verify_bundle_entitlements(app, DEV_IDENTIFIER, fields["TeamIdentifier"])
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("identifier", help="Print the pinned Dev identifier")
    check = commands.add_parser("verify", help="Reject bundle or signing identity drift")
    check.add_argument("app", type=Path)
    sign = commands.add_parser("sign", help="Sign with the pinned Dev identifier")
    sign.add_argument("app", type=Path)
    sign.add_argument("--identity", required=True, help="Existing verified signing certificate")
    sign.add_argument("--profile", type=Path, default=os.environ.get("RETRACE_DEV_PROVISIONING_PROFILE"), help="Matching macOS development provisioning profile")
    args = parser.parse_args()
    if args.command == "identifier":
        print(DEV_IDENTIFIER)
        return
    if args.command == "sign":
        info = plistlib.loads((args.app / "Contents/Info.plist").read_bytes())
        if info.get("CFBundleIdentifier") != DEV_IDENTIFIER or args.identity == "-":
            parser.error("Expected the pinned Dev bundle and a certificate identity")
        if not args.profile:
            parser.error("A macOS provisioning profile is required for iCloud Keychain. Set RETRACE_DEV_PROVISIONING_PROFILE or --profile.")
        sign_bundle(args.app, args.profile, args.identity, DEV_IDENTIFIER,
                    Path(__file__).resolve().parents[1] / "UI/Retrace.entitlements")
    verify(args.app)
    print("Verified Retrace Dev identity: " + DEV_IDENTIFIER)


if __name__ == "__main__":
    main()

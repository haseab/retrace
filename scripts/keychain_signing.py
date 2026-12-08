#!/usr/bin/env python3
"""Validate macOS Keychain provisioning without storing signing-account values in source."""
import argparse
import datetime
import fnmatch
import hashlib
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path


def read_profile(path):
    result = subprocess.run(["security", "cms", "-D", "-i", str(path)], capture_output=True, check=True)
    return plistlib.loads(result.stdout)


def profile_entitlements(template, profile, bundle_id, certificate=None, now=None):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, datetime.datetime):
        raise ValueError("Provisioning profile has no expiration date")
    if expiry.replace(tzinfo=expiry.tzinfo or datetime.timezone.utc) <= now:
        raise ValueError("Provisioning profile has expired")
    if not set(profile.get("Platform", [])) & {"OSX", "macOS"}:
        raise ValueError("A macOS provisioning profile is required")
    teams, prefixes = profile.get("TeamIdentifier", []), profile.get("ApplicationIdentifierPrefix", [])
    if len(teams) != 1 or len(prefixes) != 1 or not all(re.fullmatch(r"[A-Z0-9]{10}", x) for x in teams + prefixes):
        raise ValueError("Provisioning profile has an invalid signing team or App ID prefix")
    if certificate is not None:
        fingerprints = {hashlib.sha1(data).hexdigest().upper() for data in profile.get("DeveloperCertificates", [])}
        if certificate.upper() not in fingerprints:
            raise ValueError("Selected signing certificate is not authorized by the provisioning profile")
    app_id = prefixes[0] + "." + bundle_id
    allowed = profile.get("Entitlements", {})
    pattern = allowed.get("com.apple.application-identifier", "")
    if not pattern or not fnmatch.fnmatchcase(app_id, pattern):
        raise ValueError("Provisioning profile does not authorize this application identifier")
    if allowed.get("com.apple.developer.team-identifier") != teams[0]:
        raise ValueError("Provisioning profile team entitlements do not match")
    groups = allowed.get("keychain-access-groups", [])
    if not any(fnmatch.fnmatchcase(app_id, pattern) for pattern in groups):
        raise ValueError("Provisioning profile does not authorize the app's Keychain access group")
    result = dict(template)
    result["com.apple.application-identifier"] = app_id
    result["com.apple.developer.team-identifier"] = teams[0]
    result["keychain-access-groups"] = [app_id]
    return result


def resolve_identity(identity):
    output = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    matches = [fingerprint for fingerprint, name in re.findall(r'([0-9A-F]{40}) "([^"]+)"', output)
               if identity.upper() == fingerprint or identity == name]
    if len(matches) != 1:
        raise ValueError("Select one existing, unambiguous signing certificate")
    return matches[0]


def install_profile(path, bundle_id):
    profile = read_profile(path)
    profile_entitlements({}, profile, bundle_id)
    uuid = profile.get("UUID", "")
    if not re.fullmatch(r"[A-Fa-f0-9-]{36}", uuid):
        raise ValueError("Provisioning profile has an invalid UUID")
    destination = Path.home() / "Library/MobileDevice/Provisioning Profiles" / (uuid + ".provisionprofile")
    destination.parent.mkdir(parents=True, exist_ok=True)
    if path.resolve() != destination.resolve():
        shutil.copy2(path, destination)
    return uuid


def sign_bundle(app, profile_path, identity, bundle_id, template_path):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != bundle_id:
        raise ValueError("Bundle identifier does not match the requested signing identity")
    fingerprint = resolve_identity(identity)
    profile = read_profile(profile_path)
    template = plistlib.loads(template_path.read_bytes())
    entitlements = profile_entitlements(template, profile, bundle_id, fingerprint)
    shutil.copy2(profile_path, app / "Contents/embedded.provisionprofile")
    with tempfile.NamedTemporaryFile(suffix=".entitlements") as temporary:
        temporary.write(plistlib.dumps(entitlements))
        temporary.flush()
        # CLI reads the same encrypted library. It lives inside this app-like
        # bundle and shares its exact provisioned identity and Keychain group.
        cli = app / "Contents/MacOS/RetraceCLI"
        if cli.is_file():
            subprocess.run(["codesign", "--force", "--options", "runtime", "--timestamp", "--sign", fingerprint, "--identifier", bundle_id,
                            "--entitlements", temporary.name, str(cli)], check=True)
        # Nested helpers/frameworks are signed explicitly by the build. Avoid
        # --deep signing, which could grant them the app's Keychain entitlements.
        subprocess.run(["codesign", "--force", "--options", "runtime", "--timestamp", "--sign", fingerprint, "--identifier", bundle_id,
                        "--entitlements", temporary.name, str(app)], check=True)


def verify_bundle_entitlements(app, bundle_id, team_id):
    profile_path = app / "Contents/embedded.provisionprofile"
    if not profile_path.is_file():
        raise ValueError("The signed app needs an embedded macOS provisioning profile for iCloud Keychain")
    expected = profile_entitlements({}, read_profile(profile_path), bundle_id)
    if expected["com.apple.developer.team-identifier"] != team_id:
        raise ValueError("Code signing and provisioning profile teams differ")
    targets = [app]
    cli = app / "Contents/MacOS/RetraceCLI"
    if cli.is_file(): targets.append(cli)
    for target in targets:
        result = subprocess.run(["codesign", "-d", "--entitlements", ":-", str(target)], capture_output=True, check=True)
        actual = plistlib.loads(result.stdout)
        for key, value in expected.items():
            if actual.get(key) != value:
                raise ValueError("Signed app or CLI has incorrect Keychain identity entitlements")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["check", "install", "sign"])
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--identity")
    parser.add_argument("--app", type=Path)
    args = parser.parse_args()
    if args.command == "install":
        print(install_profile(args.profile, args.bundle_id))
    elif args.command == "check":
        fingerprint = resolve_identity(args.identity) if args.identity else None
        profile_entitlements({}, read_profile(args.profile), args.bundle_id, fingerprint)
        print("Validated macOS Keychain provisioning profile")
    else:
        if not args.app or not args.identity: parser.error("sign requires --app and --identity")
        sign_bundle(args.app, args.profile, args.identity, args.bundle_id,
                    Path(__file__).resolve().parents[1] / "UI/Retrace.entitlements")


if __name__ == "__main__":
    main()

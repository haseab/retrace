#!/usr/bin/env python3
"""Signing preflight regressions using real entitlement templates and invented profile data."""
import datetime
import hashlib
import plistlib
import unittest
from pathlib import Path
from keychain_signing import profile_entitlements


class KeychainSigningTests(unittest.TestCase):
    def setUp(self):
        self.template = plistlib.loads((Path(__file__).resolve().parents[1] / "UI/Retrace.entitlements").read_bytes())
        self.now = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
        self.certificate = b"invented signing certificate for unit validation"
        self.fingerprint = hashlib.sha1(self.certificate).hexdigest()
        self.profile = dict(
            Platform=["OSX"], TeamIdentifier=["ABCDE12345"], ApplicationIdentifierPrefix=["ABCDE12345"],
            ExpirationDate=self.now + datetime.timedelta(days=30), DeveloperCertificates=[self.certificate],
            Entitlements={"com.apple.application-identifier": "ABCDE12345.io.retrace.app.dev",
                          "com.apple.developer.team-identifier": "ABCDE12345", "keychain-access-groups": ["ABCDE12345.*"]},
        )

    def expand(self, bundle="io.retrace.app.dev"):
        return profile_entitlements(self.template, self.profile, bundle, self.fingerprint, self.now)

    def test_xcode_template_requests_the_keychain_identity(self):
        self.assertEqual(self.template["com.apple.application-identifier"], "$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)")
        self.assertEqual(self.template["keychain-access-groups"], ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)"])

    def test_profile_binds_actual_entitlement_template_to_dev_identity(self):
        result = self.expand()
        self.assertEqual(result["com.apple.application-identifier"], "ABCDE12345.io.retrace.app.dev")
        self.assertEqual(result["keychain-access-groups"], ["ABCDE12345.io.retrace.app.dev"])
        self.assertNotIn("$(", plistlib.dumps(result).decode())
        self.assertTrue(result["com.apple.security.device.screen-recording"])

    def test_wrong_application_is_rejected(self):
        with self.assertRaises(ValueError): self.expand("com.example.other")

    def test_expired_profile_is_rejected(self):
        self.profile["ExpirationDate"] = self.now - datetime.timedelta(seconds=1)
        with self.assertRaises(ValueError): self.expand()

    def test_wrong_certificate_is_rejected(self):
        self.profile["DeveloperCertificates"] = [b"different certificate"]
        with self.assertRaises(ValueError): self.expand()

    def test_ios_profile_is_rejected(self):
        self.profile["Platform"] = ["iOS"]
        with self.assertRaises(ValueError): self.expand()

    def test_ungranted_keychain_group_is_rejected(self):
        self.profile["Entitlements"]["keychain-access-groups"] = ["ABCDE12345.com.example.other"]
        with self.assertRaises(ValueError): self.expand()

    def test_mismatched_team_is_rejected(self):
        self.profile["Entitlements"]["com.apple.developer.team-identifier"] = "FGHIJ67890"
        with self.assertRaises(ValueError): self.expand()


if __name__ == "__main__": unittest.main()

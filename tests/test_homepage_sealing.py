"""Exercise the sealing helper on a disposable tree; no cluster or real keys."""
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CONSUMER = Path("apps/homepage/overlays/prod/auth/homepage-oidc.sealed.yaml")
REALM = Path("platform/identity-realm/homepage-client-secret.sealed.yaml")


class HomepageSealingTests(unittest.TestCase):
    def setUp(self):
        script = ROOT / "scripts/seal-homepage-oidc.sh"
        self.assertTrue(script.is_file(), "missing Homepage OIDC sealing helper")
        self.temp = tempfile.TemporaryDirectory(prefix="homepage-sealing-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "scripts/lib").mkdir(parents=True)
        shutil.copy2(script, self.root / "scripts")
        shutil.copy2(ROOT / "scripts/lib/seal.sh", self.root / "scripts/lib")
        for path in (CONSUMER, REALM):
            directory = self.root / path.parent
            directory.mkdir(parents=True)
            (directory / "kustomization.yaml").write_text(
                "apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n"
            )
        cert = self.root / "platform/sealed-secrets/pub-cert.pem"
        cert.parent.mkdir(parents=True)
        cert.write_text("-----BEGIN CERTIFICATE-----\nmock-public-certificate\n")
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        # This mock keeps test-only values inspectable, but NEVER touches real files or keys.
        mock = bin_dir / "kubeseal"
        mock.write_text("""#!/usr/bin/env python3
import json, os, sys
assert '--scope' in sys.argv and sys.argv[sys.argv.index('--scope') + 1] == 'strict'
assert '--cert' in sys.argv
secret = json.load(sys.stdin)
if os.environ.get('FAIL_REALM') and secret['metadata']['namespace'] == 'identity':
    sys.exit(23)
print(json.dumps({'kind': 'SealedSecret', 'metadata': secret['metadata'],
                  'spec': {'encryptedData': secret['data']}}))
""")
        mock.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}

    def run_helper(self, *args, input_text=None, **env):
        return subprocess.run(
            ["bash", "scripts/seal-homepage-oidc.sh", *args], cwd=self.root,
            env={**self.env, **env}, input=input_text, text=True, capture_output=True,
            timeout=20,
        )

    def values(self, path):
        doc = json.loads((self.root / path).read_text())
        return {key: base64.b64decode(value).decode() for key, value in doc["spec"]["encryptedData"].items()}

    def test_generates_matching_client_secret_and_32_byte_cookie_key_once(self):
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        consumer, realm = self.values(CONSUMER), self.values(REALM)
        self.assertEqual(consumer["client-secret"], realm["HOMEPAGE_CLIENT_SECRET"])
        self.assertEqual(len(base64.urlsafe_b64decode(consumer["cookie-secret"])), 32)
        for value in consumer.values():
            self.assertNotIn(value, result.stdout + result.stderr)
        before = [(self.root / path).read_bytes() for path in (CONSUMER, REALM)]
        again = self.run_helper()
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual(before, [(self.root / path).read_bytes() for path in (CONSUMER, REALM)])
        for path in (CONSUMER, REALM):
            kustomization = (self.root / path.parent / "kustomization.yaml").read_text()
            self.assertEqual(kustomization.count(f"  - {path.name}\n"), 1)

    def test_partial_pair_is_refused_without_overwriting_survivor(self):
        (self.root / CONSUMER).write_text("existing-ciphertext")
        result = self.run_helper()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.root / CONSUMER).read_text(), "existing-ciphertext")
        self.assertFalse((self.root / REALM).exists())

    def test_failure_sealing_second_secret_keeps_both_existing_files(self):
        self.assertEqual(self.run_helper().returncode, 0)
        before = [(self.root / path).read_bytes() for path in (CONSUMER, REALM)]
        result = self.run_helper("--rotate", FAIL_REALM="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(before, [(self.root / path).read_bytes() for path in (CONSUMER, REALM)])
        self.assertFalse(list(self.root.rglob("*.tmp")))

    def test_explicit_rotation_replaces_both_values(self):
        self.assertEqual(self.run_helper().returncode, 0)
        old = self.values(CONSUMER)
        result = self.run_helper("--rotate")
        self.assertEqual(result.returncode, 0, result.stderr)
        new = self.values(CONSUMER)
        self.assertNotEqual(old["client-secret"], new["client-secret"])
        self.assertNotEqual(old["cookie-secret"], new["cookie-secret"])
        self.assertEqual(new["client-secret"], self.values(REALM)["HOMEPAGE_CLIENT_SECRET"])

    def test_existing_keycloak_secret_can_be_read_from_stdin_without_logging(self):
        supplied = "test-only-existing-keycloak-client-secret"
        result = self.run_helper("--client-secret-stdin", input_text=supplied + "\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.values(CONSUMER)["client-secret"], supplied)
        self.assertEqual(self.values(REALM)["HOMEPAGE_CLIENT_SECRET"], supplied)
        self.assertNotIn(supplied, result.stdout + result.stderr)
        original = (self.root / CONSUMER).read_bytes()
        refused = self.run_helper("--client-secret-stdin", input_text="replacement\n")
        self.assertNotEqual(refused.returncode, 0, "replacing existing credentials requires --rotate")
        self.assertEqual(original, (self.root / CONSUMER).read_bytes())

    def test_bad_arguments_or_empty_input_create_nothing(self):
        for args, text in ((["--unknown"], None), (["--client-secret-stdin"], "\n"),
                           (["--client-secret-stdin"], "one\ntwo\n"),
                           (["--client-secret-stdin"], "test-only-null-\x00-secret\n")):
            with self.subTest(args=args, text=text):
                result = self.run_helper(*args, input_text=text)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / CONSUMER).exists())
                self.assertFalse((self.root / REALM).exists())


if __name__ == "__main__":
    unittest.main()

"""Account-free guards for the pinned engine preparation and packaging checks."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HELPER = Path(__file__).resolve().parents[2] / "Scripts" / "engine-profile.py"


class EngineProfileTest(unittest.TestCase):
    def test_unrecognized_source_remains_unchanged(self):
        with tempfile.TemporaryDirectory() as folder:
            src = Path(folder) / "sample.go"
            original = b"package example\n"
            src.write_bytes(original)
            result = subprocess.run([sys.executable, HELPER, "prepare", src], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"unexpected provider source", result.stderr)
            self.assertEqual(src.read_bytes(), original)

    def check_response(self, records, expected):
        with tempfile.TemporaryDirectory() as folder:
            engine = Path(folder) / "test-engine"
            engine.write_text("#!" + sys.executable + "\nimport os,sys\n"
                              "assert sys.argv[1:] == ['config','providers','--config',os.devnull]\n"
                              "assert not any(k.upper().startswith('RCLONE_') for k in os.environ)\n"
                              "print(" + repr(json.dumps(records)) + ")\n")
            engine.chmod(0o700)
            result = subprocess.run([sys.executable, HELPER, "verify", engine],
                                    env={**os.environ, "RCLONE_DRY_RUN": "true"}, capture_output=True)
            self.assertEqual(result.returncode == 0, expected)

    def test_only_the_expected_default_is_packaged(self):
        def row(value):
            return {"Prefix": "quark", "Options": [{"Name": "user_agent", "Default": value}]}
        for label, rows, expected in [
            ("expected", [row("QuarkFS")], True),
            ("unrelated provider", [{"Prefix": "other", "Options": []}], False),
            ("ambiguous provider", [row("QuarkFS"), row("QuarkFS")], False),
            ("wrong default", [row("offline-test-value")], False),
            ("ambiguous option", [{"Prefix":"quark","Options":row("QuarkFS")["Options"] * 2}], False)
        ]:
            with self.subTest(label=label):
                self.check_response(rows, expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)

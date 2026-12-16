import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]

class CollectorDistributionTests(unittest.TestCase):
    def test_archive_contains_executable_canonical_collector_that_runs_without_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "output"
            packaged = subprocess.run(
                ["/bin/bash", str(ROOT / "script/package.sh"), str(output)],
                capture_output=True, text=True, timeout=15)
            self.assertEqual(packaged.returncode, 0, packaged.stderr)
            archives = list(output.glob("*.zip"))
            self.assertEqual(len(archives), 1)
            installed = root / "installed"
            with zipfile.ZipFile(archives[0]) as archive:
                self.assertIn("wokintosh-agent", archive.namelist())
                self.assertIn("LICENSE", archive.namelist())
                member = archive.getinfo("wokintosh-agent")
                self.assertTrue((member.external_attr >> 16) & 0o111)
                self.assertEqual(archive.read(member), (ROOT / "collector/wokintosh_agent.py").read_bytes())
                archive.extractall(installed)
            home = root / "home"
            home.mkdir()
            result = subprocess.run(
                [os.sys.executable, str(installed / "wokintosh-agent"),
                 "--home", str(home), "--state-dir", str(root / "state"),
                 "snapshot", "--json"], capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            snapshot = json.loads(result.stdout)
            self.assertEqual(snapshot["schemaVersion"], 1)
            self.assertEqual(snapshot["collector"]["version"], "2.1.19")
            self.assertEqual(snapshot["sessions"], [])
            manifest = json.loads((output / "collector-manifest.json").read_text())
            self.assertEqual(manifest["sha256"], hashlib.sha256((installed / "wokintosh-agent").read_bytes()).hexdigest())

if __name__ == "__main__":
    unittest.main()

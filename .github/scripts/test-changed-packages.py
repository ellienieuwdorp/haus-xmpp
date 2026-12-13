"""Exercise the package matrix against real diffs in a disposable repository."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


selector = Path(__file__).with_name("changed-packages.sh").resolve()
packages = {"MediaImport", "MessageStore", "MessagingCore", "OMEMO", "OMEMOCrypto", "XMPPProtocol"}


class PackageSelection(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q")
        for package in packages:
            self.write(f"Packages/{package}/Package.swift", package)
        self.write("Packages/MediaImport/Tests/sample.swift", "sample")
        self.commit()

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True)

    def write(self, name, content="test"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "test: record package fixtures")

    def expect(self, wanted, event="push", base="HEAD^"):
        output = subprocess.check_output([selector, event, base], cwd=self.root)
        self.assertCountEqual(json.loads(output), wanted)

    def test_media_only(self):
        self.write("Packages/MediaImport/Tests/sample.swift")
        self.commit()
        self.expect({"MediaImport"})
        self.expect({"MediaImport"}, "pull_request")

    def test_full_runs(self):
        self.write(".github/scripts/changed-packages.sh")
        self.commit()
        self.expect(packages)
        self.expect(packages, "workflow_dispatch", "")
        self.expect(packages, "push", "0" * 40)

    def test_move_out_of_a_package(self):
        self.git("mv", "Packages/MediaImport/Tests/sample.swift", "sample.swift")
        self.commit()
        self.expect({"MediaImport"})

    def test_move_between_packages(self):
        self.git("mv", "Packages/MediaImport/Tests/sample.swift", "Packages/OMEMOCrypto/sample.swift")
        self.commit()
        self.expect({"MediaImport", "OMEMOCrypto", "OMEMO", "MessagingCore"})

    def test_removed_dependency(self):
        self.git("rm", "-qr", "Packages/MessageStore")
        self.commit()
        self.expect({"OMEMO", "MessagingCore"})
        self.expect(packages - {"MessageStore"}, "workflow_dispatch", "")

    def test_unrelated_change(self):
        self.write("README.md")
        self.commit()
        self.expect(set())

    def test_dependents_and_multiple_changes(self):
        self.write("Packages/XMPPProtocol/Sources/example.swift")
        self.write("Packages/MessageStore/Tests/example.swift")
        self.commit()
        self.expect({"XMPPProtocol", "MessageStore", "OMEMO", "MessagingCore"})

    def test_renamed_and_removed_packages(self):
        self.git("mv", "Packages/MediaImport", "Packages/NewPackage")
        self.git("rm", "-qr", "Packages/OMEMOCrypto")
        self.commit()
        remaining = packages - {"MediaImport", "OMEMOCrypto"} | {"NewPackage"}
        self.expect(remaining)
        self.expect(remaining, "workflow_dispatch", "")


if __name__ == "__main__":
    unittest.main()

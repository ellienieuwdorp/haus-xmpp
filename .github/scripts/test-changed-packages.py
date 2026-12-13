"""Exercise the package matrix against real diffs in a disposable repository."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


selector = Path(__file__).with_name("changed-packages.sh").resolve()
packages = {"MediaImport", "MessageStore", "MessagingCore", "OMEMO", "OMEMOCrypto", "XMPPProtocol"}


def write(path, content="test"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)


def commit(root):
    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    # The disposable history needs an identity even on a fresh runner.
    subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "-qm", "test: record package fixtures"], cwd=root, check=True)


class PackageSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.base = Path(directory.name)
        subprocess.run(["git", "init", "-q"], cwd=cls.base, check=True)
        for package in packages:
            write(cls.base / "Packages" / package / "Package.swift", package)
        write(cls.base / "Packages/MediaImport/Tests/sample.swift", "sample")
        commit(cls.base)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name) / "fixture"
        shutil.copytree(self.base, self.root)

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True)

    def expect(self, wanted, event="push", base="HEAD^"):
        output = subprocess.check_output([selector, event, base], cwd=self.root)
        self.assertCountEqual(json.loads(output), wanted)

    def test_media_only(self):
        write(self.root / "Packages/MediaImport/Tests/sample.swift")
        commit(self.root)
        self.expect({"MediaImport"})
        self.expect({"MediaImport"}, "pull_request")

    def test_full_runs(self):
        write(self.root / ".github/scripts/changed-packages.sh")
        commit(self.root)
        self.expect(packages)
        self.expect(packages, "workflow_dispatch", "")
        self.expect(packages, "push", "0" * 40)

    def test_move_out_of_a_package(self):
        self.git("mv", "Packages/MediaImport/Tests/sample.swift", "sample.swift")
        commit(self.root)
        self.expect({"MediaImport"})

    def test_move_between_packages(self):
        self.git("mv", "Packages/MediaImport/Tests/sample.swift", "Packages/OMEMOCrypto/sample.swift")
        commit(self.root)
        self.expect({"MediaImport", "OMEMOCrypto", "OMEMO", "MessagingCore"})

    def test_removed_dependency(self):
        self.git("rm", "-qr", "Packages/MessageStore")
        commit(self.root)
        self.expect({"OMEMO", "MessagingCore"})
        self.expect(packages - {"MessageStore"}, "workflow_dispatch", "")

    def test_unrelated_change(self):
        write(self.root / "README.md")
        commit(self.root)
        self.expect(set())

    def test_dependents_and_multiple_changes(self):
        write(self.root / "Packages/XMPPProtocol/Sources/example.swift")
        write(self.root / "Packages/MessageStore/Tests/example.swift")
        commit(self.root)
        self.expect({"XMPPProtocol", "MessageStore", "OMEMO", "MessagingCore"})

    def test_renamed_and_removed_packages(self):
        self.git("mv", "Packages/MediaImport", "Packages/NewPackage")
        self.git("rm", "-qr", "Packages/OMEMOCrypto")
        commit(self.root)
        remaining = packages - {"MediaImport", "OMEMOCrypto"} | {"NewPackage"}
        self.expect(remaining)
        self.expect(remaining, "workflow_dispatch", "")


if __name__ == "__main__":
    unittest.main()

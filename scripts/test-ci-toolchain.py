#!/usr/bin/env python3
"""Exercise verified CI compiler selection with local archives and no network."""
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
VERSION = (ROOT / ".zig-version").read_text().strip()
TEST_PLATFORMS = ("x86_64-linux", "aarch64-linux", "aarch64-macos", "x86_64-macos")


class CIToolchainCheck(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="wavesearch-ci-toolchain-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.runner = self.root / "runner"
        self.runner.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env_file = self.root / "environment"
        self.path_file = self.root / "path"
        self.checksums_file = self.root / "zig-checksums"
        self.env_file.touch()
        self.path_file.touch()
        self.environment = dict(os.environ, RUNNER_TEMP=str(self.runner),
                                GITHUB_ENV=str(self.env_file), GITHUB_PATH=str(self.path_file),
                                WS_ZIG_CHECKSUMS_FILE=str(self.checksums_file),
                                WS_TEST_INPUT=str(self.root), WS_TEST_COMPILER_LOG=str(self.root / "compiler.log"),
                                PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.install_fake_curl()
        self.archive(VERSION)

    def install_fake_curl(self):
        curl = self.bin / "curl"
        curl.write_text("""#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path
root = Path(os.environ['WS_TEST_INPUT'])
output = Path(sys.argv[sys.argv.index('-o') + 1])
url = next(value for value in sys.argv if value.startswith('https://'))
if not url.endswith('/' + output.name):
    raise SystemExit('Unexpected download')
with open(root / 'downloads', 'a') as log:
    log.write(url + '\\n')
attempt = len((root / 'downloads').read_text().splitlines())
if attempt <= int(os.environ.get('WS_TEST_TIMEOUTS', 0)):
    raise SystemExit(28)
if attempt <= int(os.environ.get('WS_TEST_CORRUPT', 0)):
    output.write_bytes(b'corrupt')
else:
    shutil.copyfile(root / 'archive.tar.xz', output)
""")
        curl.chmod(0o755)

    def block_network_curl(self):
        """Shadow system curl so tests fail offline instead of hitting ziglang.org."""
        curl = self.bin / "curl"
        curl.write_text("#!/bin/sh\necho 'Network access blocked in test' >&2\nexit 98\n")
        curl.chmod(0o755)

    def archive(self, version):
        compiler = ("#!/bin/sh\n"
                    "if [ \"$1\" = version ]; then\n"
                    "  echo '" + version + "'\n"
                    "elif [ \"$1\" = build ] && [ \"$2\" = xcframework ]; then\n"
                    "  mkdir -p WaveSearchKit.xcframework\n"
                    "  echo verified > \"$WS_TEST_COMPILER_LOG\"\n"
                    "else exit 2; fi\n").encode()
        archive = self.root / "archive.tar.xz"
        with tarfile.open(archive, "w:xz") as output:
            entry = tarfile.TarInfo("zig-release/zig")
            entry.mode, entry.size = 0o755, len(compiler)
            output.addfile(entry, io.BytesIO(compiler))
        self.write_checksums(hashlib.sha256(archive.read_bytes()).hexdigest())

    def write_checksums(self, digest):
        lines = [f"{VERSION} {platform} {digest}\n" for platform in TEST_PLATFORMS]
        self.checksums_file.write_text("".join(lines))

    def setup(self):
        return subprocess.run(["bash", str(ROOT / "scripts/setup-ci-zig.sh")], env=self.environment,
                              capture_output=True, text=True)

    def test_verified_absolute_compiler_survives_build_path_changes(self):
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        published = dict(line.split("=", 1) for line in self.env_file.read_text().splitlines())
        compiler = self.runner / "wavesearch-zig/zig"
        self.assertEqual(published.get("ZIG"), str(compiler))
        self.assertEqual(self.path_file.read_text().strip(), str(compiler.parent))
        # Run the real build entry point in a disposable project. A wrong Zig
        # on PATH must not replace the executable verified by the setup step.
        shadow = self.bin / "zig"
        shadow.write_text("#!/bin/sh\nexit 99\n")
        shadow.chmod(0o755)
        project = self.root / "project"
        (project / "core/vendor").mkdir(parents=True)
        (project / "core/vendor/sqlite3.c").touch()
        (project / "macos/WaveSearch/WaveSearch").mkdir(parents=True)
        shutil.copyfile(ROOT / "build.sh", project / "build.sh")
        environment = dict(self.environment, **published)
        built = subprocess.run(["bash", str(project / "build.sh")], env=environment,
                               capture_output=True, text=True)
        self.assertEqual(built.returncode, 0, built.stderr)
        self.assertEqual((self.root / "compiler.log").read_text().strip(), "verified")
        self.assertTrue((project / "macos/WaveSearch/WaveSearch/WaveSearchKit.xcframework").is_dir())

    def test_failing_and_corrupt_mirrors_fall_through_to_a_verified_archive(self):
        self.environment.update(WS_TEST_TIMEOUTS="1", WS_TEST_CORRUPT="2")
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        downloads = (self.root / "downloads").read_text().splitlines()
        self.assertEqual(len(downloads), 3)
        self.assertEqual(len(set(downloads)), 3)
        self.assertTrue((self.runner / "wavesearch-zig/zig").is_file())

    def test_unverified_archives_do_not_publish_compiler(self):
        self.write_checksums("0" * 64)
        self.assertNotEqual(self.setup().returncode, 0)
        # Every source was tried, ending with the official one.
        self.assertIn("https://ziglang.org/", (self.root / "downloads").read_text().splitlines()[-1])
        self.assertEqual(self.env_file.read_text(), "")
        self.assertEqual(self.path_file.read_text(), "")

    def test_wrong_version_does_not_publish_compiler(self):
        self.archive("0.0.0")
        self.assertNotEqual(self.setup().returncode, 0)
        self.assertEqual(self.env_file.read_text(), "")
        self.assertEqual(self.path_file.read_text(), "")

    def test_cached_verified_archive_skips_network_and_rejects_poisoned_cache(self):
        cache_dir = self.root / "zig-cache"
        self.environment["WS_ZIG_CACHE_DIR"] = str(cache_dir)
        first = self.setup()
        self.assertEqual(first.returncode, 0, first.stderr)
        # Block network curl so a cache hit must not invoke the network, and a
        # poisoned cache cannot silently download from the real internet.
        self.block_network_curl()
        shutil.rmtree(self.runner / "wavesearch-zig")
        self.env_file.write_text("")
        self.path_file.write_text("")
        second = self.setup()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertTrue((self.runner / "wavesearch-zig/zig").is_file())
        # A poisoned cache must be checked against the repo-pinned digest.
        for tarball in cache_dir.glob("*.tar.xz"):
            tarball.write_bytes(b"corrupt")
        shutil.rmtree(self.runner / "wavesearch-zig")
        self.env_file.write_text("")
        self.path_file.write_text("")
        corrupt = self.setup()
        self.assertNotEqual(corrupt.returncode, 0)
        self.assertEqual(self.env_file.read_text(), "")
        self.assertEqual(self.path_file.read_text(), "")


if __name__ == "__main__":
    unittest.main()

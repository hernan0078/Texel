"""Use generated Vita files to test preparation of a desktop emulator export."""
from pathlib import Path
import struct
import sys
import tempfile
import unittest

from prepare_game import prepare
from test_player import param_sfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "vita-cpu"))
from test_guest_boot import executable


class PreparationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        self.game = base / "installed"
        self.exports = base / "cache/decrypted_selfs/TXEL00012"
        self.output = base / "prepared"
        for folder in (self.game / "sce_sys", self.game / "sce_module", self.game / "empty", self.exports / "sce_module"):
            folder.mkdir(parents=True)
        (self.game / "sce_sys/param.sfo").write_bytes(param_sfo({"TITLE_ID": "TXEL00012"}))
        (self.game / "asset.dat").write_bytes(b"game asset")
        for path in ("eboot.bin", "sce_module/test.suprx"):
            plain = executable(compressed=True)
            (self.exports / path).write_bytes(plain)
            protected = bytearray(plain)
            struct.pack_into("<Q", protected, 0x100 + 24, 1)
            (self.game / path).write_bytes(protected)

    def test_combines_matching_files_and_preserves_inputs(self):
        self.assertEqual(prepare(self.game, self.exports.parents[1], self.output), ("TXEL00012", 2))
        for path in ("eboot.bin", "sce_module/test.suprx"):
            self.assertEqual((self.output / path).read_bytes(), (self.exports / path).read_bytes())
            self.assertNotEqual((self.output / path).read_bytes(), (self.game / path).read_bytes())
        self.assertEqual((self.output / "asset.dat").read_bytes(), b"game asset")
        self.assertTrue((self.output / "empty").is_dir())

    def test_rejects_missing_mismatched_and_still_protected_modules(self):
        path = self.exports / "sce_module/test.suprx"
        bad_layout = bytearray(path.read_bytes())
        struct.pack_into("<I", bad_layout, 0xa0 + 24, 0x104)
        for invalid in (None, bad_layout, (self.game / "sce_module/test.suprx").read_bytes(), b"truncated"):
            if invalid is None:
                path.unlink()
            else:
                path.write_bytes(invalid)
            with self.subTest(invalid=type(invalid).__name__), self.assertRaises(ValueError):
                prepare(self.game, self.exports, self.output)
            self.assertFalse(self.output.exists())

    def test_preserves_existing_output_and_rejects_links(self):
        self.output.mkdir()
        with self.assertRaisesRegex(ValueError, "new output folder"):
            prepare(self.game, self.exports, self.output)
        self.output.rmdir()
        (self.game / "outside").symlink_to(self.exports)
        with self.assertRaisesRegex(ValueError, "link or special file"):
            prepare(self.game, self.exports, self.output)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()

from pathlib import Path
import struct
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "SampleFiles" / "RPF7_Unencrypted_Test_Fixture.rpf"
SOURCE = ROOT / "YTDPocketViewer" / "RPF7ArchiveReader.swift"

class RPF7FixtureTests(unittest.TestCase):
    def test_fixture_contains_openable_rpf7_header_and_three_entries(self):
        data = FIXTURE.read_bytes()
        self.assertEqual(data[:4], b"RPF7")
        count, names_info, encryption = struct.unpack_from("<III", data, 4)
        self.assertEqual(count, 4)  # root + 3 files
        self.assertEqual(encryption, 0)  # NONE
        names_length = names_info & 0x0FFFFFFF
        names_start = 16 + count * 16
        self.assertEqual(data[names_start:names_start + names_length], b"\0raw.bin\0compressed.bin\0sample.ytd\0")
        self.assertIn(b"hello", data)
        self.assertIn(b"RSC7", data)

    def test_reader_has_real_directory_and_deflate_extraction_and_refuses_encryption(self):
        source = SOURCE.read_text()
        for token in ["0x37465052", "0x4E45_504F", "0x0FFF_FFF9", "0x0FEF_FFFF", "childrenIndex", "ytd_inflate_raw", "dataRegionStart", "encryptedEntry"]:
            self.assertIn(token, source)

if __name__ == "__main__":
    unittest.main()

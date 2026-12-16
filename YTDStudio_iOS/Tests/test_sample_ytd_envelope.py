#!/usr/bin/env python3
"""Smoke tests for the bundled GTA V YTD fixture's RSC7 resource envelope.

These tests do not replace tests of the Swift parser on an iOS device.
Run from the project root: python3 -m unittest discover -s Tests -v
"""
from pathlib import Path
import struct
import unittest
import zlib


ROOT = Path(__file__).resolve().parents[1]
SAMPLE = ROOT / "SampleFiles" / "04_a_sext_stripperinfernus.ytd"


def resource_size(flags: int) -> int:
    page_count = (
        ((flags >> 27) & 1) * 1
        + ((flags >> 26) & 1) * 2
        + ((flags >> 25) & 1) * 4
        + ((flags >> 24) & 1) * 8
        + ((flags >> 17) & 0x7F) * 16
        + ((flags >> 11) & 0x3F) * 32
        + ((flags >> 7) & 0x0F) * 64
        + ((flags >> 5) & 0x03) * 128
        + ((flags >> 4) & 0x01) * 256
    )
    return (0x200 << (flags & 0x0F)) * page_count


class SampleYTDEnvelopeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.raw = SAMPLE.read_bytes()
        if len(cls.raw) >= 16:
            cls.version, cls.system_flags, cls.graphics_flags = struct.unpack_from("<III", cls.raw, 4)
            cls.expanded = zlib.decompress(cls.raw[16:], -15)
        else:
            cls.version = cls.system_flags = cls.graphics_flags = 0
            cls.expanded = b""

    def test_fixture_exists_and_has_rsc7_signature(self):
        self.assertTrue(SAMPLE.is_file())
        self.assertGreaterEqual(len(self.raw), 17)
        self.assertEqual(self.raw[:4], b"RSC7")

    def test_supported_legacy_version(self):
        self.assertEqual(self.version, 13)

    def test_page_flags_match_decompressed_resource_length(self):
        system_size = resource_size(self.system_flags)
        graphics_size = resource_size(self.graphics_flags)
        self.assertGreater(system_size, 0)
        self.assertGreater(graphics_size, 0)
        self.assertLessEqual(system_size + graphics_size, 256 * 1024 * 1024)
        self.assertEqual(len(self.expanded), system_size + graphics_size)

    def test_dictionary_arrays_are_inside_system_segment(self):
        system_size = resource_size(self.system_flags)
        self.assertGreaterEqual(len(self.expanded), 0x3A)
        hash_pointer = struct.unpack_from("<Q", self.expanded, 0x20)[0]
        hash_count = struct.unpack_from("<H", self.expanded, 0x28)[0]
        texture_pointer = struct.unpack_from("<Q", self.expanded, 0x30)[0]
        texture_count = struct.unpack_from("<H", self.expanded, 0x38)[0]
        self.assertGreaterEqual(hash_pointer, 0x50000000)
        self.assertLess(hash_pointer, 0x60000000)
        self.assertGreaterEqual(texture_pointer, 0x50000000)
        self.assertLess(texture_pointer, 0x60000000)
        hash_offset = hash_pointer & 0x0FFFFFFF
        texture_offset = texture_pointer & 0x0FFFFFFF
        self.assertGreater(texture_count, 0)
        self.assertEqual(hash_count, texture_count)
        self.assertLessEqual(hash_offset + hash_count * 4, system_size)
        self.assertLessEqual(texture_offset + texture_count * 8, system_size)


if __name__ == "__main__":
    unittest.main()

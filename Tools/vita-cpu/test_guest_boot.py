"""Exercise the signed interpreter's startup ABI with a generated two-instruction SELF."""

import ctypes
import struct
import sys
import tempfile
import zlib
from pathlib import Path


def executable(with_import=False, compressed=False):
    base = 0x81000000
    text = bytearray(4096)
    # The header deliberately lacks the Thumb bit. The exported entry carries it.
    struct.pack_into("<I", text, 0x100 + 68, 0x80)
    struct.pack_into("<II", text, 0x100 + 36, 0x200, 0x220)
    struct.pack_into("<H", text, 0x200, 32)
    struct.pack_into("<H", text, 0x206, 1)
    struct.pack_into("<IIII", text, 0x218, base + 0x220, base + 0x224,
                     0x935CD196, base + 0x81)
    # movs r0, #1 followed by either bx lr or a direct branch to the import.
    struct.pack_into("<HH", text, 0x80, 0x2001, 0xE005 if with_import else 0x4770)
    if with_import:
        struct.pack_into("<II", text, 0x100 + 44, 0x300, 0x334)
        struct.pack_into("<H", text, 0x300, 52)
        struct.pack_into("<H", text, 0x306, 1)
        struct.pack_into("<I", text, 0x314, base + 0x350)
        struct.pack_into("<II", text, 0x31C, base + 0x340, base + 0x344)
        struct.pack_into("<II", text, 0x340, 0x12345678, base + 0x91)
        text[0x350:0x357] = b"Sample\0"

    data = bytearray(0x200)
    data[:4] = b"SCE\0"
    struct.pack_into("<I", data, 4, 3)
    for offset, value in [(64, 0xA0), (72, 0xE0), (88, 0x100)]:
        struct.pack_into("<Q", data, offset, value)
    data[0xA0:0xA6] = b"\x7fELF\x01\x01"
    struct.pack_into("<HH", data, 0xB0, 0xFE00, 40)
    struct.pack_into("<I", data, 0xB8, 0x100)
    struct.pack_into("<HH", data, 0xCA, 32, 1)
    struct.pack_into("<8I", data, 0xE0, 1, 0, base, base, len(text), len(text), 5, 4096)
    contents = zlib.compress(text) if compressed else text
    struct.pack_into("<4Q", data, 0x100, len(data), len(contents), 2 if compressed else 1, 2)
    return data + contents


def main(library):
    run = ctypes.CDLL(library).texel_vita_boot_self_v1
    run.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t]
    run.restype = ctypes.c_int
    with tempfile.TemporaryDirectory() as scratch:
        file = Path(scratch) / "eboot.bin"

        def check(data, expected, phrase, system_root=None):
            file.write_bytes(data)
            report = ctypes.create_string_buffer(256)
            assert run(bytes(file), bytes(system_root) if system_root else None,
                       report, len(report)) == expected, report.value
            assert phrase in report.value.decode(), report.value

        check(executable(), 1, "startup routine returned")
        named = executable()
        struct.pack_into("<I", named, 0x410, 0x12345678)
        check(named, 1, "startup routine returned")
        check(executable(with_import=True, compressed=True), 1, "Sample function 0x12345678")
        for thumb, program in [
            (False, struct.pack("<II", 0xE320F001, 0xE12FFF1E)),  # ARM YIELD, BX LR
            (True, struct.pack("<HH", 0xBF10, 0x4770)),  # Thumb-1
            (True, struct.pack("<HHH", 0xF3AF, 0x8001, 0x4770)),  # Thumb-2
        ]:
            data = executable()
            data[0x280:0x280 + len(program)] = program
            struct.pack_into("<I", data, 0x424, 0x81000080 | thumb)
            check(data, 1, "startup routine returned")
        undefined = executable()
        struct.pack_into("<I", undefined, 0x280, 0xE7F000F0)  # ARM UDF
        struct.pack_into("<I", undefined, 0x424, 0x81000080)
        check(undefined, 1, "UC_ERR_INSN_INVALID")

        def module_request(path):
            data = executable(with_import=True)
            struct.pack_into("<H", data, 0x280, 0x4801)  # ldr r0, [pc, #4]
            struct.pack_into("<I", data, 0x288, 0x81000380)
            struct.pack_into("<I", data, 0x540, 0x2DCC4AFA)
            data[0x580:0x581 + len(path)] = path.encode("ascii") + b"\0"
            return data

        system = Path(scratch) / "firmware"
        module = system / "vs0/sys/external/example.suprx"
        module.parent.mkdir(parents=True)
        module.write_bytes(b"SCE\0")
        firmware_request = module_request("vs0:sys/external/example.suprx")
        check(firmware_request, 1, "No readable module")
        check(firmware_request, 1, "The module is present", system)
        game_module = file.parent / "sce_module" / "example.suprx"
        game_module.parent.mkdir()
        game_module.write_bytes(b"\x7fELF")
        check(module_request("app0:sce_module/example.suprx"), 1, "The module is present")
        check(module_request("app0:sce_module/../sce_module/example.suprx"), 1, "No readable module")
        check(executable()[:100], 0, "Cannot read")
        invalid = executable()
        struct.pack_into("<Q", invalid, 0x100 + 24, 1)
        check(invalid, 0, "encrypted segments")
        invalid = executable()
        struct.pack_into("<Q", invalid, 72, (1 << 64) - 1)
        check(invalid, 0, "prelinked Vita SELF")
    print("Fourteen synthetic Vita startup checks passed.")


if __name__ == "__main__":
    main(sys.argv[1])

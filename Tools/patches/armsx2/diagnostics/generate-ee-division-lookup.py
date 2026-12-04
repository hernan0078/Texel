#!/usr/bin/env python3
"""Generate the exact-arithmetic data used by the optional PS2 combat comparison."""

import argparse
import hashlib
from pathlib import Path
import subprocess
import tempfile

REVISION = "f41b5b5eb1d31727acdda895abd9cde85a7e1fb7"
DIGEST = "36535180b50e5295ad49afa3257d0ce1abebfd2d11b529394aca9433f61f7bd4"
PREAMBLE = """
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
using u8 = uint8_t;
using u32 = uint32_t;
using u64 = uint64_t;
using s32 = int32_t;
using s64 = int64_t;
#define __fi inline
#define EEFPU_MODEL_CALL
#define EE_DIVUNIT_ARM64 0
"""
GENERATOR = """
int main(int argc, char** argv)
{
    static std::array<std::array<u8, 1 << 20>, 3> tables{};
    for (u32 fraction = 0; fraction < (1u << 23); ++fraction)
    {
        const u32 significand = 0x800000u | fraction;
        for (unsigned table = 0; table < tables.size(); ++table)
        {
            const u32 radicand = significand << (1 + (table & 1));
            const u32 floor = table == 2 ? u32((1ull << 47) / significand) : eeISqrt48(u64(radicand) << 22);
            const u32 model = table == 2 ? eeDivideSignificandImpl<false>(0x800000, significand) : eeSqrtSignificand(radicand);
            if (model < floor || model - floor > 1)
                return 1;
            tables[table][fraction >> 3] |= (model - floor) << (fraction & 7);
        }
        if ((eeDivideSignificandImpl<false>(significand, significand) >> 1) != 0x800000 ||
            (eeDivideSignificandImpl<false>(significand, 0x800000) >> 1) != significand)
            return 2;
    }
    FILE* file = std::fopen(argv[1], "wb");
    if (!file)
        return 3;
    for (const auto& table : tables)
        if (std::fwrite(table.data(), 1, table.size(), file) != table.size())
            return 4;
    return std::fclose(file) != 0;
}
"""


def generate(core, cxx):
    source = subprocess.check_output(
        ["git", "-C", str(core), "show", f"{REVISION}:pcsx2/FPU.cpp"], text=True
    )
    divide = source[source.index("struct EeSrtRemainder"):source.index("static __fi u32 eeDivideSignificand(u32")]
    sqrt = source[source.index("static u32 eeISqrt48"):source.index("EEFPU_MODEL_CALL u32 eeSqrtBits")]
    with tempfile.TemporaryDirectory() as scratch:
        directory = Path(scratch)
        program = directory / "generate.cpp"
        binary = directory / "generate"
        data = directory / "tables.bin"
        program.write_text(PREAMBLE + divide + sqrt + GENERATOR)
        subprocess.run([cxx, "-O3", "-std=c++17", str(program), "-o", str(binary)], check=True)
        subprocess.run([str(binary), str(data)], check=True)
        tables = data.read_bytes()
    if len(tables) != 3 << 20 or hashlib.sha256(tables).hexdigest() != DIGEST:
        raise ValueError("The generated bit tables disagree with the pinned arithmetic model")

    header = core / "pcsx2/EEExactDivideTable.inc"
    with tempfile.TemporaryDirectory(dir=header.parent) as staging:
        temporary = Path(staging) / header.name
        with temporary.open("w") as output:
            for offset in range(0, len(tables), 128):
                chunk = tables[offset:offset + 128]
                output.write('"' + "".join(f"\\x{byte:02x}" for byte in chunk) + '"\n')
        temporary.replace(header)
    print(f"Wrote {header} from the pinned arithmetic model. SHA-256 of the bit tables {DIGEST}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", type=Path, help="ARMSX2 checkout")
    parser.add_argument("--cxx", default="c++", help="Host C++ compiler")
    args = parser.parse_args()
    generate(args.core, args.cxx)

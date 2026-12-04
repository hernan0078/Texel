"""Combine an installed Vita game with the matching files from Vita3K's Decrypt All SELF menu."""
import argparse
import os
from pathlib import Path
import shutil
import struct
import tempfile


def title_id(game):
    sfo = game / "sce_sys/param.sfo"
    if not sfo.is_file() or sfo.resolve() != sfo or sfo.stat().st_size > 256 * 1024:
        raise ValueError("Select the installed game folder containing sce_sys/param.sfo.")
    data = sfo.read_bytes()
    if len(data) >= 20 and data[:4] == b"\0PSF":
        keys, values, count = struct.unpack_from("<III", data, 8)
        if 20 + 16 * count <= keys <= values <= len(data):
            for index in range(count):
                key, kind, length, capacity, offset = struct.unpack_from("<HHIII", data, 20 + 16 * index)
                start = values + offset
                if (keys + key + 9 <= values and data[keys+key:keys+key+9] == b"TITLE_ID\0"
                        and kind == 0x0204 and 0 < length <= capacity and start + length <= len(data)):
                    value = data[start:start+length].rstrip(b"\0")
                    if len(value) == 9 and value.isalnum() and value == value.upper():
                        return value.decode("ascii")
    raise ValueError("The installed game's PARAM.SFO has no valid TITLE_ID.")


def executable_layout(path):
    size = path.stat().st_size
    with path.open("rb") as stream:
        def read(offset, length):
            if offset < 0 or offset + length > size:
                raise ValueError(f"Truncated executable: {path.name}")
            stream.seek(offset)
            data = stream.read(length)
            if len(data) != length:
                raise ValueError(f"Could not read {path.name}")
            return data

        is_self = read(0, 4) == b"SCE\0"
        elf_offset = 0
        if is_self:
            if struct.unpack("<I", read(4, 4))[0] != 3:
                raise ValueError(f"Unsupported Vita SELF version in {path.name}")
            elf_offset, programs, _, sections = struct.unpack("<4Q", read(64, 32))
        elf = read(elf_offset, 52)
        kind, machine = struct.unpack_from("<HH", elf, 16)
        if elf[:6] != b"\x7fELF\x01\x01" or machine != 40 or kind not in (0xfe00, 0xfe04):
            raise ValueError(f"Expected a Vita ARM executable in {path.name}")
        entry, phoff = struct.unpack_from("<II", elf, 24)
        width, count = struct.unpack_from("<HH", elf, 42)
        if width != 32 or not 0 < count <= 16:
            raise ValueError(f"Unsupported program headers in {path.name}")
        if not is_self:
            programs = phoff
        layout = []
        protected = False
        for index in range(count):
            ptype, pos, address, _, file_size, memory_size, flags, _ = struct.unpack("<8I", read(programs + 32 * index, 32))
            layout.append((ptype, address, file_size, memory_size, flags))
            if is_self:
                pos, packed, compression, encryption = struct.unpack("<4Q", read(sections + 32 * index, 32))
                if file_size and (encryption not in (1, 2) or compression not in (1, 2)):
                    raise ValueError(f"Invalid SELF segment in {path.name}")
                protected |= bool(file_size and encryption == 1)
            else:
                packed = file_size
            if packed and pos + packed > size:
                raise ValueError(f"Truncated program segment in {path.name}")
        return (kind, entry, tuple(layout)), protected


def prepare(game, exports, output):
    game = game.resolve(strict=True)
    exports = exports.resolve(strict=True)
    output = output.absolute()
    if output.exists() or output.is_symlink():
        raise ValueError(f"Choose a new output folder: {output}")
    if (game / "sce_pfs/files.db").exists():
        raise ValueError("Use the installed ux0/app game folder so its game data is readable.")
    title = title_id(game)
    # Accept a title folder, the export collection, or the emulator's cache directory.
    for candidate in (exports / "decrypted_selfs" / title, exports / title, exports):
        if candidate.name == title and candidate.is_dir():
            exports = candidate
            break
    else:
        raise ValueError(f"No Decrypt All SELF export for {title} in {exports}")
    if any(root == output.resolve() or root in output.resolve().parents for root in (game, exports)):
        raise ValueError("Choose an output folder outside the two inputs.")

    directories = []
    files = {}
    replacements = 0
    for source in sorted(game.rglob("*")):
        rel = source.relative_to(game)
        if any(part.startswith(".") or part == "__MACOSX" for part in rel.parts):
            continue
        if source.is_symlink() or not (source.is_file() or source.is_dir()):
            raise ValueError(f"Unexpected link or special file in game: {rel}")
        if source.is_dir():
            directories.append(rel)
            continue
        if rel.as_posix() == "eboot.bin" or source.suffix.lower() in (".suprx", ".skprx", ".self"):
            layout, protected = executable_layout(source)
            if protected:
                replacement = exports / rel
                if not replacement.is_file() or replacement.resolve() != replacement:
                    raise ValueError(f"Missing exported executable for {title}: {rel}")
                new_layout, still_protected = executable_layout(replacement)
                if still_protected or new_layout != layout:
                    raise ValueError(f"The export for {rel} is protected or has a different executable layout.")
                source = replacement
                replacements += 1
        files[rel] = source
    if Path("eboot.bin") not in files:
        raise ValueError("The game folder is missing eboot.bin.")

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".vita-prepare-") as scratch:
        ready = Path(scratch) / title
        ready.mkdir()
        for rel in directories:
            (ready / rel).mkdir(parents=True, exist_ok=True)
        for rel, source in files.items():
            target = ready / rel
            shutil.copy2(source, target)
        if output.exists() or output.is_symlink():
            raise ValueError(f"The output folder already exists: {output}")
        os.rename(ready, output)
    return title, replacements


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("game", type=Path, help="Installed game directory under ux0/app")
    parser.add_argument("exports", type=Path, help="Vita3K cache/decrypted_selfs directory or title subfolder")
    parser.add_argument("output", type=Path, help="New game folder for import into Texel")
    args = parser.parse_args()
    try:
        title, count = prepare(args.game, args.exports, args.output)
    except (ValueError, OSError) as error:
        parser.exit(1, f"{error}\n")
    print(f"Prepared {title} with {count} exported executable(s) in {args.output}")

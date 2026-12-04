"""Link freestanding ARMv7 libc routines into an interpreted, read-only guest image."""
import argparse
import os
from pathlib import Path
import shutil
import struct
import subprocess

ROOT = Path(__file__).resolve().parents[2]
BASE = 0x30000000
FUNCTIONS = {
    'vita_set_dso': [0xBFE02B3A], 'vita_cxa_atexit': [0x33B83B70],
    'vita_aeabi_atexit': [0xEDC939E1], 'vita_cxa_finalize': [0xB538BF48],
    'printf_': [0x9A004680, 0xFA26BC62], 'vprintf_': [0xE7B5E23E, 0x5EA3B6CE],
    'putchar': [0x7CDAC89C], 'puts': [0x59C3E171, 0x023EAA62],  # puts and sceKernelPuts
    'vita_debug_log': [0x6605AB19],
    'sprintf_': [0x7449B359], 'snprintf_': [0xA1BFF606, 0x8CBA03D5],
    'vsnprintf_': [0xFA6BE467, 0xFE83F2E4], 'memset': [0x6DC1F0D8, 0x632980D7],
    'memcpy': [0x7205BFDB, 0x14E9DBD7], 'memmove': [0xAF5C218D, 0x736753C8],
    'memcmp': [0x7747F6D7, 0x9CC2BFDF], 'strlen': [0x8AECC873], 'strnlen': [0xCD4BD884, 0xAC595E68],
    'strcmp': [0x1B58FA3B, 0xA2FB4D9D], 'strncmp': [0xE4299DCB, 0x660D1F6D],
    'strcpy': [0x85B924B7], 'strncpy': [0x9F87712D, 0xC458D60A],
    'strchr': [0xB9336E16, 0x614076B7], 'strrchr': [0xCEFDD143, 0x6E728AAE],
    'vita_strtol': [0x181827ED], 'vita_stoul': [0xE71C5CDE],
    'vita_wcslen': [0xA778A14B], 'vita_wcsrchr': [0xDF806521], 'vita_mbstowcs': [0x2F75CF9B],
    'vita_wmemcpy': [0xD9F9DDCD], 'vita_wmemmove': [0x53F7EB4B], 'vita_wmemset': [0x4D04A480],
    'vita_gmtime': [0xF283CFE3], 'vita_rand': [0xC0883865], 'vita_srand': [0x3AAD41B0],
    'vita_qsort': [0xA7CBE4A6],
    'uniform_data_f': [0x65DD0C84],
    'program_check': [0xED8B6C69],
    'program_uniform_size': [0x8FA3F9C3],
    'program_count': [0xD5D5FCCD],
    'program_size': [0xBF5E2090],
    'program_type': [0x04BB3C59],
    'program_parameter': [0x06FF9151],
    'program_find_name': [0x277794C4],
    'program_find_semantic': [0x7FFFDD7A, 0x633CAA54],
    'param_index': [0x6E61DDF5],
    'param_name': [0x6AF88A5D],
    'param_type': [0x7B9023C3],
    'param_category': [0x1997DC17],
    'param_components': [0xBD2998D1],
    'param_container': [0xBB58267D],
    'param_array': [0xDBA8D061],
    'param_resource': [0x5C79D59A],
    'param_semantic': [0xAAFD61D5, 0xE6D9C4CE],
    'param_semantic_index': [0xB85CC13E],
    'color_init': [0xED0F6E25],
    'color_disabled': [0x613639FA],
    'color_data': [0x2DB6026C],
    'color_set_data': [0x537CA400],
    'depth_init': [0xCA9D41D1],
    'depth_disabled': [0xA41DB0D6],
    'depth_set_depth': [0x32F280F0],
    'depth_set_stencil': [0xF5D3F3E8],
    'depth_set_mask': [0xF28A688A],
    'texture_mag': [0xFA695FD7], 'texture_min': [0x416764E3], 'texture_mip': [0x1CA9FE0B],
    'texture_u': [0x8699ECF4, 0x4281763E], 'texture_v': [0xFA22F6CC, 0x126CDAA3],
    'texture_palette': [0xDD6AABFA], 'texture_format': [0xE868D2B3],
    'texture_cube': [0x11DC8DC9], 'texture_cube_arbitrary': [0xE3DF5E3B],
    'texture_linear': [0x4811AECB],
    'texture_swizzled': [0xD572D547],
    'texture_tiled': [0xE6F0DB27],
    'texture_swizzled_arbitrary': [0x5DBFBA2C],
    'texture_strided': [0x6679BEF0],
    'patcher_create': [0x05032658], 'patcher_destroy': [0xEAA5B100],
    'patcher_register': [0x2B528462], 'patcher_unregister': [0xF103AF8A],
    'patcher_vertex': [0xB7BBA6D5], 'patcher_fragment': [0x4ED2E49D],
    'patcher_gxp': [0xA949A803], 'patcher_user': [0x96A7E6DD], 'patcher_set_user': [0xF9B8FCFD],
    'patcher_usage': [0x9DBBC71C], 'patcher_refcount': [0x2C5550F0, 0xA1A16FF6],
    'patcher_release': [0xBE2743D1, 0xAC1FF2DA], 'patcher_addref': [0x4CD2D19F, 0x0FD1E589],
    'abs': [0x8E5A06C5], 'strcat': [0x1434FA46], 'strstr': [0x0D5200CB],
    'strcasecmp': [0x184C4B07], 'strncasecmp': [0xAF1CA2F1, 0xB54C0BE4],
    'notify_np_offline': [],
}


def build(out, printf):
    out.mkdir(parents=True, exist_ok=True)
    patch = ROOT / 'Tools/patches/vita/printf-0001-vita-utf16-strings.patch'
    if subprocess.run(['git', '-C', printf, 'apply', '--reverse', '--check', patch],
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        subprocess.run(['git', '-C', printf, 'apply', '--check', patch], check=True)
        subprocess.run(['git', '-C', printf, 'apply', patch], check=True)
    linker = os.environ.get('VITA_LD') or shutil.which('ld.lld')
    if not linker:
        raise SystemExit('Set VITA_LD to the LLVM ld.lld executable, or install lld.')
    flags = ['xcrun', 'clang', '-target', 'armv7-none-eabi', '-mcpu=cortex-a9', '-mfpu=vfpv3',
             '-mfloat-abi=softfp', '-marm', '-O2', '-ffreestanding', '-fno-builtin',
             '-ffunction-sections', '-fdata-sections', '-fno-unwind-tables']
    sources = [ROOT/'Tools/vita-core/guest/libc.c', ROOT/'Tools/vita-core/guest/gxm_patcher.c', ROOT/'Tools/vita-core/guest/gxm_surfaces.c', ROOT/'Tools/vita-core/guest/gxm_program.c', printf/'printf.c']
    objects = []
    for source in sources:
        obj = out/(source.stem + '.o')
        subprocess.run(flags + ['-x', 'c', '-c', str(source), '-o', str(obj)], check=True)
        objects.append(str(obj))
    script = out/'guest.ld'
    script.write_text('SECTIONS { . = 0x30000000; .image : { *(.text*) *(.rodata*) } '
                      '. = ALIGN(4096); .mutable (NOLOAD) : { *(.bss*) } .initialized : { *(.data*) } /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) } }')
    elf = out/'libc.elf'
    subprocess.run([linker, '-T', str(script), '--entry=sprintf_', '--gc-sections',
                    *['--undefined='+name for name in FUNCTIONS], *objects, '-o', str(elf)], check=True)
    binary = elf.read_bytes()
    shoff = struct.unpack_from('<I', binary, 32)[0]
    size, count, names_index = struct.unpack_from('<HHH', binary, 46)
    sections = [struct.unpack_from('<10I', binary, shoff+i*size) for i in range(count)]

    def section_bytes(section):
        return binary[section[4]:section[4]+section[5]]

    names = section_bytes(sections[names_index])
    by_name = {names[s[0]:].split(b'\0',1)[0].decode(): s for s in sections}
    mutable = by_name['.mutable']
    if by_name.get('.initialized', (0,)*10)[5] or mutable[5] > 65536:
        raise ValueError('Unexpected initialized data or oversized BSS in the guest C library')
    program = by_name['.image']
    assert program[3] == BASE
    code = section_bytes(program)
    symtab = by_name['.symtab']
    strings = section_bytes(sections[symtab[6]])
    exports = {}
    for offset in range(symtab[4], symtab[4]+symtab[5], symtab[9]):
        name, value = struct.unpack_from('<II', binary, offset)
        symbol = strings[name:].split(b'\0', 1)[0].decode()
        if symbol in FUNCTIONS:
            assert BASE <= value < BASE + len(code)
            exports[symbol] = value
    if exports.keys() != FUNCTIONS.keys():
        raise ValueError(f'Missing guest C exports: {sorted(FUNCTIONS.keys() - exports.keys())}')
    with (out/'vita_guest_libc.inc').open('w') as f:
        f.write(f'#define GUEST_LIBC_BASE 0x{BASE:08x}u\n')
        f.write(f'#define GUEST_NOTIFY_NP_OFFLINE 0x{exports["notify_np_offline"]:08x}u\n')
        f.write(f'#define GUEST_LIBC_BSS 0x{mutable[3]:08x}u\n#define GUEST_LIBC_BSS_SIZE {(mutable[5]+4095)//4096*4096}u\n')
        f.write('static const unsigned char guest_libc[] = {\n')
        for i in range(0, len(code), 24):
            f.write(','.join(str(value) for value in code[i:i+24])+',\n')
        f.write('};\nstatic uint32_t guest_libc_entry(uint32_t nid) {\n    switch (nid) {\n')
        for symbol, ids in FUNCTIONS.items():
            for nid in ids:
                f.write(f'    case 0x{nid:08x}: return 0x{exports[symbol]:08x};\n')
        f.write('    default: return 0;\n    }\n}\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('printf', type=Path)
    args = parser.parse_args()
    build(args.out, args.printf)

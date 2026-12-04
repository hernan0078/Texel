"""Exercise the actual Vita player with small ARM programs assembled locally."""
import ctypes as C
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

TEXT, DATA, CODE = 0x81000000, 0x82000000, 0x800
DISPLAY = ("SceDisplay", 0x1001, 0x7A410B64)
VBLANK = ("SceDisplay", 0x1001, 0x5795E898)
PAD = ("SceCtrl", 0x1002, 0xA9C3CED6)
MODE = ("SceCtrl", 0x1002, 0xA497B150)
LOAD = ("SceLibKernel", 0x1003, 0x2DCC4AFA)
HELPER = ("SceLibstdcxx", 0x1004, 0x11223344)
SHARED_DATA = 0xABCD4231


def assemble(directory, source, address):
    src, obj, raw = (directory / ("program." + ext) for ext in ("S", "o", "bin"))
    src.write_text(".syntax unified\n.arm\n.cpu cortex-a9\n.text\n.global _start\n_start:\n" + source)
    subprocess.run(["xcrun", "clang", "-target", "armv7-none-eabi", "-c", src, "-o", obj], check=True)
    subprocess.run([os.environ.get("VITA_LD", "ld.lld"), "--oformat=binary", "--image-base=0", "-Ttext", hex(address),
                    obj, "-o", raw], check=True)
    return raw.read_bytes()


def call(index):
    return f"ldr r12, ={TEXT + 0x600 + 16 * index:#x}\nblx r12\n"


def image(directory, source, imports=(), exports=(), relocatable=False, bad_relocation=False,
          data_export=False, data_import=False, disable_libc=False, bad_data_offset=False, tls=False):
    """Build a Vita ELF, including both full and compact relocations in shared modules."""
    base = 0 if relocatable else TEXT
    code = assemble(directory, source, base + CODE)
    assert len(code) < 0x400 and len(imports) <= 12
    text, data, relocs = bytearray(4096), bytearray(256), bytearray()
    text[CODE:CODE + len(code)] = code
    text[0x104:0x10D] = b'TestImage'
    struct.pack_into('<4I', text, 0x124, 0x200, 0x240 if exports or data_export else 0x220, 0xC00, 0xC00 + 52 * len(imports))
    struct.pack_into('<I', text, 0x144, CODE)

    if tls:
        struct.pack_into('<III', text, 0x138, 0x790, 4, 32)
        struct.pack_into('<I', text, 0x790, 0x12345678)

    def pointer(offset, target):
        struct.pack_into('<I', text, offset, base + target)
        if relocatable:
            if offset & 4:
                relocs.extend(struct.pack('<II', 1 | (2 << 8) | ((offset & 4095) << 20),
                                          (offset >> 12) | (target << 10)))
            else:
                relocs.extend(struct.pack('<III', 2 << 8, target, offset))

    def export_table(record, table, library, functions, variables=()):
        values = list(functions) + list(variables)
        struct.pack_into('<4HI', text, record, 32, 1, 0, len(functions), len(variables))
        struct.pack_into('<I', text, record + 16, library)
        pointer(record + 24, table)
        pointer(record + 28, table + 4 * len(values))
        for i, (nid, target) in enumerate(values):
            struct.pack_into('<I', text, table + 4 * i, nid)
            pointer(table + 4 * (len(values) + i), target)

    process = [(0x70FBA1E7, 0x740)] if disable_libc else []
    export_table(0x200, 0x244, 0, [(0x935CD196, CODE)], process)
    if disable_libc:
        struct.pack_into('<II', text, 0x740, 48, 0x32505350)
        pointer(0x740 + 36, 0x7b0)
        struct.pack_into('<I', text, 0x7b0, 0x10000)
    if exports or data_export:
        export_table(0x220, 0x260, HELPER[1], exports, [(SHARED_DATA, 0x780)] if data_export else [])
    if data_export:
        struct.pack_into('<II', text, 0x780, 0xFF123456, 0xFF789ABC)
    for i, (name, library, nid) in enumerate(imports):
        row, table, stub = 0xC00 + i * 52, 0x480 + i * 32, 0x600 + i * 16
        struct.pack_into('<4H', text, row, 52, 1, 0, 1)
        struct.pack_into('<I', text, row + 16, library)
        pointer(row + 20, table + 8)
        pointer(row + 28, table)
        pointer(row + 32, table + 4)
        struct.pack_into('<I', text, table, nid)
        pointer(table + 4, stub)
        text[table + 8:table + 9 + len(name)] = name.encode() + b'\0'
        struct.pack_into('<I', text, stub, 0xE12FFF1E)
        if data_import and library == HELPER[1]:
            struct.pack_into('<H', text, row + 8, 1)
            pointer(row + 36, 0x700)
            pointer(row + 40, 0x704)
            struct.pack_into('<I', text, 0x700, SHARED_DATA)
            pointer(0x704, 0x710)
            struct.pack_into('<6I', text, 0x710, 24 << 4, 0x211,
                             0x100000 if bad_data_offset else 0xE0, 0x212, 0xE4, 4)
    if bad_relocation:
        relocs.extend(struct.pack('<III', 2 << 8, CODE, 0xFFF))
    struct.pack_into('<6I', data, 0, 24, DATA + 0x1000, 512, 0, 480, 272)
    path = b'app0:sce_module/test.suprx\0'
    data[0x80:0x80 + len(path)] = path
    segments = [(1, 0x1000, base, text, 4096, 5), (1, 0x2000, 0 if relocatable else DATA, data, 0x90000, 6)]
    if relocatable:
        segments.append((0x60000000, 0x3000, 0, relocs, len(relocs), 0))
    elf = bytearray(segments[-1][1] + len(segments[-1][3]))
    elf[:7] = b'\x7fELF\x01\x01\x01'
    struct.pack_into('<HHIIIIIHHHHHH', elf, 16, 0xFE04 if relocatable else 0xFE00, 40, 1,
                     0x100, 52, 0, 0, 52, 32, len(segments), 0, 0, 0)
    for i, (kind, offset, address, contents, size, flags) in enumerate(segments):
        struct.pack_into('<8I', elf, 52 + 32 * i, kind, offset, address, address, len(contents), size, flags, 4096)
        elf[offset:offset + len(contents)] = contents
    return elf


class Pad(C.Structure):
    _fields_ = [('buttons', C.c_uint32), ('axes', C.c_ubyte * 4)]


class Frame(C.Structure):
    _fields_ = [('pixels', C.POINTER(C.c_uint32)), ('width', C.c_uint), ('height', C.c_uint)]

def param_sfo(fields):
    records, keys, values = bytearray(), bytearray(), bytearray()
    for key, value in fields.items():
        value = value.encode() + b'\0'
        records.extend(struct.pack('<HHIII', len(keys), 0x204, len(value), len(value), len(values)))
        keys.extend(key.encode() + b'\0')
        values.extend(value)
    key_at = 20 + len(records)
    value_at = (key_at + len(keys) + 3) & ~3
    sfo = struct.pack('<4s4I', b'\0PSF', 0x101, key_at, value_at, len(fields)) + records + keys
    return sfo.ljust(value_at, b'\0') + values


def benchmark_vpk(destination):
    """120 million ARM loop instructions followed by a visible framebuffer submission."""
    source = 'ldr r0, =60000000\ncount: subs r0, r0, #1\nbne count\n'
    source += f'ldr r4, ={DATA + 4096:#x}\nldr r1, =0xff3bba3a\nldr r2, =139264\n'
    source += 'fill: str r1, [r4], #4\nsubs r2, r2, #1\nbne fill\n'
    source += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'next: ' + call(1) + 'b next\n'
    sfo = param_sfo({"APP_VER": "01.00", "CATEGORY": "gd", "STITLE": "Vita Import Benchmark",
                     "TITLE": "Vita Import Benchmark", "TITLE_ID": "TXEL00003"})
    with tempfile.TemporaryDirectory() as directory, zipfile.ZipFile(destination, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('eboot.bin', image(Path(directory), source, [DISPLAY, VBLANK]))
        package.writestr('sce_sys/param.sfo', sfo)


def touch_vpk(destination):
    """Show blue on release, orange on front touch, green on rear touch, magenta on both."""
    mode = ("SceTouch", 0x1007, 0x1B9C5D14)
    peek = ("SceTouch", 0x1007, 0xFF082DF0)
    source = "mov r0,#0\nmov r1,#1\n" + call(2) + "mov r0,#1\nmov r1,#1\n" + call(2)
    source += f"ldr r4, ={DATA+512:#x}\nmvn r6,#0\nread: mov r0,#0\nmov r1,r4\nmov r2,#1\n" + call(3)
    source += "ldr r5,[r4,#12]\nmov r0,#1\nmov r1,r4\nmov r2,#1\n" + call(3)
    source += "ldr r0,[r4,#12]\norr r5,r5,r0,lsl #1\ncmp r5,r6\nbeq next\nmov r6,r5\n"
    source += f"adr r0, colors\nldr r1,[r0,r5,lsl #2]\nldr r0, ={DATA+4096:#x}\nldr r2, =139264\n"
    source += "fill: str r1,[r0],#4\nsubs r2,r2,#1\nbne fill\n"
    source += f"ldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "next: " + call(1) + "b read\n"
    source += ".balign 4\ncolors: .word 0xffe65a19,0xff168afa,0xff38cb20,0xffe338de\n"
    sfo = param_sfo({"CATEGORY": "gd", "TITLE": "Texel Touch Panels", "TITLE_ID": "TXEL00004"})
    with tempfile.TemporaryDirectory() as directory, zipfile.ZipFile(destination, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('eboot.bin', image(Path(directory), source, [DISPLAY, VBLANK, mode, peek]))
        package.writestr('sce_sys/param.sfo', sfo)


def rgb(abgr):
    return ((abgr & 255) << 16) | (abgr & 0xff00) | ((abgr >> 16) & 255)


class PlayerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.game = self.root / 'eboot.bin'
        self.error = C.create_string_buffer(256)

    def open(self, system=None):
        player = lib.vita_player_open(bytes(self.game), bytes(system) if system else None, self.error, len(self.error))
        self.assertTrue(player, self.error.value)
        self.addCleanup(lib.vita_player_close, player)
        return player

    def step(self, player, buttons=0, axes=(128,128,128,128)):
        # A heavily loaded host can exhaust a wall-clock quantum before reaching the first vblank.
        for _ in range(100):
            frame = Frame()
            ok = lib.vita_player_step(player, Pad(buttons, (C.c_ubyte * 4)(*axes)), C.byref(frame), self.error, len(self.error))
            if not ok or frame.pixels:
                return ok, frame
        self.fail('Guest did not submit a frame or report a failure')

    def test_formats_vita_utf16_paths_and_utf8_precision(self):
        snprintf = ("SceLibc", 0x1006, 0xA1BFF606)
        program = f"ldr r4, ={DATA + 4096:#x}\nmov r0, r4\nmov r1, #32\nadr r2, fmt\nadr r3, name\n"
        program += "sub sp, sp, #8\nadr r5, platform\nstr r5, [sp]\n" + call(2)
        program += "add sp, sp, #8\nstr r0, [r4,#32]\nadd r0, r4, #40\nmov r1,#8\nadr r2, limited\nadr r3, unicode\n" + call(2)
        program += f"str r0,[r4,#48]\nldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "wait: " + call(1) + "b wait\n"
        program += '.balign 4\nfmt: .asciz "%ls_%ls.ipk"\nlimited: .asciz "%6.5ls"\n.balign 2\n'
        program += 'name: .short 98,117,110,100,108,101,0\nplatform: .short 86,73,84,65,0\nunicode: .short 0x00e9,0xd83d,0xde00,0\n'
        self.game.write_bytes(image(self.root, program, [DISPLAY, VBLANK, snprintf]))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        expected = b'bundle_VITA.ipk\0'
        for i in range(0, len(expected), 4):
            self.assertEqual(frame.pixels[i//4], rgb(int.from_bytes(expected[i:i+4], 'little')))
        self.assertEqual(frame.pixels[8], rgb(len(expected)-1))
        self.assertEqual(frame.pixels[10], rgb(int.from_bytes(b'    ', 'little')))
        self.assertEqual(frame.pixels[11], rgb(int.from_bytes(b'\xc3\xa9\0\0', 'little')))
        self.assertEqual(frame.pixels[12], rgb(6))

    def test_front_touch_samples_and_release(self):
        self.check_panel(0)

    def test_rear_touch_samples_and_release(self):
        self.check_panel(1)

    def check_panel(self, port):
        mode = ("SceTouch", 0x1007, 0x1B9C5D14)
        peek = ("SceTouch", 0x1007, 0xFF082DF0)
        force = ("SceTouch", 0x1007, 0xB18370C2)
        s = f"ldr r4, ={DATA+512:#x}\nldr r5, ={DATA+4096:#x}\nmov r0,#{port}\nmov r1,#1\n" + call(2)
        s += f"mov r0,#{port}\n" + call(4) + "loop: " + call(1)
        s += f"mov r0,#{port}\nmov r1,r4\nmov r2,#1\n" + call(3)
        s += "ldr r0,[r4,#12]\nstr r0,[r5]\nldrh r0,[r4,#18]\nstr r0,[r5,#4]\nldrh r0,[r4,#20]\nstr r0,[r5,#8]\n"
        s += "ldrb r0,[r4,#17]\nstr r0,[r5,#12]\n"
        s += f"ldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "b loop\n"
        self.game.write_bytes(image(self.root, s, [DISPLAY, VBLANK, mode, peek, force]))
        player = self.open()
        lib.vita_player_panel_touch(player, port, 32767, -32768, 1)
        ok, frame = self.step(player)
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:4], [rgb(1),rgb(1919),rgb(108 if port else 0),rgb(128)])
        lib.vita_player_panel_touch(player, port, 0, 0, 0)
        ok, frame = self.step(player)
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[0], 0)

    def test_signed_and_unsigned_long_text_conversion(self):
        imports = [DISPLAY, VBLANK, ("SceLibc", 0x1006, 0xE71C5CDE), ("SceLibc", 0x1006, 0x181827ED)]
        samples = (("  +0xfeed!", 0, 2, 0xfeed, 9), ("-2.", 10, 2, 0xfffffffe, 2),
                   ("-42949672960?", 0, 2, 0xffffffff, 12), ("z", 10, 2, 0, 0),
                   ("-2147483649!", 10, 3, 0x80000000, 11), ("2147483650", 10, 3, 0x7fffffff, 10))
        code = f"ldr r4, ={DATA + 4096:#x}\n"
        strings = []
        for i, (text, base, function, _, _) in enumerate(samples):
            code += f"ldr r5,=value{i}\nmov r0,r5\nadd r1,r4,#64\nmov r2,#{base}\n" + call(function)
            code += f"str r0,[r4,#{8*i}]\nlsr r2,r0,#24\nstr r2,[r4,#{80+4*i}]\n"
            code += f"ldr r1,[r4,#64]\nsub r1,r1,r5\nstr r1,[r4,#{8*i+4}]\n"
            strings.append(f'value{i}: .asciz "{text}"\n')
        code += f"ldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "wait: " + call(1) + "b wait\n"
        self.game.write_bytes(image(self.root, code + ''.join(strings), imports))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        for i, (_, _, _, result, consumed) in enumerate(samples):
            self.assertEqual(frame.pixels[2*i:2*i+2], [rgb(result), rgb(consumed)])
            self.assertEqual(frame.pixels[20+i], rgb(result >> 24))

    def test_mbstowcs_converts_utf8_without_splitting_a_surrogate_pair(self):
        convert = ("SceLibc", 0x1006, 0x2F75CF9B)
        code = f"ldr r4, ={DATA + 4096:#x}\n"
        code += "add r0,r4,#32\nadr r1,name\nmov r2,#5\n" + call(2) + "str r0,[r4]\n"
        for i in range(5):
            code += f"ldrh r1,[r4,#{32 + i*2}]\nstr r1,[r4,#{4 + i*4}]\n"
        code += "mov r0,#0\nadr r1,name\nmov r2,#0\n" + call(2) + "str r0,[r4,#24]\n"
        code += "add r0,r4,#48\nadr r1,emoji\nmov r2,#1\n" + call(2) + "str r0,[r4,#28]\n"
        code += "mov r0,#0\nadr r1,invalid\nmov r2,#5\n" + call(2) + "str r0,[r4,#44]\n"
        code += f"ldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "wait: " + call(1) + "b wait\n"
        code += "name: .byte 65,0xc3,0xa9\nemoji: .byte 0xf0,0x9f,0x98,0x80,0\ninvalid: .byte 0xed,0xa0,0x80,0\n"
        self.game.write_bytes(image(self.root, code, [DISPLAY, VBLANK, convert]))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:8], [rgb(x) for x in (4, 65, 0xe9, 0xd83d, 0xde00, 0, 4, 0)])
        self.assertEqual(frame.pixels[11], rgb(0xffffffff))
        self.assertEqual(frame.pixels[12], 0)

    def test_offline_network_service_delivers_initial_state_to_guest(self):
        nids = (0x04D9F484, 0x44239C35, 0x3B0AE9A9, 0x54060DF6, 0x19E40AE1)
        imports = [('SceNpManager', 0x1006, nid) for nid in nids]
        src = f'ldr r8, ={DATA + 4096:#x}\nmov r0, #0\nmov r1, #0\n' + call(2)
        src += 'str r0, [r8,#16]\nadr r0, notified\nmov r1, r8\n' + call(3)
        src += call(4) + call(4) + 'add r0,r8,#12\n' + call(5) + call(6)
        src += 'mov r0,r8\n' + call(5) + 'str r0,[r8,#20]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        src += ('notified: str r0,[r2]\nstr r1,[r2,#4]\nldr r3,[r2,#8]\n'
                'add r3,r3,#1\nstr r3,[r2,#8]\nbx lr\n')
        self.game.write_bytes(image(self.root, src, [DISPLAY, VBLANK] + imports))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual([frame.pixels[i] for i in range(6)],
                         [rgb(v) for v in (1, 0, 1, 1, 0, 0x80550002)])

    def test_pcm_output_is_mixed_with_per_channel_volume(self):
        ports = [("SceAudio", 0x1090, n) for n in (0x5BC341E4, 0x64167F11, 0x02DB3F5F)]
        s = "mov r0,#0\nmov r1,#4\nldr r2,=48000\nmov r3,#1\n" + call(2)
        s += "mov r4,r0\nmov r1,#3\nadr r2,volume\n" + call(3)
        s += "mov r0,r4\nadr r1,pcm\n" + call(4) + call(1)
        s += f"ldr r0,={DATA:#x}\nmov r1,#1\n" + call(0) + "wait: " + call(1) + "b wait\n"
        s += ".balign 4\nvolume: .word 32768,16384\npcm: .short 1000,-1000,2000,-2000,-3000,3000,-4000,4000\n"
        self.game.write_bytes(image(self.root, s, [DISPLAY,VBLANK]+ports))
        player = self.open()
        ok, _ = self.step(player)
        self.assertTrue(ok, self.error.value)
        samples = C.POINTER(C.c_int16)()
        self.assertEqual(lib.vita_player_audio(player, C.byref(samples)), 4)
        self.assertEqual(samples[:8], [1000,-500,2000,-1000,-3000,1500,-4000,2000])

    def test_event_flag_wait_and_clear(self):
        create = ("SceLibKernel", 0x1020, 0x8516D040)
        signal = ("SceThreadmgr", 0x1021, 0xEC94DFF7)
        wait = ("SceLibKernel", 0x1020, 0x83C0E2AF)
        s = "mov r0,#0\nmov r1,#4096\nmov r2,#1\nmov r3,#0\n" + call(2)
        s += "mov r4,r0\nmov r1,#2\n" + call(3)
        s += f"ldr r5,={DATA+4096:#x}\nsub sp,sp,#8\nmov r0,#0\nstr r0,[sp]\n"
        s += "mov r0,r4\nmov r1,#3\nmov r2,#4\nmov r3,r5\n" + call(4)
        s += "str r0,[r5,#4]\nadd r0,r5,#12\nstr r0,[sp]\nmov r0,r4\nmov r1,#1\nmov r2,#0\nmov r3,#0\n" + call(4)
        s += f"str r0,[r5,#8]\nadd sp,sp,#8\nldr r0,={DATA:#x}\nmov r1,#1\n" + call(0) + "end: " + call(1) + "b end\n"
        self.game.write_bytes(image(self.root, s, [DISPLAY,VBLANK,create,signal,wait]))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:3], [rgb(3),0,rgb(0x80028005)])

    def test_framebuffer_input_and_context(self):
        program = 'mov r0, #1\n' + call(3) + f'ldr r4, ={DATA:#x}\nldr r5, ={DATA + 4096:#x}\nmov r6, #0\n'
        program += 'loop: mov r0, #0\nadd r1, r4, #64\nmov r2, #1\n' + call(2)
        program += 'ldr r0, [r4, #72]\nstr r0, [r5]\nldr r0, [r4, #76]\nstr r0, [r5, #4]\n'
        program += 'add r6, r6, #1\nstr r6, [r5, #2048]\nmov r0, r4\nmov r1, #1\n' + call(0) + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, program, [DISPLAY, VBLANK, PAD, MODE]))
        p = self.open()
        for i, (buttons, axes) in enumerate([(0x4000, (1,2,3,4)), (0x10, (5,6,7,8))], 1):
            ok, frame = self.step(p, buttons, axes)
            self.assertTrue(ok, self.error.value)
            self.assertEqual((frame.width, frame.height), (480, 272))
            self.assertEqual(frame.pixels[0], rgb(buttons))
            self.assertEqual(frame.pixels[1], rgb(int.from_bytes(bytes(axes), 'little')))
            self.assertEqual(frame.pixels[480], rgb(i))

    def module_game(self, name=HELPER, explicit=False):
        source = 'mov r4, #19\n'
        if explicit:
            source += f'ldr r0, ={DATA + 128:#x}\nmov r1, #0\nmov r2, #0\nstr r2, [sp, #4]\n' + call(3)
        source += 'mov r0, r4\n' + call(2) + f'ldr r1, ={DATA + 4096:#x}\nstr r0, [r1]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, name] + ([LOAD] if explicit else [])))

    def module(self, path, bad=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(image(self.root, 'mov r0, #0\nbx lr\nadd r0, r0, #5\nbx lr\n',
                               exports=[(HELPER[2], CODE + 8)], relocatable=True, bad_relocation=bad))

    def test_unreadable_optional_firmware_does_not_abort_the_game(self):
        system = self.root / 'firmware'
        directory = system / 'vs0/sys/external'
        directory.mkdir(parents=True)
        for module in ('libngs', 'libhttp'):
            (directory / (module + '.suprx')).write_bytes(b'unsupported system image')
        sysmodule = [('SceSysmodule', 0x1019, nid) for nid in (0x79A0160A, 0x53099B7A)]
        code = f'ldr r8, ={DATA + 4096:#x}\nmov r0, #11\n' + call(2) + 'str r0, [r8]\n'
        code += 'mov r0, #11\n' + call(3) + 'str r0, [r8, #4]\n'
        code += 'mov r0, #2\n' + call(2) + 'str r0, [r8, #8]\n'
        code += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'wait: ' + call(1) + 'b wait\n'
        self.game.write_bytes(image(self.root, code, [DISPLAY, VBLANK] + sysmodule))
        ok, frame = self.step(self.open(system))
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:3], [0, 0, rgb(0x805A10FF)])

    def test_readable_selected_firmware_exports(self):
        self.module_game()
        system = self.root / 'firmware'
        self.module(system / 'vs0/sys/external/libc.suprx')
        ok, frame = self.step(self.open(system))
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[0], rgb(24))

    def test_app_module_returns_and_exports(self):
        self.module_game(explicit=True)
        self.module(self.root / 'sce_module/test.suprx')
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[0], rgb(24))

    def test_shared_library_data_relocations(self):
        source = f'ldr r6, ={DATA + 224:#x}\nldr r5, ={DATA + 4096:#x}\n'
        source += 'ldr r1, [r6]\nldr r0, [r1]\nstr r0, [r5]\nldr r1, [r6, #4]\nldr r0, [r1]\nstr r0, [r5, #4]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        module = self.root / 'sce_module/libc.suprx'
        module.parent.mkdir()
        module.write_bytes(image(self.root, 'mov r0, #0\nbx lr\n', relocatable=True, data_export=True))
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, HELPER], data_import=True))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:2], [rgb(0xFF123456), rgb(0xFF789ABC)])
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, HELPER],
                                    data_import=True, bad_data_offset=True))
        self.assertFalse(lib.vita_player_open(bytes(self.game), None, self.error, len(self.error)))
        self.assertIn(b'data symbol', self.error.value)

    def test_get_process_param_returns_the_main_executable_export(self):
        get_param = ("SceProcessmgr", 0x1006, 0x2BE3E066)
        for exported in (False, True):
            with self.subTest(exported=exported):
                code = f"ldr r4, ={DATA + 4096:#x}\n" + call(2)
                code += "str r0,[r4]\n"
                if exported:
                    code += "ldr r1,[r0,#4]\nstr r1,[r4,#4]\n"
                code += f"ldr r0, ={DATA:#x}\nmov r1,#1\n" + call(0) + "wait: " + call(1) + "b wait\n"
                self.game.write_bytes(image(self.root, code, [DISPLAY, VBLANK, get_param], disable_libc=exported))
                ok, frame = self.step(self.open())
                self.assertTrue(ok, self.error.value)
                self.assertEqual(frame.pixels[0], rgb(TEXT + 0x740 if exported else 0))
                if exported:
                    self.assertEqual(frame.pixels[1], rgb(0x32505350))

    def test_game_supplied_fios_library_is_preloaded_for_fios_imports(self):
        self.module_game(("SceFios2", HELPER[1], HELPER[2]))
        self.module(self.root / 'sce_module/libfios2.suprx')
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[0], rgb(24))

    def test_fios2_user_overlay_calls_from_newer_fios_libraries(self):
        # God of War Collection's libfios2 imports the SceFios2User "02" overlay calls.
        fios = [("SceFios2User", 0x1030, nid) for nid in (0x6C4BE9CD, 0x1DD808D1, 0x61C4AAC4, 0x70321220, 0x23B8DB1D)]
        s = f"ldr r7, ={DATA + 4096:#x}\nldr r6, ={DATA + 8192:#x}\n"
        s += "mov r0, #0\nadr r1, overlay\nmov r2, r6\n" + call(2) + "str r0, [r7]\n"
        s += "sub sp, sp, #8\nmov r0, #4\nstr r0, [sp]\nadd r0, r6, #32\nstr r0, [sp, #4]\n"
        s += "mov r0, #0\nmov r1, #0\nmov r2, #255\nadd r3, r6, #16\n" + call(3) + "add sp, sp, #8\n"
        s += "ldr r0, [r6, #32]\nstr r0, [r7, #4]\n"
        s += "sub sp, sp, #16\nmov r0, #64\nstr r0, [sp]\nmov r0, #0\nstr r0, [sp, #4]\nmov r0, #255\nstr r0, [sp, #8]\n"
        s += "mov r0, #0\nmov r1, #0\nadr r2, inpath\nadd r3, r6, #64\n" + call(4) + "add sp, sp, #16\n"
        s += "ldr r0, [r6, #68]\nstr r0, [r7, #8]\n"
        s += "mov r0, #1\n" + call(5) + call(6) + "str r0, [r7, #12]\n"
        s += "ldr r0, [r6]\nldr r1, [r6, #16]\nsub r0, r0, r1\nstr r0, [r7, #16]\n"
        s += f"ldr r0, ={DATA:#x}\nmov r1, #1\n" + call(0) + "end: " + call(1) + "b end\n"
        s += ".balign 4\noverlay: .byte 0, 1\n.short 7, 7, 0\n.word 0, 0\n"
        s += '.ascii "/app0/a"\n.space 285\n.ascii "/app0/b"\n.space 285\n'
        s += 'inpath: .asciz "/app0/a/x.bin"\n'
        self.game.write_bytes(image(self.root, s, [DISPLAY, VBLANK] + fios))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        # Added (0), listed once, "/app0/a/x.bin" resolved to "/app0/b/x.bin" ("0/b/"), thread disabled, same ID.
        self.assertEqual(frame.pixels[:5], [0, rgb(1), rgb(0x2F622F30), rgb(1), 0])

    def test_motion_sampling_lifecycle_and_stationary_state(self):
        funcs = [('SceMotion', 0x1018, nid) for nid in (0x28034AC9, 0xBDB32767, 0xAF32CB1D)]
        code = f'ldr r8, ={DATA + 4096:#x}\nadd r7, r8, #128\nmov r0, r7\n' + call(3) + 'str r0, [r8]\n'
        code += call(2) + 'str r0, [r8, #4]\n' + call(2) + 'str r0, [r8, #8]\n'
        code += 'mov r0, r7\n' + call(3) + 'str r0, [r8, #12]\n' + call(4) + 'str r0, [r8, #16]\n'
        code += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'wait: ' + call(1) + 'b wait\n'
        self.game.write_bytes(image(self.root, code, [DISPLAY, VBLANK] + funcs))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:5], [rgb(x) for x in (0x80360206, 0, 0x80360207, 0, 0)])
        self.assertEqual(frame.pixels[35], rgb(0xBF800000))
        self.assertEqual(frame.pixels[32 + 196//4], rgb(0x3F800000))

    def test_process_can_disable_libc_preload(self):
        self.module(self.root / 'sce_module/libc.suprx')
        self.game.write_bytes(image(self.root, call(0), [HELPER], disable_libc=True))
        ok, frame = self.step(self.open())
        self.assertFalse(ok)
        self.assertFalse(frame.pixels)
        self.assertIn(b'0x11223344', self.error.value)

    def test_same_function_id_in_another_library(self):
        self.module_game((HELPER[0], HELPER[1]+1, HELPER[2]))
        self.module(self.root / 'sce_module/libc.suprx')
        ok, frame = self.step(self.open())
        self.assertFalse(ok)
        self.assertFalse(frame.pixels)
        self.assertIn(b'0x11223344', self.error.value)

    def test_invalid_relocation(self):
        self.module_game(explicit=True)
        self.module(self.root / 'sce_module/test.suprx', bad=True)
        ok, frame = self.step(self.open())
        self.assertFalse(ok)
        self.assertFalse(frame.pixels)
        self.assertIn(b'relocation', self.error.value)

    def test_module_symlink(self):
        self.module_game()
        outside = self.root / 'outside/module'
        self.module(outside)
        path = self.root / 'sce_module/libc.suprx'
        path.parent.mkdir()
        path.symlink_to(outside)
        ok, frame = self.step(self.open())
        self.assertFalse(ok)
        self.assertFalse(frame.pixels)
        self.assertIn(b'0x11223344', self.error.value)

    def test_file_reads_and_seeks_stay_in_game_folder(self):
        io = [('SceIofilemgr', 0x1005, nid) for nid in (0x6C60AC61, 0xFDB32293, 0x49252B9B, 0xC70B8886)]
        source = f'ldr r8, ={DATA + 4096:#x}\nldr r0, ={DATA + 128:#x}\nmov r1, #1\n' + call(2)
        source += 'cmp r0, #0\nblt finished\nmov r4, r0\nmov r1, #1\nmov r2, #0\n' + call(4)
        source += 'mov r0, r4\nmov r1, r8\nmov r2, #4\n' + call(3)
        source += 'mov r0, r4\n' + call(5) + 'finished: str r0, [r8, #4]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        program = image(self.root, source, [DISPLAY, VBLANK] + io)
        payload = bytes([0, 0x12, 0x34, 0x56, 0xff])
        (self.root / 'payload.bin').write_bytes(payload)
        (self.root / 'alias.bin').symlink_to(self.root / 'payload.bin')
        for path, expected in [('app0:payload.bin', 0), ('app0:alias.bin', 0x8001000d),
                               ('app0:../payload.bin', 0x8001000d)]:
            with self.subTest(path=path):
                encoded = path.encode() + b'\0'
                program[0x2080:0x2080 + len(encoded)] = encoded
                self.game.write_bytes(program)
                ok, frame = self.step(self.open())
                self.assertTrue(ok, self.error.value)
                self.assertEqual(frame.pixels[0], 0 if expected else rgb(0xff563412))
                self.assertEqual(frame.pixels[1], rgb(expected))

    def test_positioned_read_preserves_cursor_and_fstat_reports_length(self):
        functions = (0x6C60AC61, 0x52315AD7, 0xFDB32293, 0x57F8CD25)
        io = [('SceLibKernel', 0x1003, nid) for nid in functions]
        s = f'ldr r8, ={DATA + 4096:#x}\nadr r0, path\nmov r1, #1\n' + call(2) + 'mov r4, r0\n'
        s += 'sub sp, sp, #8\nmov r0, #4\nmov r1, #0\nstrd r0, r1, [sp]\n'
        s += 'mov r0, r4\nmov r1, r8\nmov r2, #4\n' + call(3) + 'add sp, sp, #8\n'
        s += 'mov r0, r4\nadd r1, r8, #4\nmov r2, #4\n' + call(4)
        s += 'mov r0, r4\nadd r1, r8, #64\n' + call(5) + 'str r0, [r8, #8]\n'
        s += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'wait: ' + call(1) + 'b wait\n'
        s += 'path: .asciz "app0:data.bin"\n'
        (self.root / 'data.bin').write_bytes(b'abcdefgh')
        self.game.write_bytes(image(self.root, s, [DISPLAY, VBLANK] + io))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:3], [rgb(int.from_bytes(v, 'little')) for v in (b'efgh', b'abcd', bytes(4))])
        self.assertEqual(frame.pixels[18], rgb(8))

    def test_saves_persist_per_title_and_game_files_are_read_only(self):
        io = [('SceIofilemgr', 0x1005, nid) for nid in (0x6C60AC61, 0x34EFD876, 0xFDB32293, 0xC70B8886)]
        save_root = self.root / 'saves'
        save_root.mkdir()
        (self.root / 'sce_sys').mkdir()
        payload = b'VITA'

        def run(title, path, write):
            (self.root / 'sce_sys/param.sfo').write_bytes(param_sfo({'TITLE_ID': title}))
            source = f'ldr r8, ={DATA + 4096:#x}\nldr r0, ={DATA + 128:#x}\n'
            source += f'ldr r1, ={0x602 if write else 1}\n' + call(2)
            source += 'cmp r0, #0\nblt done\nmov r4, r0\n'
            if write:
                source += f'ldr r1, ={int.from_bytes(payload, "little"):#x}\nstr r1, [r8]\n'
            source += 'mov r1, r8\nmov r2, #4\n' + call(3 if write else 4)
            source += 'mov r5, r0\nmov r0, r4\n' + call(5) + 'mov r0, r5\n'
            source += f'done: str r0, [r8,#4]\nldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0)
            source += 'loop: ' + call(1) + 'b loop\n'
            program = image(self.root, source, [DISPLAY, VBLANK] + io)
            encoded = path.encode() + b'\0'
            program[0x2080:0x2080 + len(encoded)] = encoded
            self.game.write_bytes(program)
            player = self.open()
            self.assertEqual(lib.vita_player_set_save_root(player, bytes(save_root)), 1)
            ok, frame = self.step(player)
            self.assertTrue(ok, self.error.value)
            return frame.pixels[0], frame.pixels[1]

        path = 'savedata0:progress.bin'
        pixels = rgb(int.from_bytes(payload, 'little')), rgb(len(payload))
        self.assertEqual(run('TXEL00004', path, True), pixels)
        self.assertEqual((save_root / 'VitaSaves/TXEL00004/progress.bin').read_bytes(), payload)
        self.assertEqual(run('TXEL00004', path, False), pixels)
        self.assertEqual(run('TXEL00005', path, False)[1], rgb(0x80010002))
        self.assertEqual(run('TXEL00004', 'app0:progress.bin', True)[1], rgb(0x8001001e))
        self.assertFalse((self.root / 'progress.bin').exists())

    def test_save_transaction_preserves_file_and_slot_after_failed_update(self):
        app = [('SceAppUtil', 0x1007, n) for n in (0xDAFFE671, 0x607647BA, 0x93F0D89F)]
        slot, items, blob = DATA + 0x300, DATA + 0x380, DATA + 0x480
        param, output = DATA + 0x600, DATA + 0xA00
        src = f'ldr r8, ={DATA + 4096:#x}\nldr r0, ={param:#x}\nldr r1, ={output:#x}\n' + call(2)
        src += f'ldr r4, ={slot:#x}\nldr r5, ={items:#x}\nldr r6, ={blob:#x}\n'
        src += f'mov r0,#2\nstr r0,[r4]\nldr r1, ={param:#x}\nstr r1,[r4,#4]\n'
        src += 'ldr r2, =0x41424344\nstr r2,[r1,#4]\nstr r2,[r6]\n'
        src += f'ldr r0, ={DATA + 128:#x}\nstr r0,[r5]\nstr r6,[r5,#4]\nmov r0,#4\nstr r0,[r5,#8]\n'
        src += 'mov r1,#1\nstr r1,[r5,#24]\nsub sp,sp,#8\nmov r3,#0\nstr r3,[sp]\n'
        src += 'mov r0,r4\nmov r1,r5\nmov r2,#1\n' + call(3) + 'str r0,[r8]\n'
        src += f'mov r0,#2\nldr r1, ={output:#x}\nmov r2,#0\n' + call(4) + 'str r0,[r8,#4]\n'
        src += f'ldr r0, ={output + 4:#x}\nldr r0,[r0]\nstr r0,[r8,#8]\n'
        src += f'ldr r0, ={DATA + 160:#x}\nstr r0,[r5,#64]\nmov r0,#99\nstr r0,[r6]\n'
        src += 'mov r0,r4\nmov r1,r5\nmov r2,#2\nmov r3,#0\n' + call(3) + 'str r0,[r8,#12]\nadd sp,sp,#8\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        program = image(self.root, src, [DISPLAY, VBLANK] + app)
        for offset, path in [(128, b'progress.bin\0'), (160, b'app0:invalid.bin\0')]:
            program[0x2000 + offset:0x2000 + offset + len(path)] = path
        self.game.write_bytes(program)
        (self.root / 'sce_sys').mkdir()
        (self.root / 'sce_sys/param.sfo').write_bytes(param_sfo({'TITLE_ID': 'TXEL00004'}))
        player = self.open()
        self.assertEqual(lib.vita_player_set_save_root(player, bytes(self.root)), 1)
        ok, frame = self.step(player)
        self.assertTrue(ok, self.error.value)
        self.assertEqual([frame.pixels[i] for i in range(4)], [0, 0, rgb(0x41424344), rgb(0x80100600)])
        root = self.root / 'VitaSaves/TXEL00004'
        self.assertEqual((root / 'progress.bin').read_bytes(), b'DCBA')
        self.assertEqual(sorted(p.name for p in root.iterdir()), ['progress.bin', 'sce_sys'])

    def test_guest_file_and_directory_metadata(self):
        service = ('SceLibKernel', 0x1003, 0xBCA5B623)
        src = f'ldr r0, ={DATA + 128:#x}\nldr r8, ={DATA + 4096:#x}\nmov r1,r8\n'
        src += call(2) + 'str r0,[r8,#96]\n' + f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0)
        src += 'loop: ' + call(1) + 'b loop\n'
        program = image(self.root, src, [DISPLAY, VBLANK, service])
        (self.root / 'assets').mkdir()
        (self.root / 'assets/sample').write_bytes(b'file content')
        (self.root / 'alias').symlink_to(self.root / 'assets/sample')
        for path, mode, kind, size, error in [('app0:assets/sample', 0x2124, 0x20, 12, 0),
                                              ('app0:assets', 0x116D, 0x10, 0, 0),
                                              ('app0:alias', 0, 0, 0, 0x8001000D)]:
            with self.subTest(path=path):
                data = path.encode() + b'\0'
                program[0x2080:0x2080 + len(data)] = data
                self.game.write_bytes(program)
                ok, frame = self.step(self.open())
                self.assertTrue(ok, self.error.value)
                self.assertEqual(frame.pixels[:3], [rgb(x) for x in (mode, kind, size)])
                self.assertEqual(frame.pixels[24], rgb(error))

    def test_directory_handles_have_independent_cursors(self):
        io = [('SceLibKernel', 0x1003, 0xA9283DD0), ('SceLibKernel', 0x1003, 0x9C8B6624),
              ('SceIofilemgr', 0x1005, 0x422A221A)]
        src = f'ldr r8, ={DATA + 4096:#x}\nldr r0, ={DATA + 128:#x}\n' + call(2) + 'mov r4,r0\n'
        src += f'ldr r0, ={DATA + 128:#x}\n' + call(2) + 'mov r5,r0\n'
        for index, handle in enumerate(('r4', 'r5', 'r4', 'r5')):
            src += f'mov r0,{handle}\nadd r1,r8,#128\n' + call(3) + f'str r0,[r8,#{4*index}]\n'
        src += 'mov r0,r4\n' + call(4) + 'mov r0,r5\n' + call(4)
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        program = image(self.root, src, [DISPLAY, VBLANK] + io)
        path = b'app0:assets\0'
        program[0x2080:0x2080 + len(path)] = path
        directory = self.root / 'assets'
        directory.mkdir()
        (directory / 'room').write_bytes(b'1234')
        self.game.write_bytes(program)
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual([frame.pixels[i] for i in range(4)], [rgb(1), rgb(1), 0, 0])
        self.assertEqual(frame.pixels[(128 + 88) // 4], rgb(int.from_bytes(b'room', 'little')))

    def test_uniform_conversion_and_padding_in_guest_and_host(self):
        uniform = ('SceGxm', 0xC7D89964, 0x65DD0C84)
        fb, buf = DATA + 0x1000, DATA + 0x1100
        source = f"""
            sub sp, sp, #8
            ldr r7, ={buf}
            mov r8, #40
            mov r9, #0xa5
        fill: subs r8, r8, #1
            strb r9, [r7, r8]
            bne fill
            mov r0, r7
            ldr r1, ={DATA + 0x20}
            mov r2, #1
            mov r3, #5
            ldr r12, ={DATA + 0x50}
            str r12, [sp]
            {call(2)}
            ldr r6, ={fb}
            str r0, [r6], #4
            mov r8, #20
        copy: ldrh r0, [r7], #2
            str r0, [r6], #4
            subs r8, r8, #1
            bne copy
            ldr r0, ={DATA}
            mov r1, #1
            {call(0)}
        wait: {call(1)}
            b wait
        """
        binary = image(self.root, source, [DISPLAY, VBLANK, uniform])
        values = [1.0, -2.5, 3.25, 256.75, 0.5]
        struct.pack_into('<5f', binary, 0x2050, *values)
        for kind, encoding in ((0, 'f'), (1, 'e'), (3, 'I'), (4, 'i'), (5, 'H'), (6, 'h'), (7, 'B'), (8, 'b')):
            # Three components per vector, two vectors, starting at the second component.
            struct.pack_into('<i4BII', binary, 0x2020, 0, kind << 4 | 1, 3, 0, 0, 2, 1)
            self.game.write_bytes(binary)
            size = struct.calcsize('<' + encoding)
            alignment = 8 if kind < 2 else 4
            stride = (3 * size + alignment - 1) & -alignment
            expected = bytearray([0xa5] * 40)
            for component, value in enumerate(values, 1):
                if kind >= 3:
                    signed = encoding.islower()
                    lower = -(1 << (size * 8 - 1)) if signed else 0
                    upper = (1 << (size * 8 - int(signed))) - 1
                    value = min(upper, max(lower, int(value)))
                index = 4 + component // 3 * stride + component % 3 * size
                struct.pack_into('<' + encoding, expected, index, value)
            for bulk in ('on', 'off'):
                with self.subTest(kind=kind, bulk=bulk), patch.dict(os.environ, TEXEL_VITA_BULK_MEMORY=bulk):
                    ok, frame = self.step(self.open())
                    self.assertTrue(ok, self.error.value)
                    self.assertEqual(frame.pixels[0], 0)
                    self.assertEqual(list(frame.pixels[1:21]), [rgb(value) for value, in struct.iter_unpack('<H', expected)])

    def test_gxm_transfers_and_notification(self):
        nids = [0xB0F1E4EC, 0xC61E34FC, 0x8BDE825A, 0x69DDFF5E, 0x62312BF8, 0x828C68E8]
        imports = [DISPLAY, VBLANK] + [('SceGxm', 0xC7D89964, nid) for nid in nids]
        base, fb, note = DATA + 256, DATA + 4096, DATA + 320

        def invoke(index, args):
            asm = ''
            for n, value in enumerate(args):
                dest = f'r{n}' if n < 4 else 'r12'
                asm += f'ldr {dest}, ={value:#x}\n'
                if n >= 4:
                    asm += f'str r12, [sp, #{(n-4)*4}]\n'
            return asm + call(index)

        src = f'sub sp,sp,#64\nldr r8, ={fb:#x}\nldr r9, ={note:#x}\n'
        src += invoke(2, [base]) + invoke(3, [fb, 4096, 3]) + call(4)
        src += 'str r0,[r9]\nldr r1,=0x12345678\nstr r1,[r9,#4]\n'
        color = 0xff543210
        src += invoke(5, [color, 0x60000, fb, 1, 0, 3, 2, 64, 0, 0, note])
        src += 'str r0,[r8,#40]\nldr r3,[r9]\nldr r3,[r3]\nstr r3,[r8,#44]\n'
        # Move both rows down and right. Row 1 overlaps the source rectangle.
        copy = [3, 2, 0, 0, 0, 0x60000, 0, fb, 1, 0, 64, 0x60000, 0, fb, 2, 1, 64, 0, 0, 0]
        src += invoke(6, copy) + 'str r0,[r8,#48]\n' + invoke(7, [fb])
        src += invoke(5, [0, 0x60000, fb, 1, 0, 3, 2, 64, 0, 0, 0]) + 'str r0,[r8,#52]\n'
        src += invoke(0, [DATA, 1]) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, src, imports))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:5], [0, rgb(color), rgb(color), rgb(color), 0])
        self.assertEqual(frame.pixels[10:14], [0, rgb(0x12345678), 0, rgb(0x805b0004)])
        self.assertEqual(frame.pixels[16:22], [0, rgb(color), rgb(color), rgb(color), rgb(color), 0])
        self.assertEqual(frame.pixels[32:38], [0, 0, rgb(color), rgb(color), rgb(color), 0])

    def test_game_owned_mspace_alignment_realloc_and_reuse(self):
        nids = [0xCEF7C575, 0x52F780DD, 0xE080B96E, 0x4633134A, 0x3CDFD2A3, 0xF355F381, 0x30470BBA]
        imports = [DISPLAY, VBLANK] + [('SceLibc', 0x1004, nid) for nid in nids]
        src = f'ldr r8, ={DATA+4096:#x}\nldr r0, ={DATA+0x3000:#x}\nmov r1,#4096\n' + call(2)
        src += 'mov r4,r0\nmov r0,r4\nmov r1,#256\nmov r2,#16\n' + call(3)
        src += 'mov r5,r0\nsub r1,r5,r4\nstr r1,[r8]\nldr r1,=0xaabbccdd\nstr r1,[r5]\n'
        src += 'mov r0,r4\nmov r1,#1024\n' + call(4) + 'mov r6,r0\n'
        src += 'mov r0,r4\nmov r1,r5\nmov r2,#1024\n' + call(5) + 'mov r5,r0\nldr r1,[r5]\nstr r1,[r8,#4]\n'
        src += 'mov r0,r4\n' + call(7) + 'str r0,[r8,#8]\nmov r0,r4\nmov r1,r5\n' + call(6)
        src += 'mov r0,r4\nmov r1,r6\n' + call(6) + 'mov r0,r4\n' + call(7) + 'str r0,[r8,#12]\n'
        src += 'mov r0,r4\nmov r1,#256\nmov r2,#8\n' + call(8) + 'ldr r1,[r0,#240]\nstr r1,[r8,#16]\n'
        src += 'mov r0,r4\nldr r1,=0x80000000\nmov r2,#2\n' + call(8) + 'str r0,[r8,#20]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, src, imports))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:6], [rgb(x) for x in (256, 0xaabbccdd, 0, 1, 0, 0)])

    def test_thread_arguments_join_and_independent_tls(self):
        services = [('SceLibKernel', 0x1003, nid) for nid in (0xC5C11EE7, 0xF08DE149, 0xDDB395A9, 0x1BBDE3D9)]
        src = f'ldr r8, ={DATA + 4096:#x}\nldr r6, ={DATA + 64:#x}\nmrc p15, 0, r5, c13, c0, 3\n'
        src += 'ldr r0, [r5]\nstr r0, [r8]\nldr r0, [r5, #4]\nstr r0, [r8,#4]\nmov r0,#19\nstr r0,[r5]\n'
        src += f'ldr r0, ={DATA + 128:#x}\nadr r1, worker\nmov r2,#160\nmov r3,#8192\n' + call(2)
        src += 'mov r4,r0\nmov r0,#42\nstr r0,[r6]\nmov r0,r4\nmov r1,#4\nmov r2,r6\n' + call(3)
        src += 'mov r0,r4\nadd r1,r8,#16\nmov r2,#0\n' + call(4)
        src += 'str r0,[r8,#20]\nldr r0,[r5]\nstr r0,[r8,#24]\nldr r0,[r6]\nstr r0,[r8,#28]\nmov r0,r4\n' + call(5)
        src += 'str r0,[r8,#32]\nmov r0,r4\n' + call(5) + 'str r0,[r8,#36]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        src += f'worker: ldr r8, ={DATA + 4096:#x}\nstr r0,[r8,#8]\nmrc p15,0,r3,c13,c0,3\n'
        src += 'ldr r2,[r3]\nstr r2,[r8,#12]\nmov r2,#90\nstr r2,[r3]\nldr r0,[r1]\nstr r2,[r1]\nbx lr\n'
        self.game.write_bytes(image(self.root, src, [DISPLAY, VBLANK] + services, tls=True))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:10], [rgb(x) for x in (0x12345678, 0, 4, 0x12345678, 42, 0, 19, 42, 0, 0x80028021)])

    def test_kernel_condition_restores_recursive_mutex_ownership(self):
        services = [
            ('SceLibKernel', 0x1003, 0xED53334A), ('SceLibKernel', 0x1003, 0x50572FDA),
            ('SceLibKernel', 0x1003, 0xC5C11EE7), ('SceLibKernel', 0x1003, 0xF08DE149),
            ('SceLibKernel', 0x1003, 0xC88D44AD), ('SceLibKernel', 0x1003, 0x1D8D7945),
            ('SceThreadmgr', 0x1005, 0x6ED2E2DC), ('SceThreadmgr', 0x1005, 0x1A372EC8),
            ('SceThreadmgr', 0x1005, 0xCB78710D),
        ]
        # The parent holds two recursion levels. The worker can only signal after acquiring the same mutex.
        src = f'ldr r8, ={DATA+4096:#x}\nldr r6, ={DATA+256:#x}\n'
        src += 'mov r0,r6\nmov r1,#2\nmov r2,#2\nmov r3,#0\n' + call(2) + 'str r0,[r6]\n'
        src += 'mov r2,r0\nmov r0,#0\nmov r1,#0\nmov r3,#0\n' + call(3) + 'str r0,[r6,#4]\n'
        src += 'mov r0,#0\nadr r1,worker\nmov r2,#160\nmov r3,#8192\n'
        src += 'add r0,r6,#16\n' + call(4) + 'mov r1,#0\nmov r2,#0\n' + call(5)
        src += 'ldr r0,[r6,#4]\nmov r1,#0\n' + call(6) + 'str r0,[r8,#4]\n'
        src += 'ldr r0,[r6]\nmov r1,#2\n' + call(9) + 'str r0,[r8,#8]\n'
        src += 'ldr r0,[r6]\nmov r1,#1\n' + call(9) + 'str r0,[r8,#12]\n'
        src += 'ldr r0,[r6]\n' + call(10) + 'ldr r0,[r6]\nmov r1,#1\n' + call(9) + 'str r0,[r8,#16]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        src += f'worker: mov r10,lr\nldr r6, ={DATA+256:#x}\nldr r8, ={DATA+4096:#x}\n'
        src += 'ldr r0,[r6]\nmov r1,#1\nmov r2,#0\n' + call(7)
        src += 'mov r3,#35\nstr r3,[r8]\nldr r0,[r6,#4]\n' + call(8)
        src += 'ldr r0,[r6]\nmov r1,#1\n' + call(9) + 'mov r0,#0\nbx r10\n'
        self.game.write_bytes(image(self.root, src, [DISPLAY, VBLANK] + services))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:5], [rgb(x) for x in (35, 0, 0, 0x80028146, 0x80028141)])

    def test_condition_signal_and_timeout_reacquire_mutex(self):
        nids = (0xDA6EC8EF, 0x48C7EAE6, 0xC5C11EE7, 0xF08DE149, 0xE1878282, 0x46E7BE7B, 0x3AC63B9A, 0x120AFC8C)
        services = [('SceLibKernel', 0x1003, nid) for nid in nids]
        src = f'ldr r4, ={DATA + 256:#x}\nldr r5, ={DATA + 320:#x}\nldr r6, ={DATA + 128:#x}\nldr r8, ={DATA + 4096:#x}\n'
        src += 'mov r0,r4\nmov r1,r6\nmov r2,#0\nmov r3,#1\n' + call(2)
        src += 'mov r0,r5\nmov r1,r6\nmov r2,#0\nmov r3,r4\n' + call(3)
        src += 'mov r0,r6\nadr r1,worker\nmov r2,#160\nmov r3,#8192\n' + call(4)
        src += 'mov r1,#0\nmov r2,#0\n' + call(5) + 'mov r0,r5\nmov r1,#0\n' + call(6)
        src += 'str r0,[r8,#4]\nmov r0,#1\nstr r0,[r5,#32]\nmov r0,r5\nadd r1,r5,#32\n' + call(6)
        src += 'str r0,[r8,#8]\nldr r0,[r5,#32]\nstr r0,[r8,#12]\nmov r0,r4\nmov r1,#1\n' + call(9)
        src += 'str r0,[r8,#16]\nmov r0,r4\nmov r1,#1\n' + call(9) + 'str r0,[r8,#20]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        src += f'worker: mov r10,lr\nldr r4, ={DATA + 256:#x}\nldr r5, ={DATA + 320:#x}\nldr r8, ={DATA + 4096:#x}\n'
        src += 'mov r0,r4\nmov r1,#1\nmov r2,#0\n' + call(7) + 'mov r3,#35\nstr r3,[r8]\nmov r0,r5\n' + call(8)
        src += 'mov r0,r4\nmov r1,#1\n' + call(9) + 'mov r0,#0\nbx r10\n'
        self.game.write_bytes(image(self.root, src, [DISPLAY, VBLANK] + services))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:6], [rgb(x) for x in (35, 0, 0x80028005, 0, 0, 0x80028186)])

    def test_static_initialization_guard(self):
        services = [('SceLibstdcxx', 0x1004, n) for n in (0xD0310E31, 0x4ED1056F, 0xD18E461D)]
        src = f'ldr r4, ={DATA + 320:#x}\nldr r8, ={DATA + 4096:#x}\n'
        for offset, service in enumerate((2, 4, 2, 3, 2)):
            src += 'mov r0,r4\n' + call(service) + f'str r0,[r8,#{offset*4}]\n'
        src += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, src, [DISPLAY, VBLANK] + services))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:5], [rgb(x) for x in (1, 0, 1, 0, 0)])

    def test_main_memory_and_video_memory_have_independent_capacity(self):
        allocate = ('SceSysmem', 0x1012, 0xB9D5EBDE)
        release = ('SceSysmem', 0x1012, 0xA91E15EE)
        source = f'ldr r8, ={DATA + 4096:#x}\n'
        for i, (kind, mib) in enumerate(((0x0c20d060, 180), (0x09408060, 96), (0x09408060, 40), (0x09408060, 96))):
            if i == 3:
                source += 'mov r0,r4\n' + call(3)
            source += f'ldr r0, ={DATA + 128:#x}\nldr r1, ={kind:#x}\nldr r2, ={mib << 20:#x}\nmov r3,#0\n' + call(2)
            if i == 1:
                source += 'mov r4,r0\n'
            source += f'lsr r0,r0,#31\nstr r0,[r8,#{i * 4}]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, allocate, release]))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:4], [rgb(x) for x in (0, 0, 1, 0)])

    def test_app_param_reports_the_current_players_sku(self):
        sku = ('SceAppUtil', 0x1007, 0xCD7FD67A)
        source = f'ldr r8, ={DATA + 4096:#x}\nmov r0,#0\nmov r1,r8\n' + call(2)
        source += 'str r0,[r8,#4]\nmov r0,#1\nmov r1,r8\n' + call(2) + 'str r0,[r8,#8]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, sku]))
        for flag in (0x123456, 0):
            player = self.open()
            if flag:
                lib.vita_player_set_sku_flag(player, flag)
            ok, frame = self.step(player)
            self.assertTrue(ok, self.error.value)
            self.assertEqual(frame.pixels[:3], [rgb(x) for x in (flag, 0, 0x80100600)])

    def test_system_language_follows_texels_choice(self):
        app = [('SceAppUtil', 0x1007, n) for n in (0xDAFFE671, 0x5DFB9CA0)]
        init, boot = DATA + 0x300, DATA + 0x400
        source = f'ldr r8, ={DATA + 4096:#x}\nldr r0, ={init:#x}\nldr r1, ={boot:#x}\n' + call(2)
        source += 'mov r0,#1\nmov r1,r8\n' + call(3) + 'str r0,[r8,#4]\n'
        source += 'mov r0,#2\nadd r1,r8,#8\n' + call(3)
        source += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK] + app))
        # Spanish (3) and British English (18) as chosen; unset or invalid values keep US English (1).
        for value, expected in (('3', 3), ('18', 18), (None, 1), ('20', 1), ('es', 1)):
            environment = {} if value is None else {'TEXEL_VITA_LANGUAGE': value}
            with self.subTest(value=value), patch.dict(os.environ, environment):
                if value is None:
                    os.environ.pop('TEXEL_VITA_LANGUAGE', None)
                ok, frame = self.step(self.open())
                self.assertTrue(ok, self.error.value)
                # The language, the call's result, then the confirm button (Cross).
                self.assertEqual(frame.pixels[:3], [rgb(x) for x in (expected, 0, 1)])

    def test_process_heap_shares_ram_with_later_kernel_allocations(self):
        allocate = ('SceSysmem', 0x1012, 0xB9D5EBDE)
        malloc = ('SceLibc', 0x1006, 0x775A0CB2)
        free = ('SceLibc', 0x1006, 0x5B9BB802)
        def kernel(mib, offset):
            return (f'ldr r0, ={DATA + 128:#x}\nldr r1, =0x0c20d060\nldr r2, ={mib << 20:#x}\nmov r3,#0\n'
                    + call(2) + f'lsr r0,r0,#31\nstr r0,[r8,#{offset}]\n')
        source = f'ldr r8, ={DATA+4096:#x}\n' + kernel(180, 0)
        source += 'mov r0,#16\n' + call(3) + 'str r0,[r8,#4]\n' + kernel(32, 8)
        source += 'ldr r0, =0x4000000\n' + call(3) + 'str r0,[r8,#12]\n'
        source += 'ldr r0, =0xc00000\n' + call(3) + 'str r0,[r8,#16]\n' + call(4)
        source += kernel(38, 20)
        source += f'ldr r0, ={DATA:#x}\nmov r1,#1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK, allocate, malloc, free]))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:6], [rgb(x) for x in (0, 0x20000000, 0, 0, 0x20000010, 0)])

    def test_heap_realloc_preserves_data_and_rejects_oversize(self):
        alloc = [('SceLibc', 0x1006, nid) for nid in (0x775A0CB2, 0x006B54BA, 0x5B9BB802, 0x54A54EB1)]
        source = 'mov r0, #16\n' + call(2) + 'mov r4, r0\nldr r1, =0x98765432\nstr r1, [r4]\n'
        source += 'mov r0, #16\n' + call(2) + 'mov r5, r0\nmov r0, r4\nmov r1, #64\n' + call(3)
        source += f'mov r6, r0\nldr r7, ={DATA + 4096:#x}\nldr r1, [r6]\nstr r1, [r7]\n' + call(5)
        source += 'str r0, [r7, #4]\nmov r0, r5\n' + call(4) + 'mov r0, r6\n' + call(4)
        source += 'mvn r0, #0\n' + call(2) + 'str r0, [r7, #8]\nmov r0, #80\n' + call(2)
        source += 'sub r0, r0, r4\nstr r0, [r7, #12]\n'
        source += f'ldr r0, ={DATA:#x}\nmov r1, #1\n' + call(0) + 'loop: ' + call(1) + 'b loop\n'
        self.game.write_bytes(image(self.root, source, [DISPLAY, VBLANK] + alloc))
        ok, frame = self.step(self.open())
        self.assertTrue(ok, self.error.value)
        self.assertEqual(frame.pixels[:4], [rgb(0x98765432), rgb(64), 0, 0])


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--touch-vpk':
        touch_vpk(sys.argv[2])
        sys.exit(0)
    if len(sys.argv) == 3 and sys.argv[1] == '--benchmark-vpk':
        benchmark_vpk(sys.argv[2])
        sys.exit(0)
    lib = C.CDLL(sys.argv.pop(1))
    lib.vita_player_open.argtypes = [C.c_char_p, C.c_char_p, C.c_char_p, C.c_size_t]
    lib.vita_player_open.restype = C.c_void_p
    lib.vita_player_set_save_root.argtypes = [C.c_void_p, C.c_char_p]
    lib.vita_player_set_sku_flag.argtypes = [C.c_void_p, C.c_uint32]
    lib.vita_player_step.argtypes = [C.c_void_p, Pad, C.POINTER(Frame), C.c_char_p, C.c_size_t]
    lib.vita_player_close.argtypes = [C.c_void_p]
    lib.vita_player_panel_touch.argtypes = [C.c_void_p, C.c_uint, C.c_int16, C.c_int16, C.c_int]
    lib.vita_player_touch.argtypes = [C.c_void_p, C.c_int16, C.c_int16, C.c_int]
    lib.vita_player_audio.argtypes = [C.c_void_p, C.POINTER(C.POINTER(C.c_int16))]
    lib.vita_player_audio.restype = C.c_size_t
    unittest.main()

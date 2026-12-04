# Switch interpreter

Texel loads user-imported NSP, XCI and NRO files through a NativeAOT build of the pinned MeloNX core. AArch64 guest code runs in Texel's own pre-decoded threaded interpreter (`a64/`): no generated code, a decoded-block cache shared by all guest threads of a process, software TLBs and native NEON/FP handlers. An instruction it doesn't implement runs one step in Unicorn's TCI interpreter. AArch32 guests always use Unicorn, and `TEXEL_SWITCH_INTERP=classic` sends AArch64 there too. Each guest CPU shares the kernel's physical memory and uses host atomics when guest threads contend. The GPU uses the MoltenVK framework already embedded by Texel.

On an Apple Silicon Mac, install Xcode, CMake, pkg-config and the .NET 10 SDK with the mobile-librarybuilder workload. Set `DOTNET` to the SDK executable if it is outside your path. Run `Tools/build_core_switch.sh` from the project root to rebuild the device and simulator slices in `Cores/TexelSwitch.xcframework`. It also runs `export-ffmpeg.sh`, which packages MeloNX's pinned iOS FFmpeg libraries (LGPL-3.0) as `Cores/libavutil`, `libavcodec` and `libswresample.xcframework`. The core loads them to decode game videos.

`prepare-melonx.sh` applies `Tools/patches/melonx/` as one series: it finds how many patches the checkout already contains and applies the rest, so it can be re-run at any time.

The iOS player represents the Switch's 4 GiB of RAM with a Mach memory object. The CPU, GPU and kernel access its pages through read/write views of 4 MiB apiece (MeloNX patch 0005). Larger contiguous requests can use overlapping views of the same pages. Each interpreter thread registers the physical windows it touches. The CPU memory manager allocates its page-table leaves and page-tracking bitmap blocks on demand. On Apple Silicon the host check exercises cross-window reads, overlapping copies, kernel address translation and concurrent guest atomics.

To check supervisor calls, shared memory and concurrent atomic operations on the Mac, run the following from the project root.

```sh
Tools/switch-core/prepare-melonx.sh
Tools/switch-core/build-cpu.sh host
"${DOTNET:-dotnet}" restore Vendor/MeloNX/src/Texel.InterpreterCheck --configfile "$PWD/Vendor/build-switch/NuGet.Config"
DYLD_LIBRARY_PATH="$PWD/Vendor/build-switch/host" "${DOTNET:-dotnet}" run --project Vendor/MeloNX/src/Texel.InterpreterCheck -c Release --no-restore
```

To compare the AArch64 interpreter with Unicorn instruction by instruction (and check the shared cache flush, the links between blocks, every specialised handler and every fused pair, each family of Advanced SIMD integer instructions with FPSR.QC, and that a guest memory change drops exactly the cached translations of its pages):

```sh
clang -O2 -Wall -Wextra Tools/switch-interp-test/test_a64.c Vendor/build-switch/host/libtexel_switch_cpu.dylib \
    -Wl,-rpath,"$PWD/Vendor/build-switch/host" -lm -lpthread -o /tmp/test_a64 && /tmp/test_a64
```

`test_a64`'s Phase X draws every encoding of the Advanced SIMD copy, shift, permute, table, three-same, by-element and LD1..LD4/ST1..ST4 groups; extend it when a handler in those groups changes. If `test_a64` aborts inside Unicorn with a `tci.c` "TODO", the host build folder was configured against another checkout's Unicorn: delete `Vendor/build-switch/host` and rebuild (`grep CMAKE_HOME_DIRECTORY` in its `CMakeCache.txt` shows the source it uses).

Three more host checks run several guest CPUs on real threads (build them the same way; each file's header has the command): `Tools/switch-interp-test/test_mt.c` (exclusive monitor, interrupts and memory-map changes), `Tools/switch-interp-test/test_reset.c` (every thread walks the same code blocks while the shared block cache is reset over and over, as it is whenever a game maps or unmaps memory) and `Tools/switch-interp-test/test_remap.c` (one thread moves a guest page between two host pages, or tags it for tracking, while the others read and write it through their cached translations: no read or write may use the old translation after the block in which the change was seen). Run all three after any change to the interpreter.

To find a guest fault, build the interpreter with `A64_CFLAGS=-DA64_DIAG` in front of `Tools/build_core_switch.sh` or `Tools/switch-core/build-cpu.sh`. The fault report (`Library/Application Support/Switch/Logs/a64-fault.txt` in the app's data) then lists the thread's last 1,024 events (blocks entered, supervisor calls, Unicorn fallbacks, interrupts) with the guest code around them, and the engine writes a line there whenever a block is entered for a PC it wasn't decoded for, a block record is written twice in one cache epoch, another host thread touches a running thread's registers, or the zero register is written. It is slower; don't ship it.

**Player name.** Texel sets `TEXEL_SWITCH_PLAYER_NAME` (Settings › Player name) before every game start, and the engine writes it into its open profile (patch 0024). A new profile is called "Player". The profile's user id never changes, so saves still match.

**Controller type.** `TEXEL_SWITCH_CONTROLLER` is the game's "Switch controller" setting in Texel: `pro`, `handheld` (the console held in the hands, as a Switch Lite) or `pair` (two Joy-Con as one controller). Unset is Automatic: one Pro Controller, and a game whose supported styles hold neither that nor a Joy-Con pair but do hold Handheld (Pokémon: Let's Go, Pikachu! and Eevee!) is played handheld, with Texel's pad moved to the Handheld slot (patch 0025). An explicit choice is never overridden. `TEXEL_SWITCH_STYLE_MASK=0x1A` makes any game refuse the Pro Controller for a test (bits: Pro 1, Handheld 2, Joy-Con pair 4, left 8, right 0x10). A value set when the app is launched stands in for Automatic.

**Scheduler wait.** `TEXEL_SWITCH_SCHED_SPIN=<n>` (patch 0023) sets how many times a waiting guest thread spins before it blocks. The default is .NET's 10. Lower counts save CPU time (the spin was 8 to 11% of the app's samples in 3D games on the 18 Pro) but have not been shown to keep the frame rate; see "Switch interpreter" in `PERFORMANCE_REPORT_1.0.2.md` before changing the default.

**Per-game display timing.** For TMNT: Shredder's Revenge (0100FE701475A000) the emulated display queue takes its wait for the display when a frame is queued (inside the game's Present) instead of at the game's next request for a window texture (MeloNX patch 0022, `BufferQueueCore.PresentWaitsForDisplay`). The game uses its graphics device from two threads with only timing to keep them apart; with the wait at the request, its loading thread set a render target while the main thread was still waiting, and the main thread's next Present threw "Cannot call Present when a render target is active", which ends the game. `TEXEL_SWITCH_PRESENT_WAITS=1` turns this on for every game, `=0` off for every game (to reproduce the stop).

## Profiling the AArch64 interpreter

`A64_PROFILE=1 Tools/build_core_switch.sh iphonesimulator` (or `A64_PROFILE=1 Tools/switch-core/build-cpu.sh host`) builds a profiling interpreter into `Vendor/build-switch/<target>-profile`. It is never copied into `Cores/` and must not ship: it counts every decoded instruction record. A normal build contains none of this code. Put the profiling `TexelSwitch` binary into a simulator build of the app (replace `Texel.app/Frameworks/TexelSwitch.framework/TexelSwitch`, re-sign the framework and the app with `codesign --force --sign -`) and launch with these environment variables (through `simctl launch`, prefix each with `SIMCTL_CHILD_`):

- `TEXEL_A64_PROFILE=<file>`: every 5 s, writes how often each handler ran, each adjacent pair and triple of handlers inside a block, how long blocks are, how they end and how often each conditional branch is taken. Handlers appear as offsets into the engine; `nm` on `Vendor/build-switch/<target>-profile/runtime/Texel.Switch.dylib.dSYM` gives their names.
- `TEXEL_A64_RECORD=<file>`: appends sampled slices of real execution (the registers at the start of an `nx_cpu_run` call and every guest page it touched). `TEXEL_A64_RECORD_EVERY`, `_AFTER`, `_UNTIL` and `_MAX` choose which. The file contains the game's code and data: keep it out of the repository.

`Tools/switch-interp-test/bench_a64.c` loads any number of interpreter builds side by side (`--lib A.dylib --lib B.dylib`), alternates timed passes between them and reports each one's minimum (`--instances 6` also tries several placements of each build's tables in memory, which matters for the built-in loops). Without more arguments it runs the two loops of `test_a64`. With `--replay <slices>` it runs recorded slices: first each slice for exactly the number of instructions it ran in the game (or to its first SVC or fault) on every build, comparing registers and memory between builds and with Unicorn (`--oracle`), then timed. A build runs whole blocks and single-steps only the last instructions; a build from before `nx_cpu_run_for` single-steps everything, which makes an old interpreter a second reference. `--step N` finds the first instruction of slice N after which a build and Unicorn differ.

How the interpreter runs code (see the comments in `a64/a64_exec.c` and `a64_decode.c`): a block runs until an unconditional branch, an SVC, 64 instructions or the end of its page, straight through conditional branches that aren't taken and forward `B`s inside the page. A jump with a fixed target follows a link stored in its record; `RET`, `BR` and `BLR` use a 16,384-entry table per thread. Every jump between blocks checks the instruction budget and one shared attention counter, which `nx_cpu_request_interrupt` and `nx_cpu_memory_changed` bump. Handlers make no ordinary call on their fast path (a TLB miss tail-calls a slow function), common instruction shapes have their own handlers, and 50 frequent pairs of instructions share one handler (`A64_FUSED_PAIRS` in `a64_internal.h`).

```sh
clang -O2 -Wall -Wextra Tools/switch-interp-test/bench_a64.c -o /tmp/bench_a64
/tmp/bench_a64 --lib old/libtexel_switch_cpu.dylib --lib Vendor/build-switch/host/libtexel_switch_cpu.dylib --replay slices.bin --oracle
```

For device measurements, launch arguments on the app: `-switchStats` logs guest presentations per second every 5 s. In builds with `DEBUG` set, `-switchScript "40:a:0.2,48:right:3"` holds buttons at times after the first guest frame and `-switchShots` saves the displayed picture every 5 s to the app's `tmp/switch-shots`. With `texel://game/<library id>` and `-autoPlay`, a game starts without touching the screen. `Tools/switch-device-test/phone-run.sh` wraps these for the iPhone 18 Pro: it starts a game muted several times, holds `build/PHONE_IN_USE`, and prints one verdict line per start (`tmnt-phone.sh` is the TMNT check for patch 0022; `install-phone.sh` installs an app after checking its engine UUID).

A standalone NRO can run without console keys. For encrypted games the player can choose their own prod.keys in Texel. Keys are stored in the app's Application Support directory and excluded from backup. Console firmware, keys and games are never build inputs.

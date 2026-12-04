# Pending MeloNX patches: RewindBox ports (1 Dec 2026, paused)

`prepare-melonx.sh` applies only `Tools/patches/melonx/*.patch`, so nothing in this folder is built. The committed
`Cores/TexelSwitch.xcframework` (device UUID `C10044D8-6BC7-382B-A16D-92E084FE153E`) is the known-good core, built from
0001–0010. The worktree's `Vendor/MeloNX` (an APFS clone of the main checkout) has been reverted to 0001–0010; it still
carries the main checkout's unrelated edits in `src/Ryujinx/Headless/` (no patch touches them).

Source: RewindBox, github.com/TarbleFR/RewindBox (GPL-3.0). Its changes are Python scripts that rewrite C#. Each patch
below rewrites one as an ordinary edit, credited in the patch header. Every patch applies in order after 0010.

| Patch | What it does | RewindBox source | Revert switch |
|---|---|---|---|
| 0011 session stats | Diagnostics only. `TEXEL_SWITCH_STATS=1` logs a line every 5 s: presentations/s, render-thread ms per frame, first-chance exceptions, read copies, GC (blocking gen2s included), heap, footprint. Also `TEXEL_SWITCH_VOLUME=0` mutes tests and `TEXEL_SWITCH_FRAME_IMAGES=0/1` forces the presentation path. | — | off by default |
| 0012 descriptor scratch | Sizes DescriptorSetUpdater's template scratch arrays by binding number, so fragment textures and buffer textures/images stop throwing IndexOutOfRangeException and rewriting the set one descriptor at a time. | `adapt_host_qos_pipeline_budget.py` (Core 631) + `adapt_descriptor_scratch_all_titles.py` | `TEXEL_SWITCH_DESCRIPTOR_SCRATCH=stage` |
| 0013 present render pass | Draws the picture into the drawable with BlitColor instead of the PresentCopy compute write (MoltenVK residency sets). **Do not adopt; see below.** | `adapt_present_drawable_residency.py` | `TEXEL_SWITCH_PRESENT=compute` |
| 0014 texture pool addresses | Rejects texture descriptors whose GPU address is outside the address space before GetInfo logs "Invalid texture format". | `adapt_texture_pool.py` | none |
| 0015 fragmented reads | GPU reads of non-contiguous guest ranges use pooled buffers or the caller's span instead of `new byte[]`. Covers buffer uploads, buffer copies, page reads, multi-range reads, GPFIFO prefetch and DMA. | `adapt_fragmented_reads.py` | `TEXEL_SWITCH_READS=copy` |

Not ported: `adapt_bgc_keepalive.py`. No blocking gen2 was seen in any run. A draft is in `gc-keepalive-draft.cs.txt`:
untested and not in any patch.

## Measurements (iPhone Duo, app.texel.emulator Release+DEBUG, muted)

All runs used one build with 0011–0015. "Old paths" means the three revert switches together. That reproduces 0001–0010
except 0014, which has no switch.

- **Shovel Knight v3.00**, title → profile → intro → first forest (script `-switchScript` in the scratchpad `sk3.script`, ~145 s):
  - All patches: 59.80 fps median, 0 exceptions, render thread 0.60 ms process per frame, 0 read copies, 0 blocking gen2,
    heap 107 MiB, footprint 1.32 GB.
  - Old paths: 59.93 fps median, **84,641 IndexOutOfRangeException** (~3,600 per 5 s), 0.64 ms process per frame, otherwise
    the same.
  - 0012 removes the exceptions; there is no fps change in this 60 fps game.
- **Hollow Knight v1.5.12620**, new game → opening film → King's Pass, all patches, 200 s: King's Pass reached and the
  picture looks right. The run had 0 exceptions, 0 read copies and 0 blocking gen2s. **The heap was 412 MiB** (limit
  512), with 3 background gen2s and a 2.30 GB footprint. There is no old-paths run for Hollow Knight yet.
- 0015 never triggered: 0 copies and 0 pooled reads in both games. Its benefit is unproven on these titles.

## Graphical issues

- **Frame-image presentation (the default for both games):** gameplay with all patches matches the old paths frame by
  frame (`screenshots/sk-gameplay-all-patches-top-vs-old-paths-bottom.png`, `sk-gameplay-all-patches.png`,
  `hk-kings-pass-all-patches.png`).
- **Metal presentation, forced with `TEXEL_SWITCH_FRAME_IMAGES=0`** (`screenshots/sk-metal-present-0013-renderpass-top-vs-compute-bottom.png`):
  - With 0013 (BlitColor), twice out of two runs: corrupt name-entry screen, then `VK_TIMEOUT` GPU timeouts and
    `VK_ERROR_DEVICE_LOST` about 25 s in, and the game ends with an error.
  - With the old compute write: the screen shows black and stale frames, for example the title art over the name entry.
    This is the residency bug RewindBox describes, and the reason 0007 and the frame images exist.
  - These forced runs are most likely what Hernan saw as "graphical issues".
  - 0013 hangs the GPU on any title that presents through Metal, so drop it.

## Unknown

- Hollow Knight old-paths comparison.
- Whether 0012 and 0014 change anything in Hollow Knight.
- Why BlitColor into the drawable hangs on MoltenVK 1.4.1.
- Whether any title triggers 0015 or blocking gen2s. Hollow Knight's 412 MiB heap makes it the candidate for the GC
  keep-alive.

## Rebuild with a subset

```sh
cd build/worktrees/paywall-1.0.1
cp Tools/patches/melonx/pending/0011-*.patch Tools/patches/melonx/pending/0012-*.patch Tools/patches/melonx/   # pick the subset, keep numbering order
Tools/build_core_switch.sh iphoneos   # device slice only; then:
rsync -a --delete Vendor/build-switch/iphoneos/TexelSwitch.framework/ Cores/TexelSwitch.xcframework/ios-arm64/TexelSwitch.framework/
xcodebuild -project Texel.xcodeproj -scheme Texel -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build-agent-switch -allowProvisioningUpdates SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DEBUG' build
```

To remove a subset again, run `git -C Vendor/MeloNX apply -R <patch>` newest first. A patch that skips a number still
applies, because 0011–0015 touch different lines. Patch 0015 also edits `SessionStats.cs`, so it needs 0011.

## Next step

1. Run the Hollow Knight King's Pass route twice, once with the old-paths switches and once without. Compare screenshots.
2. If they match, adopt 0011, 0012 and 0014, plus 0015 only if a title shows copies.
3. Leave 0013 out.

## 0016 disk shader cache (1 Dec 2026, evening): crashes, not adopted

`0016-texel-switch-disk-shader-cache.patch` turns `GraphicsConfig.EnableShaderCache` back on (0002 turned it off;
`TEXEL_SWITCH_SHADER_CACHE=off` reverts). On the iPhone Air it crashed Hollow Knight in 2 of 2 runs (guest exception
at boot; a guest `Break` after the opening film), while an engine rebuilt the same day from 0001–0010 alone ran the same
route without a crash (King's Pass 26–32 presentations/s, thermal "serious"). So today's toolchain reproduces a working
engine, and the cache is what breaks. The other pending patches (0011–0015) also crashed on the Air: retest them
without 0016 before adopting. Renumber whatever is adopted after 0010.

## Air experiments, 1 Dec 2026 evening (none adopted)

Instruments on the iPhone Air in King's Pass (`hk.script` route, last 65 s): the game's `<FMOD audio out thread>`
used 31% of all samples (about one whole core, real mixing: vector loads and float multiply-adds), `<MainThread>` 31%
and `<UnityGfxDeviceWorker>` 19%. The Air has two performance cores; FMOD and MainThread each held one, MainThread spent
22% and the render thread 70% of their time on efficiency cores. The top handlers were `a64_op_ldr64_uimm` (9-11%) and
`a64_op_b_cond` (5-10%); no single hotspot. The iOS backend already reports stereo only, so FMOD isn't mixing 5.1.

- `0017-texel-switch-30hz-display.patch` (`TEXEL_SWITCH_FPS=30`, VSyncMode.Custom 30): King's Pass 26-30 (ending at
  a steady 30) against 26-32 at 60 Hz, the opening film fell to 15 presentations/s, thermal still "serious". Each
  frame costs about the same, so a 30 cap gains little. Not adopted.
- `0018-texel-switch-thread-qos.patch` (`TEXEL_SWITCH_QOS=audio-low`: FMOD utility QoS, MainThread and GfxDeviceWorker
  user-interactive): first pair on 29.2 / off 27.3, reversed pair off 27.0 / on 26.8 over matched windows, and the
  film ran slower with it on. No reliable gain. Not adopted.
- Next if continuing: interpreter work that helps every thread (direct block linking for static branches instead of
  the BTB lookup in `A64_JUMP_NEXT`, fused compare-and-branch), checked with `Tools/switch-interp-test/test_a64.c`.

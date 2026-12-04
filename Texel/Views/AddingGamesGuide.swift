import SwiftUI

/// Settings → Adding games: which files each console takes, and which need keys, a BIOS or firmware.
/// The facts here were checked on an iPhone 18 Pro (28 Nov 2026); keep them in step with `SystemFile` and `RomIdentifier`.
struct AddingGamesGuide: View {
    private struct Console: Identifiable {
        let system: GameSystem
        let files: String
        let needs: String
        var id: GameSystem { system }
    }

    private let consoles: [Console] = [
        Console(system: .nintendoSwitch, files: "NSP, XCI, NRO", needs: "Your prod.keys for NSP and XCI games. Firmware helps games that use the Switch's keyboard, Mii or system fonts; it has to be from a version your keys can open."),
        Console(system: .wiiu, files: "WUA, installed game folders, RPX, WUD, WUX", needs: "Nothing for WUA files and installed folders: they're already decrypted. WUD and WUX disc images need your keys.txt."),
        Console(system: .ps2, files: "ISO", needs: "A BIOS from your own PS2 (a 4 MB .bin file)."),
        Console(system: .vita, files: "VPK, decrypted game folders (also in ZIP or 7z)", needs: "Nothing: Texel has the Vita's system services built in. Encrypted store packages can't be installed yet."),
        Console(system: .wii, files: "RVZ, WBFS, ISO, WIA", needs: "Nothing."),
        Console(system: .gamecube, files: "RVZ, ISO, GCM, GCZ. Multi-disc games: add every disc together", needs: "Nothing."),
        Console(system: .n3ds, files: "3DS, CCI, CIA, CXI, 3DSX", needs: "Nothing for decrypted games. Encrypted ones need your aes_keys.txt."),
        Console(system: .psp, files: "ISO, CSO, PBP", needs: "Nothing."),
        Console(system: .ps1, files: "BIN/CUE, CHD, PBP, M3U for multi-disc", needs: "Nothing. A BIOS from your console helps a few games."),
        Console(system: .nds, files: "NDS", needs: "Nothing. The original BIOS and firmware help a few games."),
        Console(system: .n64, files: "Z64, N64, V64", needs: "Nothing."),
        Console(system: .gba, files: "GBA", needs: "Nothing."),
        Console(system: .gbc, files: "GBC", needs: "Nothing."),
        Console(system: .gb, files: "GB", needs: "Nothing."),
        Console(system: .snes, files: "SFC, SMC", needs: "Nothing."),
        Console(system: .nes, files: "NES, FDS", needs: "Nothing."),
        Console(system: .genesis, files: "MD, GEN, SMD", needs: "Nothing."),
    ]

    var body: some View {
        AdaptiveForm {
            Section {
                step(1, "Make a copy of a game you own", "Dump your own discs and cartridges. Texel doesn't include or download games.")
                step(2, "Put it in Files", String(format: "On this %@, in iCloud Drive, or another Files location. ZIP and 7z files work too.".localized, UIDevice.current.model))
                step(3, "Tap + in the library", "Choose Add games, pick one or more files, and Texel files each one under its console with its artwork.")
            } header: {
                Text("Adding a game")
            }
            Section {
                NavigationLink { SystemFilesView() } label: { Label("System files", systemImage: "key") }
            } footer: {
                Text("Keys, BIOS and firmware come from your own consoles. Only Switch games and PS2 games always need them.")
            }
        } trailing: {
            Section("What each console takes") {
                ForEach(consoles) { console in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(console.system.name).font(.body.weight(.semibold))
                            Spacer()
                            Text(console.files.localized).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        }
                        Text(console.needs.localized)
                            .font(.caption)
                            .foregroundStyle(console.needs == "Nothing." ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("Adding games")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.headline)
                .foregroundStyle(Theme.graphite)
                .frame(width: 26, height: 26)
                .background(Theme.v, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title.localized).font(.body.weight(.semibold))
                Text(detail.localized).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

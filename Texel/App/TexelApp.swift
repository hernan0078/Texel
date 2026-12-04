import SwiftUI

@main
struct TexelApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var cloudSync = CloudSync()
    @State private var app = AppModel()
    @State private var library = LibraryStore()
    @State private var launcher = LauncherStore()
    @State private var pad = ControllerManager()
    @State private var controls = SystemControls()
    @State private var status = DeviceStatus()
    @State private var audio = MenuAudio()
    @State private var music = MusicLink()
    @State private var pro = ProStore()
    @State private var skins = SkinStore()
    @State private var mappings = MappingStore()
    @State private var touchLayouts = TouchLayoutStore()
    #if TEXEL_TEST_PRESET
    @UIApplicationDelegateAdaptor(TestPresetDelegate.self) private var testPresetDelegate
    #endif

    init() {
        #if TEXEL_TEST_PRESET
        TestPreset.apply()
        #endif
        TexelTips.configure()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(cloudSync)
                .environment(app)
                .environment(library)
                .environment(launcher)
                .environment(pad)
                .environment(controls)
                .environment(status)
                .environment(audio)
                .environment(music)
                .environment(pro)
                .environment(skins)
                .environment(mappings)
                .environment(touchLayouts)
                .task { pro.start() }
                .task { if !ScreenshotMode.isOn { cloudSync.attach(library) } }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    cloudSync.foreground(phase == .active)
                    music.spotify.setForeground(phase == .active)
                    if phase == .active && !ScreenshotMode.isOn {
                        ImportFolder.prepare()
                        if !cloudSync.isPlaying && !app.showAddGames { app.importGames(ImportFolder.takeWaiting()) }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .texelLibraryContentsChanged)) { _ in cloudSync.libraryChanged() }
                .preferredColorScheme(.dark)
                .tint(Theme.v)
        }
    }
}

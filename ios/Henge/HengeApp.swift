import SwiftUI
import AVFAudio

@main
struct HengeApp: App {
    /// Answers for external display scenes before iOS 27 (LegacyExternalDisplay.swift).
    @UIApplicationDelegateAdaptor(HengeAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Order matters: HengeLog takes over stderr, so the engine's and the JIT
        // allocator's first lines land in Documents/henge.log too.
        HengeLog.start()
        HengeLog.log("boot", "address space: \(henge_largest_reservation_gb()) GB can be reserved in one piece")
        EngineTuning.apply()
        HengeLog.logFootprint("app-launch")
        JITBootstrap.noteLaunchState()
        HengeLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        // Without the guard, a brk no debugger answers kills the app instead of failing.
        JITBootstrap.installTrapGuard()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        Machines.shared.collectImports()
        // The display question: does this iOS have Apple's paravirtualized graphics at all?
        for path in ["/System/Library/Frameworks/ParavirtualizedGraphics.framework/ParavirtualizedGraphics",
                     "/System/Library/PrivateFrameworks/ParavirtualizedGraphics.framework/ParavirtualizedGraphics"] {
            HengeLog.log("app", "\(path): \(dlopen(path, RTLD_LAZY) != nil ? "present" : "absent")")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL { url in HengeLog.log("app", "opened with \(url.absoluteString)") } // henge:// back from LocalDevVPN
        }
    }
}

struct RootView: View {
    enum Tab: Hashable { case macs, install, storage, settings }

    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var running: VirtualMac?
    @State private var tab = Tab.macs
    @Namespace private var sessionNamespace
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(AppLanguage.key) private var language = AppLanguage.system

    var body: some View {
        ZStack {
            TabView(selection: $tab) {
                HomeView(running: $running, tab: $tab, sessionNamespace: sessionNamespace,
                         sessionActive: running != nil)
                    .tabItem { Label("Macs", systemImage: "macwindow.on.rectangle") }
                    .tag(Tab.macs)
                InstallView(openStorage: { tab = .storage })
                    .tabItem { Label("Install", systemImage: "arrow.down.circle.fill") }
                    .tag(Tab.install)
                StorageView(sessionActive: running != nil)
                    .tabItem { Label("Storage", systemImage: "internaldrive.fill") }
                    .tag(Tab.storage)
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                    .tag(Tab.settings)
            }
            .tint(Desk.accentLight)
            .opacity(running == nil ? 1 : 0.001) // keep layout for matchedGeometry; hide from interaction
            .allowsHitTesting(running == nil)
            if let running {
                SessionView(mac: running, sessionNamespace: sessionNamespace) {
                    withAnimation(DeskMotion.session) { self.running = nil }
                }
                .environment(\.colorScheme, .dark) // still dark while it fades out over a light page
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.985)),
                    removal: .opacity
                ))
                .zIndex(1)
            }
        }
        .animation(DeskMotion.session, value: running?.id)
        .environment(\.locale, language.locale)
        .id(language.rawValue) // rebuild tabs when the language changes
        .background(WindowStyle(style: running != nil ? .dark : appearance.style))
        .sheet(isPresented: $jit.showSetup) { JITSetupFlow() }
        .onAppear { AppLanguage.apply(language) }
        .task(id: scenePhase) {
            AppActivity.isActive = scenePhase == .active
            guard scenePhase == .active else { return }
            machines.collectImports()
            jit.enableAtLaunchIfAsked()
            // StikDebug / the built-in helper can attach after we return to the
            // foreground. Only claim the JIT region once Henge itself asked a
            // trap servicer to attach (attachGeneration), or when this iOS can
            // grant JIT without a brk (pre–iOS 26). Calling prewarm() just
            // because CS_DEBUGGED is set freezes the app on TXM when something
            // marked the process debugged but is not answering traps — common
            // right after an update / SideStore reopen / half-finished attach.
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                if JITBootstrap.prewarmed || JITBootstrap.isLive {
                    jit.objectWillChange.send()
                    return
                }
                if JITBootstrap.canGrantOwnJIT {
                    JITBootstrap.prewarm()
                    jit.objectWillChange.send()
                    return
                }
                if jit.attachGeneration > 0 {
                    JITBootstrap.prewarm()
                    jit.objectWillChange.send()
                    return
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return } // going into the background cancels this wait
            }
        }
        .onChange(of: jit.attachGeneration) { _ in JITBootstrap.prewarm() } // helper / StikDebug attached via Henge
        .task { // testing only: HENGE_AUTOPILOT
            await Autopilot.run { mac in
                // A session still on screen (its Mac stopped) is closed first: the same value again would start nothing.
                guard running != nil else {
                    withAnimation(DeskMotion.session) { running = mac }
                    return
                }
                withAnimation(DeskMotion.session) { running = nil }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    withAnimation(DeskMotion.session) { running = mac }
                }
            }
        }
    }
}

extension View {
    /// Husk's screens are written against an iOS 15 shim; Henge needs iOS 17, so this is the real thing.
    func hengeDestination<D: Hashable, C: View>(for data: D.Type, @ViewBuilder destination: @escaping (D) -> C) -> some View {
        navigationDestination(for: data, destination: destination)
    }
}

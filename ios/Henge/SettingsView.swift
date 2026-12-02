import SwiftUI

struct SettingsView: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @AppStorage(JITCoordinator.autoEnableKey) private var jitAtLaunch = false
    @AppStorage(HardwareMouse.speedKey) private var mouseSpeed = 1.0
    @AppStorage(HardwareMouse.reverseKey) private var reverseScrolling = false
    @AppStorage(HardwareMouse.scrollSpeedKey) private var scrollSpeed = 0.3
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(VolumeClicks.modeKey) private var volumeMode = VolumeClicks.Mode.delayHold
    @AppStorage(VolumeClicks.swapKey) private var swapButtons = false
    @AppStorage(PhysicalMouseButtons.swapKey) private var swapMouseButtons = false
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(AppLanguage.key) private var language = AppLanguage.system
    @AppStorage(InstantResume.key) private var instantResume = false
    @AppStorage(MacAppsFeature.key) private var macApps = false

    /// The second footer paragraph: how you click, given the selected input mode.
    private var inputDescription: String {
        if inputMode == .touchscreen {
            return L10n.t("Tap to click once. Tap then hold to begin dragging. Quickly tap with two fingers to right-click.")
        }
        switch volumeMode {
        case .delayHold:
            return L10n.t("Delay hold waits to see if you're holding or just clicking the volume button, which results in all clicks being ~0.5s long.")
        case .tapThenDrag:
            return L10n.t("Tap then drag waits to see if you're holding or just clicking the volume button, but it unconditionally sends a single click regardless of whether you tap or hold, which results in shorter clicks at the cost of sending a click before holding.")
        case .intercept:
            return L10n.t("Activates the camera in order to intercept volume keys properly. This causes the volume keys to behave in the same way a mouse's buttons do, but it causes higher temperatures, as the camera is always on.")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        DeskGlyph(systemName: JITBootstrap.ready ? "bolt.fill" : "bolt.slash.fill",
                                  tint: JITBootstrap.ready ? Desk.good : Desk.warn,
                                  size: 34, symbolSize: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("JIT")
                                .font(.system(size: 17, weight: .semibold))
                            Text(JITBootstrap.ready ? "Ready — Macs can run" : "Off — set up before starting a Mac")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)

                    Picker(selection: $jit.method) {
                        ForEach(JITMethod.allCases) { Text($0.title).tag($0) }
                    } label: {
                        DeskGlyphLabel(title: "Method", systemName: "slider.horizontal.3", tint: Color(red: 0.35, green: 0.45, blue: 0.95))
                    }
                    Text(jit.method == .automatic ? jit.automaticDescription : "Henge uses \(jit.method.title).")
                        .font(.footnote).foregroundStyle(.secondary)

                    Button { jit.showSetup = true } label: {
                        DeskGlyphLabel(title: "Set up JIT", systemName: "wrench.and.screwdriver.fill", tint: Desk.accent)
                    }

                    Toggle(isOn: $jitAtLaunch) {
                        DeskGlyphLabel(title: "Turn on when Henge opens", systemName: "bolt.badge.automatic.fill", tint: Desk.warn)
                    }
                    if jitAtLaunch {
                        Text("Henge connects LocalDevVPN first when it is off, and comes back.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }

                    LabeledContent {
                        Text("\(JITBootstrap.jitBytes >> 20) MB")
                    } label: {
                        DeskGlyphLabel(title: "Code region", systemName: "memorychip.fill", tint: Color(red: 0.45, green: 0.4, blue: 0.85))
                    }
                } header: {
                    Label("JIT", systemImage: "bolt.fill")
                }
                .listRowBackground(Desk.card)

                Section {
                    LabeledContent {
                        Text(Entitlements.increasedMemory ? "On" : "Off")
                    } label: {
                        DeskGlyphLabel(title: "Extra memory", systemName: "memorychip", tint: Color(red: 0.2, green: 0.55, blue: 0.95))
                    }
                    LabeledContent {
                        Text(ByteText.string(UInt64(Entitlements.memoryLimitAtLaunch)))
                    } label: {
                        DeskGlyphLabel(title: "Henge's limit", systemName: "gauge.medium", tint: Color(red: 0.35, green: 0.55, blue: 0.9))
                    }
                    LabeledContent {
                        Text(ByteText.string(UInt64(henge_available_memory())))
                    } label: {
                        DeskGlyphLabel(title: "Free for Henge", systemName: "internaldrive.fill", tint: Color(red: 0.3, green: 0.65, blue: 0.55))
                    }
                    Text(Entitlements.increasedMemory
                         ? "A Mac's memory is kept out of this limit once JIT is on. If iOS refuses that, it uses free storage instead."
                         : "This install isn't signed with the increased memory limit entitlement. Reinstall Henge with a certificate that has it. Export your Mac first if the reinstall replaces the app's data.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Label("Memory", systemImage: "memorychip")
                }
                .listRowBackground(Desk.card)

                if Device.isPad {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            DeskGlyphLabel(title: "Pointer speed", systemName: "cursorarrow", tint: Color(red: 0.25, green: 0.55, blue: 0.95))
                            Slider(value: $mouseSpeed, in: 0.5...3)
                        }
                        Toggle(isOn: $reverseScrolling) {
                            DeskGlyphLabel(title: "Reverse scrolling", systemName: "arrow.up.arrow.down", tint: Color(red: 0.4, green: 0.5, blue: 0.9))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            DeskGlyphLabel(title: "Scroll speed", systemName: "scroll.fill", tint: Color(red: 0.35, green: 0.6, blue: 0.95))
                            Slider(value: $scrollSpeed, in: 0.1...1.5)
                        }
                        Toggle(isOn: $swapMouseButtons) {
                            DeskGlyphLabel(title: "Swap physical right and middle", systemName: "computermouse.fill", tint: Color(red: 0.45, green: 0.45, blue: 0.5))
                        }
                        Text("Only enable this if your physical mouse's right and middle buttons are reversed in the Mac. Touch controls stay unchanged. Restart the Mac session to apply.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text("A Magic Keyboard or a Bluetooth mouse moves the Mac's pointer. Pointer speed changes apply the next time a Mac starts; scroll speed changes apply immediately.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } header: {
                        Label("Mouse and Trackpad", systemImage: "computermouse")
                    }
                    .listRowBackground(Desk.card)
                }

                if !Device.isPad {
                    Section {
                        Picker(selection: $inputMode) {
                            Text("Touchscreen").tag(VolumeClicks.InputMode.touchscreen)
                            Text("Volume buttons").tag(VolumeClicks.InputMode.volumeButtons)
                        } label: {
                            DeskGlyphLabel(title: "Input mode", systemName: "hand.draw.fill", tint: Color(red: 0.95, green: 0.45, blue: 0.25))
                        }
                        .pickerStyle(.menu)
                        if inputMode == .volumeButtons {
                            Picker(selection: $volumeMode) {
                                Text("Delay hold").tag(VolumeClicks.Mode.delayHold)
                                Text("Tap then drag").tag(VolumeClicks.Mode.tapThenDrag)
                                Text("Camera intercept").tag(VolumeClicks.Mode.intercept)
                            } label: {
                                DeskGlyphLabel(title: "Button mode", systemName: "speaker.wave.2.fill", tint: Color(red: 0.9, green: 0.4, blue: 0.35))
                            }
                            .pickerStyle(.menu)
                            Toggle(isOn: $swapButtons) {
                                DeskGlyphLabel(title: "Swap buttons", systemName: "arrow.left.arrow.right", tint: Color(red: 0.55, green: 0.45, blue: 0.9))
                            }
                        }
                        Text("Henge is able to emulate a Magic Trackpad, allowing you to perform native macOS gestures using your device's touchscreen.\n\n\(inputDescription)")
                            .font(.footnote).foregroundStyle(.secondary)
                    } header: {
                        Label("Trackpad", systemImage: "hand.draw")
                    }
                    .listRowBackground(Desk.card)
                }

                Section {
                    Toggle(isOn: $instantResume) {
                        DeskGlyphLabel(title: "Resume where you left off", systemName: "clock.arrow.circlepath", tint: Color(red: 0.25, green: 0.7, blue: 0.55))
                    }
                    Text("When you leave Henge, the running Mac is saved to storage, and opening it again picks up where it was in a few seconds, even after iOS closes Henge. The save is about the size of the Mac's memory in use, compressed. The Mac pauses while Henge is in the background, so its sound stops. Experimental.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle(isOn: $macApps) {
                        DeskGlyphLabel(title: "Mac apps without macOS", systemName: "shippingbox.fill", tint: Color(red: 0.85, green: 0.45, blue: 0.25))
                    }
                    Text("Bring in a .dmg or an .app (the + button on Home) and run it inside Henge through its own translation layer, without starting a Mac. Programs without windows run today; apps with windows don't yet. Experimental.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Label("Features", systemImage: "sparkles")
                }
                .listRowBackground(Desk.card)

                Section {
                    Picker(selection: $language) {
                        ForEach(AppLanguage.allCases) { Text($0.menuTitle).tag($0) }
                    } label: {
                        DeskGlyphLabel(title: "Language", systemName: "globe", tint: Color(red: 0.2, green: 0.55, blue: 0.85))
                    }
                    .onChange(of: language) { AppLanguage.apply($0) }
                    Text("Follows the device language. Changing language updates Henge immediately.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Label("Language", systemImage: "globe")
                }
                .listRowBackground(Desk.card)

                Section {
                    Picker(selection: $appearance) {
                        ForEach(DeskAppearance.allCases) { Text($0.title).tag($0) }
                    } label: {
                        DeskGlyphLabel(title: "Appearance", systemName: "circle.lefthalf.filled", tint: Color(red: 0.35, green: 0.35, blue: 0.4))
                    }
                    .pickerStyle(.segmented)
                    Text("System follows the \(Device.name)'s Light or Dark setting. Henge stays dark while a Mac is running.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Label("Appearance", systemImage: "paintbrush.fill")
                }
                .listRowBackground(Desk.card)

                Section {
                    NavigationLink {
                        EngineSettingsView()
                    } label: {
                        DeskGlyphLabel(title: "Engine & performance", systemName: "speedometer", tint: Color(red: 0.95, green: 0.35, blue: 0.35))
                    }
                } footer: {
                    Text("Refresh rate, guest CPUs, fastmem and other experimental engine switches.")
                }
                .listRowBackground(Desk.card)

                Section {
                    ShareLink(item: HengeLog.logFileURL) {
                        DeskGlyphLabel(title: "Share henge.log", systemName: "doc.text.fill", tint: Color(red: 0.45, green: 0.5, blue: 0.6))
                    }
                } header: {
                    Label("Log", systemImage: "doc.text")
                }
                .listRowBackground(Desk.card)
            }
            .scrollContentBackground(.hidden)
            .background(Desk.page)
            .navigationTitle("Settings")
        }
    }
}

/// Engine knobs that most people never need on the main Settings screen.
struct EngineSettingsView: View {
    @AppStorage(EngineTuning.refreshKey) private var refreshRate = 60
    @AppStorage(EngineTuning.fastFlushKey) private var fastFlush = true
    @AppStorage(EngineTuning.wfiSpinKey) private var wfiSpin = false
    @AppStorage(EngineTuning.superblocksKey) private var superblocks = false
    @AppStorage(EngineTuning.fastmemKey) private var fastmem = false
    @AppStorage(EngineTuning.lateSwitchFlushKey) private var lateSwitchFlush = false
    @AppStorage(EngineTuning.fastmemTraceKey) private var fastmemTrace = true
    @AppStorage(EngineTuning.fastmemPickKey) private var fastmemPick = false
    @AppStorage(EngineTuning.fastmemJitKey) private var fastmemJit = false
    @AppStorage(EngineTuning.sharedSlowKey) private var sharedSlow = false
    @AppStorage(EngineTuning.warmReclaimKey) private var warmReclaim = false
    @AppStorage(EngineTuning.bootFastKey) private var bootFast = false
    @AppStorage(EngineTuning.fastmemRecoverKey) private var fastmemRecover = false
    @AppStorage(EngineTuning.pvgVblankKey) private var pvgVblank = false
    @AppStorage(EngineTuning.syncWaitKey) private var syncWait = true
    @AppStorage(EngineTuning.cpuCapKey) private var cpuCap = 4
    @AppStorage(EngineTuning.interactiveQoSKey) private var interactiveQoS = true
    @AppStorage(EngineTuning.smallerBlocksKey) private var smallerBlocks = false
    @AppStorage(EngineTuning.noStashKey) private var noStash = false
    @AppStorage(JITBootstrap.codeCacheKey) private var codeCacheMB = JITBootstrap.defaultCodeCacheMB

    var body: some View {
        Form {
            Section {
                Picker(selection: $refreshRate) {
                    Text("30 Hz").tag(30)
                    Text("60 Hz").tag(60)
                    Text("120 Hz").tag(120)
                } label: {
                    DeskGlyphLabel(title: "Mac refresh rate", systemName: "desktopcomputer", tint: Desk.accent)
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $fastFlush) {
                    DeskGlyphLabel(title: "Faster disk writes", systemName: "externaldrive.fill.badge.checkmark", tint: Color(red: 0.3, green: 0.65, blue: 0.5))
                }
                Toggle(isOn: $wfiSpin) {
                    DeskGlyphLabel(title: "Quicker wake from idle", systemName: "moon.zzz.fill", tint: Color(red: 0.45, green: 0.4, blue: 0.85))
                }
                Toggle(isOn: $superblocks) {
                    DeskGlyphLabel(title: "Superblocks (experimental)", systemName: "square.stack.3d.up.fill", tint: Desk.warn)
                }
                Toggle(isOn: $fastmem) {
                    DeskGlyphLabel(title: "Fastmem (experimental)", systemName: "hare.fill", tint: Desk.warn)
                }
                Text("Lets the emulator skip its address-translation table for RAM that maps linearly to host memory, which speeds up memory-bound workloads like WebGL. Henge verifies the mapping at launch and falls back automatically if it cannot; changes apply the next time a Mac starts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(isOn: $lateSwitchFlush) {
                    DeskGlyphLabel(title: "Late switch flush (experimental)", systemName: "arrow.triangle.2.circlepath", tint: Desk.warn)
                }
                Text("Skips a process switch's whole-TLB flush, including ones that arrive 20-200 µs late. Off does every switch flush: the engine's default since a checked skip on the phone found a kept user entry out of date. In the log, 'left out N (M of them late)' shows whether it did anything: M above zero means it did. Changes apply the next time a Mac starts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker(selection: $cpuCap) {
                    Text("2").tag(2)
                    Text("3").tag(3)
                    Text("4").tag(4)
                    Text("6 (all)").tag(6)
                } label: {
                    DeskGlyphLabel(title: "Guest CPUs", systemName: "cpu.fill", tint: Color(red: 0.95, green: 0.4, blue: 0.35))
                }
                .pickerStyle(.segmented)
                Text("Switch by scenario. 3 gives the lowest cross-CPU latency; 4 is the everyday choice; 6 gives more cores to a workload that really scales. Changes apply the next time a Mac starts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(isOn: $interactiveQoS) {
                    DeskGlyphLabel(title: "Interactive QoS for guest CPUs", systemName: "bolt.horizontal.fill", tint: Desk.accent)
                }
                Text("Runs the guest's CPU threads at interactive priority so iOS does not park them on the efficiency cores. Changes apply the next time a Mac starts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(isOn: $syncWait) {
                    DeskGlyphLabel(title: "Sleep while waiting for TLBI acks", systemName: "zzz", tint: Color(red: 0.5, green: 0.45, blue: 0.8))
                }
                Text("A CPU broadcasting a TLB flush waits for every other CPU to acknowledge it. On by default. Changes apply the next time a Mac starts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(isOn: $fastmemTrace) {
                    DeskGlyphLabel(title: "Fastmem hit% trace", systemName: "chart.xyaxis.line", tint: Color(red: 0.35, green: 0.55, blue: 0.9))
                }
                Toggle(isOn: $fastmemRecover) {
                    DeskGlyphLabel(title: "Recover fastmem after TLB flush", systemName: "arrow.clockwise.circle.fill", tint: Desk.warn)
                }
                Toggle(isOn: $fastmemPick) {
                    DeskGlyphLabel(title: "Busiest fastmem window", systemName: "scope", tint: Desk.warn)
                }
                Toggle(isOn: $fastmemJit) {
                    DeskGlyphLabel(title: "Window check in the JIT code", systemName: "checkmark.shield.fill", tint: Desk.warn)
                }
                Toggle(isOn: $sharedSlow) {
                    DeskGlyphLabel(title: "One shared memory slow path", systemName: "arrow.triangle.merge", tint: Desk.warn)
                }
                Toggle(isOn: $warmReclaim) {
                    DeskGlyphLabel(title: "Prewarm hot blocks after a flush", systemName: "flame.fill", tint: Desk.warn)
                }
                Toggle(isOn: $bootFast) {
                    DeskGlyphLabel(title: "Lighter boot display", systemName: "hare", tint: Desk.warn)
                }
                Toggle(isOn: $noStash) {
                    DeskGlyphLabel(title: "Do not keep a process's TLB", systemName: "trash.circle.fill", tint: Desk.warn)
                }
                Toggle(isOn: $smallerBlocks) {
                    DeskGlyphLabel(title: "Smaller JIT blocks", systemName: "square.dashed", tint: Desk.warn)
                }
                Picker(selection: $codeCacheMB) {
                    Text("512 MB").tag(512)
                    Text("1 GB").tag(1024)
                    Text("1.5 GB").tag(1536)
                } label: {
                    DeskGlyphLabel(title: "Code cache", systemName: "externaldrive.fill", tint: Color(red: 0.4, green: 0.5, blue: 0.85))
                }
                Text("A bigger code cache empties less often and takes more memory. Applies the next time Henge opens.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Label("Performance", systemImage: "speedometer")
            }
            .listRowBackground(Desk.card)

            Section {
                Toggle(isOn: $pvgVblank) {
                    DeskGlyphLabel(title: "Display refresh events", systemName: "display", tint: Desk.warn)
                }
                Text("macOS asks the display for a refresh event while something waits on the display's timing. Quit and reopen Henge after switching.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Label("Display", systemImage: "display")
            }
            .listRowBackground(Desk.card)
        }
        .scrollContentBackground(.hidden)
        .background(Desk.page)
        .navigationTitle("Engine")
        .navigationBarTitleDisplayMode(.inline)
    }
}

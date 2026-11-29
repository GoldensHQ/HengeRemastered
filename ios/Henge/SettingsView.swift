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
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(InstantResume.key) private var instantResume = false
    @AppStorage(MacAppsFeature.key) private var macApps = false

    /// The second footer paragraph: how you click, given the selected input mode.
    private var inputDescription: String {
        if inputMode == .touchscreen {
            return "Tap to click once. Tap then hold to begin dragging. Quickly tap with two fingers to right-click."
        }
        switch volumeMode {
        case .delayHold:
            return "Delay hold waits to see if you're holding or just clicking the volume button, which results in all clicks being ~0.5s long."
        case .tapThenDrag:
            return "Tap then drag waits to see if you're holding or just clicking the volume button, but it unconditionally sends a single click regardless of whether you tap or hold, which results in shorter clicks at the cost of sending a click before holding."
        case .intercept:
            return "Activates the camera in order to intercept volume keys properly. This causes the volume keys to behave in the same way a mouse's buttons do, but it causes higher temperatures, as the camera is always on."
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("JIT") {
                    LabeledContent("Status", value: JITBootstrap.ready ? "On" : "Off")
                    Picker("Method", selection: $jit.method) {
                        ForEach(JITMethod.allCases) { Text($0.title).tag($0) }
                    }
                    Text(jit.method == .automatic ? jit.automaticDescription : "Henge uses \(jit.method.title).")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Set up JIT") { jit.showSetup = true }
                    Toggle("Turn on JIT when Henge opens", isOn: $jitAtLaunch)
                    if jitAtLaunch {
                        Text("Henge connects LocalDevVPN first when it is off, and comes back.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    LabeledContent("Code region", value: "\(JITBootstrap.jitBytes >> 20) MB, claimed once per launch")
                }
                .listRowBackground(Desk.card)
                Section("Memory") {
                    LabeledContent("Extra memory", value: Entitlements.increasedMemory ? "On" : "Off")
                    LabeledContent("Henge's limit", value: ByteText.string(UInt64(Entitlements.memoryLimitAtLaunch)))
                    LabeledContent("Free for Henge", value: ByteText.string(UInt64(henge_available_memory())))
                    Text(Entitlements.increasedMemory
                         ? "A Mac's memory is kept out of this limit once JIT is on. If iOS refuses that, it uses free storage instead."
                         : "This install isn't signed with the increased memory limit entitlement. Reinstall Henge with a certificate that has it. Export your Mac first if the reinstall replaces the app's data.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                if Device.isPad {
                    Section("Mouse and Trackpad") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Pointer speed")
                            Slider(value: $mouseSpeed, in: 0.5...3)
                        }
                        Toggle("Reverse scrolling", isOn: $reverseScrolling)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Scroll speed")
                            Slider(value: $scrollSpeed, in: 0.1...1.5)
                        }
                        Toggle("Swap physical right and middle buttons", isOn: $swapMouseButtons)
                        Text("Only enable this if your physical mouse's right and middle buttons are reversed in the Mac. Touch controls stay unchanged. Restart the Mac session to apply.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text("A Magic Keyboard or a Bluetooth mouse moves the Mac's pointer. Pointer speed changes apply the next time a Mac starts; scroll speed changes apply immediately.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .listRowBackground(Desk.card)
                }
                if !Device.isPad {
                    Section("Trackpad") {
                        Picker("Input mode", selection: $inputMode) {
                            Text("Touchscreen").tag(VolumeClicks.InputMode.touchscreen)
                            Text("Volume buttons").tag(VolumeClicks.InputMode.volumeButtons)
                        }
                        .pickerStyle(.menu)
                        if inputMode == .volumeButtons {
                            Picker("Button mode", selection: $volumeMode) {
                                Text("Delay hold").tag(VolumeClicks.Mode.delayHold)
                                Text("Tap then drag").tag(VolumeClicks.Mode.tapThenDrag)
                                Text("Camera intercept").tag(VolumeClicks.Mode.intercept)
                            }
                            .pickerStyle(.menu)
                            Toggle("Swap buttons", isOn: $swapButtons)
                        }
                        Text("Henge is able to emulate a Magic Trackpad, allowing you to perform native macOS gestures using your device's touchscreen.\n\n\(inputDescription)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .listRowBackground(Desk.card)
                }
                Section("Performance") {
                    Picker("Mac refresh rate", selection: $refreshRate) {
                        Text("30 Hz").tag(30)
                        Text("60 Hz").tag(60)
                        Text("120 Hz").tag(120)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Faster disk writes", isOn: $fastFlush)
                    Toggle("Quicker wake from idle", isOn: $wfiSpin)
                    Toggle("Superblocks (experimental)", isOn: $superblocks)
                    Toggle("Fastmem (experimental)", isOn: $fastmem)
                    Text("Lets the emulator skip its address-translation table for RAM that maps linearly to host memory, which speeds up memory-bound workloads like WebGL. Henge verifies the mapping at launch and falls back automatically if it cannot; changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Late switch flush (experimental)", isOn: $lateSwitchFlush)
                    Text("Skips a process switch's whole-TLB flush, including ones that arrive 20-200 µs late. Off does every switch flush: the engine's default since a checked skip on the phone found a kept user entry out of date. In the log, 'left out N (M of them late)' shows whether it did anything: M above zero means it did. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("Guest CPUs", selection: $cpuCap) {
                        Text("2").tag(2)
                        Text("3").tag(3)
                        Text("4").tag(4)
                        Text("6 (all)").tag(6)
                    }
                    .pickerStyle(.segmented)
                    Text("Switch by scenario. 3 gives the lowest cross-CPU latency (measured: 'tlbi acks' 15% -> 2.7%, dispatcher kicks 56% -> 11%); 4 is the everyday choice (measured: 'tlbi acks' peak 7.1%, GPU frames peak 61 fps); 6 gives more cores to a workload that really scales but feels slower in ordinary use (measured: 'tlbi acks' peak 21.6%, translation lock peak 14.6%, with most of the six CPUs idle); 2 is for a very light guest. In the log, 'booting with N CPUs', 'tlbi acks', 'entries ... kick' and 'GPU frames/10s' show the trade-off. Changes apply the next time a Mac starts, and the same picker is in the Mac's Details sheet.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Interactive QoS for guest CPUs", isOn: $interactiveQoS)
                    Text("Runs the guest's CPU threads at interactive priority so iOS does not park them on the efficiency cores. With four or more CPUs they can contend for the two performance cores, so compare it on its own. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Sleep while waiting for TLBI acks", isOn: $syncWait)
                    Text("A CPU broadcasting a TLB flush waits for every other CPU to acknowledge it. On, it sleeps after a short spin, leaving the host core free for the CPU it waits on; off, it spins and yields, which can hold a core the guest needs. On by default. The log's 'tlbi acks ... %' and the new 'ack sleeps N/s' line show the effect. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Fastmem hit% trace (diagnostic)", isOn: $fastmemTrace)
                    Text("Counts linear-window hits and misses so the log's 'fastmem X K/s hit Y%' is a real number. On by default in this build for measuring; it adds a few instructions to every memory access, so turn it off before judging speed. Quit and reopen Henge after switching.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Recover fastmem after a TLB flush (experimental)", isOn: $fastmemRecover)
                    Text("Normally one full TLB flush turns the linear-window fast path off for the whole launch. This re-verifies the window instead, as often as it takes, and logs each DISABLED (reprobing) / RE-ENABLED. The window is only used again after the same base and addend verify again, so a re-check cannot enable an unverified window. Changes the fail-closed lifetime, so off by default; quit and reopen Henge after switching.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Busiest fastmem window (experimental)", isOn: $fastmemPick)
                    Toggle("Window check in the JIT code (experimental)", isOn: $fastmemJit)
                    Text("The translator's own check for the linear-window fast path: about twenty words in the cold part of every memory access. Off leaves it out of the code, which makes the blocks a fifth smaller (the device log: 20.5 host words a guest instruction with it, 15.9 without) so the code cache fills later and the guest translates less, while the engine still serves the window from the same map on the C side, so a miss on a verified page still skips the walk. The window covered a region the guest hardly used on the iPad, so the check was code for nothing. Off by default; the engine's own default is on. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("One shared memory slow path (experimental)", isOn: $sharedSlow)
                    Text("The slow path of a memory access (the exact recheck of a page's last bytes, the TLB refill and the helper call) as one copy in the host instead of one per access. Each access's cold site is eight words instead of fifteen, so the blocks are a few percent smaller and the code cache fills later; the slow path itself takes a little longer, and it is rare. Off by default; the engine's own default is on. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Prewarm hot blocks after a flush (experimental)", isOn: $warmReclaim)
                    Toggle("Lighter boot display (experimental)", isOn: $bootFast)
                    Text("A/B probes. Turn one on at a time and compare 'fastmem ... hit %', 'again: va', 'chain fill' and the boot frame rate. Quit and reopen Henge after switching any of them.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Do not keep a process's TLB (experimental)", isOn: $noStash)
                    Text("When the guest switches address space, the old one's TLB entries are put aside so that coming back is fast. The stash holds 256 address spaces, so with a browser's dozens of processes each one finds its entries again when it comes back; with the eight it had before, it had lost them and had to walk the page tables again for every page it touched. At boot the guest spawns short-lived processes and threads (the media analysis daemon, the clock widget), and those entries are never used again: the log had 8000 switches a second carrying 182 entries each, over a million copies a second for nothing. This drops them instead, at the price of refilling the TLB when a process does come back. Off by default; it applies the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Smaller JIT blocks (experimental)", isOn: $smallerBlocks)
                    Text("Drops the exact recheck of a page's last bytes. It only ever applied to UNALIGNED accesses -- macOS's accesses are almost all aligned, so this makes no measurable difference here (the log's 'code words' is unchanged with it on). Left in for experiments; the code cache size below is the lever that actually changes how often the cache fills. Quit and reopen Henge after switching.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("Code cache", selection: $codeCacheMB) {
                        Text("512 MB").tag(512)
                        Text("1 GB").tag(1024)
                        Text("1.5 GB").tag(1536)
                    }
                    Text("A bigger code cache empties less often and takes more memory (about 1.75 times its size); Henge picks one by its memory limit: 1.5 GB where there is plenty, 512 MB where there is little. Applies the next time Henge opens. If JIT stops turning on, or a Mac closes Henge during setup, choose a smaller one.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("macOS draws a frame for every refresh: 30 Hz leaves the most of the emulated CPU to apps, at the cost of choppier animation; 60 Hz is smoother. Faster disk writes order them without waiting for a full sync; a sudden power loss could lose the last ones. Quicker wake keeps an idle CPU watching for work for 50 µs, at some battery cost. Superblocks let translated code run past conditional branches. Changes apply the next time a Mac starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                Section("Display") {
                    Toggle("Display refresh events (experimental)", isOn: $pvgVblank)
                    Text("macOS asks the display for a refresh event (event 8) while something waits on the display's timing, and a dynamic wallpaper stops updating without it: it keeps up while something else draws. Henge then sends the event at the display's rate while the guest asks for it. Quit and reopen Henge after switching.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                Section("Instant Resume") {
                    Toggle("Resume where you left off", isOn: $instantResume)
                    Text("When you leave Henge, the running Mac is saved to storage, and opening it again picks up where it was in a few seconds, even after iOS closes Henge. The save is about the size of the Mac's memory in use, compressed. The Mac pauses while Henge is in the background, so its sound stops. Experimental.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                Section("Mac Apps") {
                    Toggle("Mac apps without macOS", isOn: $macApps)
                    Text("Bring in a .dmg or an .app (the + button on Home) and run it inside Henge through its own translation layer, without starting a Mac. Programs without windows run today; apps with windows don't yet. Experimental.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(DeskAppearance.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("System follows the \(Device.name)'s Light or Dark setting. Henge stays dark while a Mac is running.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(Desk.card)
                Section("Log") {
                    ShareLink(item: HengeLog.logFileURL) { Label("Share henge.log", systemImage: "square.and.arrow.up") }
                }
                .listRowBackground(Desk.card)
            }
            .scrollContentBackground(.hidden)
            .background(Desk.page)
            .navigationTitle("Settings")
        }
    }
}

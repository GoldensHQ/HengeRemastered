import Foundation
import SwiftUI
import UIKit

/// A macOS restore image Apple publishes for virtual Macs (VirtualMac2,1).
struct MacOSRelease: Identifiable, Hashable {
    let id: String        // build
    let name: String
    let url: URL
    let bytes: Int64
    let note: String
    /// Room the new Mac takes once installed and set up, with a margin for its first updates and caches
    /// (installed and set up on the Mac in phone mode: Sonoma 21 GB, Ventura 19 GB).
    var macBytes: Int64 = 24 << 30

    /// Real macOS installer icon bundled in Resources (from Apple's installer).
    var iconName: String {
        switch id {
        case "22G120": return "macos-ventura"
        case "23G93": return "macos-sonoma"
        case "24G90": return "macos-sequoia"
        case "25G83": return "macos-tahoe"
        case "26B123": return "macos-27-golden-gate"
        default: return "macos-sequoia"
        }
    }

    /// Soft glyph for Install list rows.
    var glyph: String {
        switch id {
        case "22G120": return "leaf.fill"           // Ventura
        case "23G93": return "sun.max.fill"         // Sonoma
        case "24G90": return "mountain.2.fill"      // Sequoia
        case "25G83": return "drop.fill"            // Tahoe
        case "26B123": return "sparkles"            // 27
        default: return "laptopcomputer"
        }
    }

    var glyphTint: Color {
        switch id {
        case "22G120": return Color(red: 0.25, green: 0.65, blue: 0.4)
        case "23G93": return Color(red: 0.95, green: 0.55, blue: 0.2)
        case "24G90": return Color(red: 0.3, green: 0.55, blue: 0.9)
        case "25G83": return Color(red: 0.2, green: 0.55, blue: 0.85)
        case "26B123": return Color(red: 0.55, green: 0.4, blue: 0.95)
        default: return Desk.accent
        }
    }

    /// The builds offered, oldest first. Apple's catalog (mesu.apple.com) only lists the newest;
    /// these are the same images from Apple's CDN, and Apple still signs them for virtual Macs.
    static let all: [MacOSRelease] = [
        /* macOS Monterey 12.6 (21G115, 2022FallFCS/fullrestores/012-40537/0EC7C669-13E9-49FB-BD64-9EECC1D174B2) installs and boots,
           but its GPU driver (protocol 0x1f) never starts WindowServer's GPU work under Henge yet: not offered until it does. */
        MacOSRelease(id: "22G120", name: "macOS Ventura 13.6",
                     url: URL(string: "https://updates.cdn-apple.com/2023FallFCS/fullrestores/042-55833/C0830847-A2F8-458F-B680-967991820931/UniversalMac_13.6_22G120_Restore.ipsw")!,
                     bytes: 12_297 << 20, note: L10n.t("The smallest download (and about 35 GB in all), for devices short on storage."), macBytes: 23 << 30),
        MacOSRelease(id: "23G93", name: "macOS Sonoma 14.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2024SummerFCS/fullrestores/062-52859/932E0A8F-6644-4759-82DA-F8FA8DEA806A/UniversalMac_14.6.1_23G93_Restore.ipsw")!,
                     bytes: 14_106 << 20, note: L10n.t("A smaller download than Sequoia (and about 40 GB in all)."), macBytes: 26 << 30),
        MacOSRelease(id: "24G90", name: "macOS Sequoia 15.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-10809/CFD6DD38-DAF0-40DA-854F-31AAD1294C6F/UniversalMac_15.6.1_24G90_Restore.ipsw")!,
                     bytes: 16_035 << 20, note: L10n.t("Recommended: the version Henge is tested with.")),
        MacOSRelease(id: "25G83", name: "macOS Tahoe 26.6.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw")!,
                     bytes: 18_856 << 20, note: L10n.t("Installs and runs on iPhone. Its first setup is slow: creating the account can take 10 minutes.")),
        MacOSRelease(id: "26B123", name: "macOS 27.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/UniversalMac_27.2_26B123_Restore.ipsw")!,
                     bytes: 24_409 << 20, note: L10n.t("The newest. Installs and runs on iPhone, including Safari — still the slowest of these.")),
    ]

    /// Selected in the Install tab when nothing is downloaded yet: the one Henge is tested with most.
    static let recommended = all.first { $0.id == "24G90" } ?? all[0]
}

/// Downloads a restore image and installs it on a new virtual Mac, on the
/// iPhone: the machine boots its ROM in DFU mode and the restore runs over its
/// USB port, as Virtualization.framework's installer does on a Mac.
@MainActor
final class Installer: NSObject, ObservableObject {
    static let shared = Installer()

    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case preparing
        case installing
        case done(String)
        /// The image arrived while Henge was hidden: the restore waits for the app to be opened.
        case paused(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var received: Int64 = 0
    @Published private(set) var expected: Int64 = 0
    @Published private(set) var step: Int = 0
    @Published private(set) var stepProgress: Double = 0
    @Published private(set) var machineName = ""

    /* Background time, so a moment out of the foreground (a notification, iPhone Mirroring reconnecting)
       does not suspend the restore at once; iOS gives about 30 s. */
    private var grace = UIBackgroundTaskIdentifier.invalid

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .preparing, .installing: return true
        default: return false
        }
    }

    nonisolated static var imageDirectory: URL { Machines.root.appendingPathComponent("Restore images", isDirectory: true) }
    nonisolated static func imagePath(_ r: MacOSRelease) -> URL { imageDirectory.appendingPathComponent("\(r.id).ipsw") }

    /// The size of the image on this iPhone, if a whole one is there (the listed sizes are rounded).
    static func imageSize(_ r: MacOSRelease) -> Int64? {
        let values = try? imagePath(r).resourceValues(forKeys: [.fileSizeKey])
        guard let size = values?.fileSize, Int64(size) > r.bytes / 2 else { return nil }
        return Int64(size)
    }

    static func haveImage(_ r: MacOSRelease) -> Bool { imageSize(r) != nil }

    static func deleteImage(_ r: MacOSRelease) {
        BackgroundDownloads.shared.cancel(part: partPath(r))
        try? FileManager.default.removeItem(at: imagePath(r))
        try? FileManager.default.removeItem(at: partPath(r))
        RangedDownload.discardPending(partPath(r))
    }
    /// Where a download in progress (or stopped partway) is kept.
    nonisolated static func partPath(_ r: MacOSRelease) -> URL { imageDirectory.appendingPathComponent("\(r.id).ipsw.part") }
    /// Bytes of a download that stopped partway, or nil.
    static func partSize(_ r: MacOSRelease) -> Int64? {
        let n = RangedDownload.downloaded(of: partPath(r))
        return n > 0 ? n : nil
    }

    /// True once the whole image is on the device, even if it still waits as a background remainder.
    static func downloadReady(_ r: MacOSRelease) -> Bool {
        haveImage(r) || RangedDownload.hasPending(partPath(r))
    }

    /// Free space an install takes: the new Mac's disk, the rest of the download, and the room a
    /// resumed download needs while its finished remainder is joined to `.part`.
    static func spaceNeeded(_ r: MacOSRelease) -> Int64 {
        if haveImage(r) { return r.macBytes }
        let part = partPath(r)
        let joined = RangedDownload.size(of: part)
        let pending = RangedDownload.pendingSize(of: part)
        let remaining = max(r.bytes - joined - pending, 0)
        let merge = joined > 0 ? max(remaining, pending) : 0
        return remaining + merge + r.macBytes
    }
    /// An estimate for a custom IPSW, which has no MacOSRelease to ask.
    static let newMacBytes: Int64 = 24 << 30

    func reset() { if !busy { phase = .idle } }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    func start(_ release: MacOSRelease, name: String, ramMB: Int, cpus: Int, keepImage: Bool) {
        guard !busy else { return }
        phase = .checking
        machineName = name
        UIApplication.shared.isIdleTimerDisabled = true // a locked screen would suspend the restore
        grace = UIApplication.shared.beginBackgroundTask(withName: "Henge install") {
            MainActor.assumeIsolated { Installer.shared.endGrace() }
        }
        Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false; endGrace() }
            var made: VirtualMac?
            do {
                try checkSpace(Self.spaceNeeded(release))
                let rom = try await BootROM.file() // before the long download, so a problem shows up at once
                HengeLog.log("install", "boot ROM ready")
                guard let ipsw = try await download(release) else {
                    // The system finished the transfer while Henge was hidden. Writing macOS needs
                    // the app in front (and JIT), so wait for the user instead of starting it now.
                    phase = .paused(L10n.t("\(release.name) is downloaded. Tap Continue, then Install, to write it to the new Mac."))
                    return
                }
                phase = .preparing
                var mac = try prepare(name: name, ramMB: ramMB, rom: rom)
                mac.osName = release.name
                made = mac
                phase = .installing
                try await install(mac, ipsw: ipsw, cpus: cpus)
                if !keepImage { try? FileManager.default.removeItem(at: ipsw) }
                HengeLog.log("install", "\(name): installed \(release.name)")
                phase = .done(L10n.t("\(release.name) is installed on \(name). Quit Henge (swipe it away) and open it again, then tap Start."))
            } catch {
                HengeLog.log("install", "failed: \(error.localizedDescription)")
                // A half-installed Mac is no use, and its disk can be many gigabytes. The download stays.
                if let made, henge_vm_state() != 1 { try? FileManager.default.removeItem(at: made.directory) }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Installs macOS from an IPSW the user picked on this device, skipping the download.
    /// The file must be a UniversalMac restore image (the kind Apple publishes for virtual Macs);
    /// a regular device IPSW will not restore on a virtual Mac. The picked file is never deleted.
    func startCustom(ipsw: URL, name: String, ramMB: Int, cpus: Int) {
        guard !busy else { return }
        machineName = name
        UIApplication.shared.isIdleTimerDisabled = true
        grace = UIApplication.shared.beginBackgroundTask(withName: "Henge install") {
            MainActor.assumeIsolated { Installer.shared.endGrace() }
        }
        Task {
            let scoped = ipsw.startAccessingSecurityScopedResource()
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                endGrace()
                if scoped { ipsw.stopAccessingSecurityScopedResource() }
            }
            var made: VirtualMac?
            do {
                try checkSpace(Self.newMacBytes)
                let rom = try await BootROM.file()
                HengeLog.log("install", "boot ROM ready (custom IPSW \(ipsw.lastPathComponent))")
                phase = .preparing
                var mac = try prepare(name: name, ramMB: ramMB, rom: rom)
                mac.osName = ipsw.deletingPathExtension().lastPathComponent.isEmpty ? L10n.t("Custom IPSW") : ipsw.deletingPathExtension().lastPathComponent
                made = mac
                phase = .installing
                try await install(mac, ipsw: ipsw, cpus: cpus)
                HengeLog.log("install", "\(name): installed custom IPSW")
                phase = .done(L10n.t("\(name) is installed from a custom IPSW. Quit Henge (swipe it away) and open it again, then tap Start."))
            } catch {
                HengeLog.log("install", "failed: \(error.localizedDescription)")
                if let made, henge_vm_state() != 1 { try? FileManager.default.removeItem(at: made.directory) }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    static var availableSpace: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    private func checkSpace(_ needed: Int64) throws {
        if let free = Self.availableSpace, free < needed {
            throw message(L10n.t("This install needs about \(ByteText.string(UInt64(needed))) free; this \(Device.name) has \(ByteText.string(UInt64(free)))."))
        }
    }

    // MARK: Download

    private func download(_ r: MacOSRelease) async throws -> URL? {
        let dest = Self.imagePath(r)
        try FileManager.default.createDirectory(at: Self.imageDirectory, withIntermediateDirectories: true)
        Machines.excludeFromBackup(Self.imageDirectory)
        if Self.haveImage(r) {
            HengeLog.log("install", "using the downloaded \(r.name)")
            return dest
        }
        phase = .downloading
        // Into a .part file next to where it ends up: an interrupted download (no network, Henge closed or killed)
        // goes on from where it stopped next time, and Install's trash button deletes a partial one too (#58).
        // The background session leaves the bytes it fetched beside the .part; merge() joins them.
        let part = Self.partPath(r)
        received = RangedDownload.downloaded(of: part)
        expected = r.bytes
        if received > 0 { HengeLog.log("install", "going on with \(r.name)'s download from \(ByteText.string(UInt64(received)))") }
        HengeLog.log("install", "downloading \(r.url.absoluteString)")
        for attempt in 1...20 {
            do {
                if RangedDownload.hasPending(part) {
                    guard AppActivity.isActive else { return nil }
                    if try await merge(part) { return try take(part, dest) }
                }
                let d = RangedDownload(url: r.url, part: part) { have, total in
                    Task { @MainActor in
                        Installer.shared.received = have
                        if total > 0 { Installer.shared.expected = total }
                    }
                }
                let finishedInBackground = try await d.run()
                // The system finished it while Henge was hidden: never start the restore from
                // here, even if the user has just opened the app. They tap Continue instead.
                guard !finishedInBackground else {
                    HengeLog.log("install", "the download finished while Henge was hidden; waiting for the user")
                    return nil
                }
                if RangedDownload.hasPending(part) {
                    // Writing macOS needs Henge in front; joining a GB-sized tail here would be cut short.
                    guard AppActivity.isActive else { return nil }
                    if try await merge(part) {
                        guard AppActivity.isActive else { return nil }
                        return try take(part, dest)
                    }
                    throw message(L10n.t("The finished download could not be joined; fetching it again."))
                }
                guard AppActivity.isActive else { return nil }
                return try take(part, dest)
            } catch {
                if Task.isCancelled || attempt == 20 { throw error }
                HengeLog.log("install", "download interrupted (\(error.localizedDescription)) at \(ByteText.string(UInt64(RangedDownload.size(of: part)))); going on")
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        throw message(L10n.t("The download kept failing."))
    }

    /// Moves the finished `.part` to the image's place.
    private func take(_ part: URL, _ dest: URL) throws -> URL {
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
        return dest
    }

    /// Joins a finished background remainder to `.part`, off the main thread, with progress.
    /// Returns true when `.part` is now the whole file.
    private func merge(_ part: URL) async throws -> Bool {
        try await RangedDownload.mergePending(part) { have, total in
            Task { @MainActor in
                Installer.shared.received = have
                if total > 0 { Installer.shared.expected = total }
            }
        }
    }


    // MARK: The new machine

    private func prepare(name: String, ramMB: Int, rom: URL) throws -> VirtualMac {
        // A new machine identity, as VZMacMachineIdentifier makes one: a random ECID.
        let ecid = UInt64.random(in: 1 << 40 ..< 1 << 62)
        var mac = VirtualMac(name: name, ecid: ecid, seed: 0, ramMB: ramMB, diskBytes: 64 << 30)
        (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
        let fm = FileManager.default
        try fm.createDirectory(at: mac.directory, withIntermediateDirectories: true)
        Machines.excludeFromBackup(Machines.root)
        try? fm.removeItem(at: mac.rom)
        try fm.copyItem(at: rom, to: mac.rom)
        guard fm.createFile(atPath: mac.disk.path, contents: nil) else { throw message(L10n.t("Cannot create the disk.")) }
        let h = try FileHandle(forWritingTo: mac.disk)
        try h.truncate(atOffset: UInt64(64) << 30) // sparse: blocks are only used as macOS writes them
        try h.close()
        guard henge_make_aux(mac.aux.path) == 0 else { throw message(L10n.t("Cannot create the auxiliary storage.")) }
        let info: [String: Any] = ["name": name, "ecid": ecid, "seed": 0, "ramMB": ramMB]
        try JSONSerialization.data(withJSONObject: info).write(to: mac.directory.appendingPathComponent("machine.json"))
        mac.diskBytes = 64 << 30
        HengeLog.log("install", "new machine \(name): ECID \(ecid), 64 GB disk")
        return mac
    }

    // MARK: The restore

    private func install(_ mac: VirtualMac, ipsw: URL, cpus: Int) async throws {
        guard JITBootstrap.ready else { throw message(L10n.t("Turn on JIT first: the installer runs the Mac's own restore system, which needs it.")) }
        // The restore needs 2 GB, whatever the Mac is set to use afterwards, and gets at most 4 GB: the restore system
        // caches the ~15 GB it writes, so it fills all the memory it is given, and 10 GB of a 12 GB iPhone's RAM in use
        // (it is outside Henge's footprint, so iOS does not stop it) stalls the whole phone two thirds of the way through.
        var restoring = mac
        restoring.ramMB = min(max(mac.ramMB, 2048), 4096)
        let ram = GuestMemory.prepare(restoring)
        guard ram >= 2048 else { throw message(L10n.t("Installing needs a few more GB of free storage for the Mac's memory.")) }
        setenv("HV_WRITE_CACHE", "0", 1) // the ~15 GB the restore writes goes straight to storage (host/disk.c); this process runs no other Mac
        let work = mac.directory.appendingPathComponent("restore", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: 256)
        let rc = henge_vm_install(mac.rom.path, mac.disk.path, mac.aux.path, mac.ecid, ipsw.path, work.path, ram, Int32(cpus),
                                  &buffer, buffer.count)
        if rc != 0 { throw message(String(cString: buffer)) }
        while true {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            step = Int(henge_install_step())
            stepProgress = henge_install_progress()
            if step == 100 { break }
            if step == 101 { throw message(L10n.t("The restore failed. The log (Settings, or Documents/henge.log) says why.")) }
            if henge_vm_state() == 2 && step < 100 {
                // The restore ends with the machine restarting, and idevicerestore finishes a
                // little after; a stop with no result after that is a failure.
                for _ in 0..<90 where henge_install_step() < 100 { try await Task.sleep(nanoseconds: 1_000_000_000) }
                if henge_install_step() == 100 { break }
                throw message(L10n.t("The machine stopped during the restore (\(String(cString: henge_vm_exit_reason())))."))
            }
        }
        // In the list before anything else: stopping the restore system can take a while, and if Henge is
        // stopped meanwhile (the phone locked) a finished Mac must not be left on the disk unlisted.
        try? (mac.osName ?? "").write(to: mac.directory.appendingPathComponent(Machines.installedMarker), atomically: true, encoding: .utf8)
        Machines.shared.add(mac)
        HengeLog.log("install", "\(mac.name): restore finished, added to the Macs")
        if henge_vm_state() == 1 { henge_vm_stop() }
        try? FileManager.default.removeItem(at: work)
    }

    static func stepName(_ step: Int) -> String {
        switch step {
        case 0: return L10n.t("Finding the Mac")
        case 1: return L10n.t("Starting the installer")
        case 2: return L10n.t("Writing macOS")
        case 3: return L10n.t("Checking macOS")
        case 4: return L10n.t("Installing firmware")
        case 6, 7: return L10n.t("Installing system files")
        default: return L10n.t("Installing")
        }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 2, userInfo: [NSLocalizedDescriptionKey: text])
    }
}


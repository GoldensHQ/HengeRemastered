import Foundation

/// Engine settings, without a rebuild. Defaults below, then the Performance settings,
/// then Documents/henge-env.txt (KEY=VALUE per line, # comments; {Documents} in a value is that folder) overrides them all.
/// Applied at launch and again before each Mac starts, so changes need no relaunch.
enum EngineTuning {
    static let refreshKey = "henge.perf.hz"
    static let superblocksKey = "henge.perf.superblocks"
    static let wfiSpinKey = "henge.perf.wfiSpin"
    static let fastFlushKey = "henge.perf.fastFlush"
    static let fastmemKey = "henge.perf.fastmem"
    static let lateSwitchFlushKey = "henge.perf.lateSwitchFlush"
    /* Diagnostic gates. These were env-only (Documents/henge-env.txt), which a
       device without that file could not reach. They are Settings switches now. */
    static let fastmemTraceKey = "henge.perf.fastmemTrace"
    static let fastmemPickKey = "henge.perf.fastmemPick"
    static let warmReclaimKey = "henge.perf.warmReclaim"
    static let bootFastKey = "henge.perf.bootFast"
    static let fastmemRecoverKey = "henge.perf.fastmemRecover"
    /* The display's refresh event (HV_PVG_VBLANK): macOS asks for it while
       something waits on the display's timing, and a dynamic wallpaper stops
       updating without it. The engine reads it once, so it needs Henge to be
       quit and reopened. */
    static let pvgVblankKey = "henge.perf.pvgVblank"
    /* Check exit_req on every exit, not only on the checked edges (a loop's
       backward branch and the exits that synchronise). A CPU running a long
       forward chain then misses a TLBI request for as long as the chain runs,
       and the CPU that posted it waits: the device log 2026-11-11: 57.9% of a
       CPU's time in "tlbi acks" waits with five apps open. */
    static let exitChecksKey = "henge.perf.exitChecks"

    static let defaults: [String: String] = [
        // 60, not 120: every frame macOS draws is emulated and replayed, so 120 Hz
        // halves the CPU left for apps for animation few will notice.
        "HV_HZ": "60",         // the refresh rate macOS is told its display has
        "HV_WFI_SPIN": "0",    // microseconds an idle CPU watches for work before sleeping
        "HV_FLUSH": "2",       // disk flush: F_BARRIERFSYNC, ordered but without a full fsync
        "HV_STATS": "10",      // seconds between engine stats lines in the log; 0 = off
        // No HV_SWITCH_FLUSH here: upstream turned it off by default (d0dcfd0) after a
        // checked skip on the phone found a kept user entry out of date. Setting it
        // here would re-enable a known guest-memory correctness problem. The
        // "Late switch flush" setting below is the only way to opt in (=3).
    ]

    static func apply() {
        var env = defaults
        let d = UserDefaults.standard
        if [30, 120].contains(d.integer(forKey: refreshKey)) { env["HV_HZ"] = String(d.integer(forKey: refreshKey)) }
        if d.bool(forKey: superblocksKey) { env["HV_SUPERBLOCKS"] = "1" } else { unsetenv("HV_SUPERBLOCKS") }
        if d.bool(forKey: wfiSpinKey) { env["HV_WFI_SPIN"] = "50" }
        if d.object(forKey: fastFlushKey) as? Bool == false { env["HV_FLUSH"] = "0" }
        if d.bool(forKey: fastmemKey) { env["HV_FASTMEM"] = "1" }
        if d.bool(forKey: lateSwitchFlushKey) { env["HV_SWITCH_FLUSH"] = "3" }
        /* The engine caches each of these on first use, so a switch needs Henge
           to be quit and reopened, not just another Mac start. Unset on off so
           turning one off cannot leave the old value in the process env.
           Fastmem trace defaults ON: it is what makes the hit% counter mean
           anything, and this build is for measuring. Turn it off afterwards. */
        if d.object(forKey: fastmemTraceKey) as? Bool ?? true { env["HV_FASTMEM_TRACE"] = "1" } else { unsetenv("HV_FASTMEM_TRACE") }
        if d.bool(forKey: fastmemPickKey) { env["HV_FASTMEM_PICK"] = "4096" } else { unsetenv("HV_FASTMEM_PICK") }
        if d.bool(forKey: warmReclaimKey) { env["HV_WARM_RECLAIM"] = "1" } else { unsetenv("HV_WARM_RECLAIM") }
        if d.bool(forKey: bootFastKey) { env["HV_BOOT_FAST"] = "1" } else { unsetenv("HV_BOOT_FAST") }
        if d.bool(forKey: fastmemRecoverKey) { env["HV_FASTMEM_RECOVER"] = "1" } else { unsetenv("HV_FASTMEM_RECOVER") }
        if d.bool(forKey: pvgVblankKey) { env["HV_PVG_VBLANK"] = "1" } else { unsetenv("HV_PVG_VBLANK") }
        if d.bool(forKey: exitChecksKey) { env["HV_EXIT_CHECKS"] = "1" } else { unsetenv("HV_EXIT_CHECKS") }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // GPU command trace: on while Documents/trace-on exists (it is checked every frame, so it can be toggled live).
        env["HV_PVG_TRACE_FILE"] = docs.appendingPathComponent("trace-on").path
        let url = docs.appendingPathComponent("henge-env.txt")
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
                // {Documents} stands for this folder: its absolute path changes when Henge is reinstalled.
                env[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] = String(line[line.index(after: eq)...])
                    .trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "{Documents}", with: docs.path)
            }
        }
        for (k, v) in env.sorted(by: { $0.key < $1.key }) {
            setenv(k, v, 1)
            HengeLog.log("tuning", "\(k)=\(v)")
        }
    }
}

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
    /* The translator's out-of-line window check (about twenty words in every
       memory access's slow path). The C side serves the same window without
       it, so turning it off keeps the walks away and makes the code a third
       smaller -- on the iPad the window covered a region the guest hardly
       used, so the checks were code for nothing. */
    static let fastmemJitKey = "henge.perf.fastmemJit"
    /* The memory slow path (the exact recheck, the TLB refill and the helper
       call) as one copy in the host instead of one per access. Each access's
       cold site is eight words instead of fifteen, so the blocks are a few
       percent smaller; the slow path itself is a little longer. */
    static let sharedSlowKey = "henge.perf.sharedSlow"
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
    static let exitChecksKey = "henge.perf.exitChecks"  /* no longer applied: see check_exits_always() */
    /* Upstream 061b250: a CPU waiting for TLBI acknowledgements sleeps after a
       short spin instead of spinning and yielding, "so a host core is free for
       the CPU it waits on: the phone has two fast cores for three guest CPUs".
       It was env-only and off, so no device build ever used it; the device log
       showed 11-21% of a CPU in "tlbi acks" waits with five apps open. */
    static let syncWaitKey = "henge.perf.syncWait"
    /* The guest's CPUs are what the user waits on, but iOS readily parks
       default-QoS threads on the efficiency cores, and every shareable TLBI
       has to reach (and be acknowledged by) every other CPU. Capping at 3 and
       running at interactive QoS is what the Mac runner already does by
       default ("3 boots as fast as 4 on a 2+4-core Mac"). One switch, so a
       full 6-CPU / default-QoS run is one tap away for A/B. */
    static let guestSchedulingKey = "henge.perf.guestScheduling"  /* no longer read: kept for old installs */
    /* 3 is the only count with device evidence: TLBI waits collapsed (acks
       15% -> 2.7%, kicks 56% -> 11%, >1 ms waits 21/s -> 1/s) and WindowServer
       felt quicker, while the GPU frame rate did not regress (h19 6 CPUs:
       209 frames/10s; h21 3 CPUs: 224). The Mac runner's own default is 3
       ("3 boots as fast as 4 on a 2+4-core Mac"). The picker keeps 2/4/6
       available for loads that really do need the cores. */
    static let cpuCapKey = "henge.perf.cpuCap"
    static let interactiveQoSKey = "henge.perf.interactiveQoS"
    /* The exact recheck of a page's last bytes costs 6 words in the slow path
       of an UNALIGNED access only (translate.c: the aligned ones never took
       that path). macOS's accesses are almost all aligned, so switching this
       on changes nothing measurable -- the 2026-11-12 device log showed the
       same "code words" with it on and off. The lever that does work is the
       code cache size, which decides how often the region fills and flushes
       (a flush drops every translation and they all have to be made again). */
    static let smallerBlocksKey = "henge.perf.smallerBlocks"
    /* When the guest switches address space, the old one's TLB entries are put
       aside so that coming back is fast. The stash holds 64 address spaces (a
       browser with a few apps open has dozens of processes, each with its own),
       so a process that is switched out finds its entries again when it comes
       back; with the eight it had, it had lost them to another process and had
       to walk the page tables again for every page it touched. At boot the
       guest spawns short-lived processes and threads (the media analysis
       daemon, the clock widget) whose entries are never used again: the device
       log had 8000 switches a second carrying 182 entries each, over a million
       copies a second for nothing. This drops them instead, at the price of
       refilling the TLB when a process does come back. Off by default; quit
       and reopen Henge after switching. */
    static let noStashKey = "henge.perf.noStash"

    static let defaults: [String: String] = [
        // 60, not 120: every frame macOS draws is emulated and replayed, so 120 Hz
        // halves the CPU left for apps for animation few will notice.
        "HV_HZ": "60",         // the refresh rate macOS is told its display has
        "HV_WFI_SPIN": "0",    // microseconds an idle CPU watches for work before sleeping
        "HV_FLUSH": "2",       // disk flush: F_BARRIERFSYNC, ordered but without a full fsync
        "HV_STATS": "10",      // seconds between engine stats lines in the log; 0 = off
        // Explicit so the log says what the JIT is doing. check_exits_always()
        // only turns the per-exit check on for a value above 1; a leftover
        // HV_EXIT_CHECKS=1 in henge-env.txt therefore stays off.
        "HV_EXIT_CHECKS": "0",
        "HV_SYNC_WAIT": "1",   // sleep while waiting for TLBI acks, leaving the host core to the CPU being waited on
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
        /* Off has to be written explicitly as "0": the engine's own default is
           ON, and a previous "on" left HV_FASTMEM=1 in this process's
           environment (apply() only setenv()s the keys in env, it never clears
           old ones). Just skipping the key -- what this did before -- left the
           switch unable to turn fastmem off: the log's second tuning block
           showed no HV_FASTMEM while the engine still logged "fastmem:
           ENABLED ... sites=3331". On writes "1" for the same reason, so a
           value left over from a previous "off" cannot keep it off. */
        env["HV_FASTMEM"] = d.bool(forKey: fastmemKey) ? "1" : "0"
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
        /* No HV_EXIT_CHECKS here: the A/B (2026-11-11) found no gain and it
           makes every JIT exit emit two extra instructions. To force it for
           debugging, put HV_EXIT_CHECKS=2 in Documents/henge-env.txt. */
        unsetenv("HV_EXIT_CHECKS")
        /* HV_FASTMEM_JIT: the translator's out-of-line window check (about
           twenty words in every memory access's slow path). The C side serves
           the same window without it, so turning it off keeps the walks away
           and makes the code a fifth smaller. Written out explicitly ("1" or
           "0"), like HV_FASTMEM: the engine's default is on, and a value left
           in the process's environment from an earlier Mac start would
           otherwise keep it off (apply() only sets what it has). The switch's
           default is off: the check was a fifth of the code and the window it
           serves covered a region the guest hardly used (the device log:
           20.5 host words a guest instruction with the check, 15.9 without).
           Documents/henge-env.txt (read below) still wins. */
        env["HV_FASTMEM_JIT"] = (d.object(forKey: fastmemJitKey) as? Bool ?? false) ? "1" : "0"
        /* HV_INLINE_SLOW: 1 (the engine's default) keeps the memory slow path
           in the code, 0 makes it one shared copy in the host. Written out
           explicitly ("1" or "0"), like HV_FASTMEM_JIT: the engine reads it
           when the machine starts, so a value left in the process's
           environment from an earlier Mac start would otherwise keep the old
           choice. The switch's default is off (the inline path). */
        env["HV_INLINE_SLOW"] = (d.object(forKey: sharedSlowKey) as? Bool ?? false) ? "0" : "1"
        /* Off has to be set explicitly: the engine's own default is now 1, so
           merely unsetting the variable would leave this on. And on has to
           unset it: the variable stays in the process's environment from the
           last time it was off, and the engine reads it when the machine
           starts, so without this the switch could only be turned off. */
        if d.object(forKey: syncWaitKey) as? Bool == false { env["HV_SYNC_WAIT"] = "0" } else { unsetenv("HV_SYNC_WAIT") }
        /* The translation layer's 60 GB of fixed high-address reservations are
           only needed when a Mac app actually runs (henge_ios_take_high_room).
           Held from launch they fragment the address space and starve guest
           RAM -- the 2026-11-12 log: largest mapping 16896 -> 1536 MB, the Mac
           could not start. Turning this on needs Henge quit and reopened, since
           the JIT prewarm that takes them happens once at launch. */
        if d.bool(forKey: MacAppsFeature.key) { env["HV_TL_HIGH_ROOM"] = "1" } else { unsetenv("HV_TL_HIGH_ROOM") }
        /* 6 means uncapped (the machine's own setting), so pass 0. QoS is a
           separate switch: four interactive threads can fight over the two
           performance cores, so it needs to be A/B'd on its own. */
        let cap = d.object(forKey: cpuCapKey) as? Int ?? 4
        env["HV_CPU_CAP"] = cap >= 6 ? "0" : String(max(1, min(6, cap)))
        env["HV_QOS"] = (d.object(forKey: interactiveQoSKey) as? Bool ?? true) ? "ui" : "init"
        /* HV_RECHECK=1 is the engine's default (the exact recheck); 0 drops it. */
        if d.bool(forKey: smallerBlocksKey) { env["HV_RECHECK"] = "0" } else { unsetenv("HV_RECHECK") }
        if d.bool(forKey: noStashKey) { env["HV_NO_STASH"] = "1" } else { unsetenv("HV_NO_STASH") }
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

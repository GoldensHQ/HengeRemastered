import SwiftUI
import UniformTypeIdentifiers

/// Download macOS (or use a copy already on this device) and install it on a new Mac.
struct InstallView: View {
    let openStorage: () -> Void
    @ObservedObject private var installer = Installer.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var availableSpace = Installer.availableSpace
    @State private var jitReady = JITBootstrap.ready
    @StateObject private var display = DisplayRouter()
    @State private var release = MacOSRelease.all.first(where: { Installer.downloadReady($0) }) ?? MacOSRelease.recommended
    @State private var name = "Mac"
    @State private var ramGB = Device.suggestedRAMGB
    @State private var deleteAfter = false
    @State private var refresh = 0 // redraws the list when a download is deleted
    @State private var details = false
    @State private var stageStarted = Date()
    @State private var stageSeen = -1
    @State private var confirmDeleteDownload: MacOSRelease?
    @AppStorage("henge.cpus") private var cpus = 4
    @State private var customIPSW: URL?
    @State private var pickingIPSW = false
    @State private var customError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    switch installer.phase {
                    case .idle: chooser
                    case .checking:
                        ProgressView("Preparing to install macOS…")
                            .padding(20)
                    case .downloading, .preparing, .installing: progress
                    case .done(let text): finished(text)
                    case .paused(let text): paused(text)
                    case .failed(let text): failed(text)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .deskColumn()
            }
            .background(Desk.page)
            .navigationTitle(installer.busy ? "Installing" : "Install macOS")
            .task {
                while !Task.isCancelled { // the region may be claimed after a hand-off to StikDebug
                    jitReady = JITBootstrap.ready
                    availableSpace = Installer.availableSpace
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    // MARK: Choosing

    @ViewBuilder private var chooser: some View {
        DeskHeading("Version", symbol: "apple.logo")
        VStack(spacing: 0) {
            ForEach(MacOSRelease.all) { r in
                HStack(spacing: 0) {
                    Button { release = r } label: { versionRow(r) }
                        .buttonStyle(.plain)
                    if (Installer.haveImage(r) || Installer.partSize(r) != nil) && !installer.busy { // restore images are 15-25 GB: deleting one should be easy to find
                        Button { confirmDeleteDownload = r } label: {
                            DeskGlyph(systemName: "trash.fill", tint: Desk.bad.opacity(0.85), size: 28, symbolSize: 12)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete the \(r.name) download")
                        .padding(.trailing, 6)
                    }
                }
                    .contextMenu {
                        if Installer.haveImage(r) || Installer.partSize(r) != nil {
                            Button("Delete Download", role: .destructive) { confirmDeleteDownload = r }
                        }
                    }
                if r.id != MacOSRelease.all.last?.id { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Button {
                if customIPSW == nil { pickingIPSW = true }
                else { customIPSW = nil }
            } label: {
                HStack(spacing: 12) {
                    DeskGlyph(systemName: "doc.badge.gearshape", tint: Color(red: 0.45, green: 0.5, blue: 0.6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Custom IPSW…").font(.system(size: 16, weight: .medium)).foregroundStyle(Desk.text)
                        if let url = customIPSW {
                            Text(url.lastPathComponent).font(.system(size: 13)).foregroundStyle(Desk.good)
                        } else {
                            Text("Pick a .ipsw already on this \(Device.name)").font(.system(size: 13)).foregroundStyle(Desk.dim)
                        }
                    }
                    Spacer()
                    if customIPSW != nil {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Desk.accentLight)
                            .symbolRenderingMode(.hierarchical)
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .deskCard()
        .fileImporter(isPresented: $pickingIPSW, allowedContentTypes: ipswTypes) { result in
            switch result {
            case .success(let url):
                guard url.pathExtension.lowercased() == "ipsw" else {
                    customError = L10n.t("That file is not an .ipsw restore image.")
                    return
                }
                customError = nil
                customIPSW = url
            case .failure(let error):
                customError = error.localizedDescription
            }
        }
        .id(refresh)
        .confirmationDialog("Delete this download?", isPresented: Binding(get: { confirmDeleteDownload != nil }, set: { if !$0 { confirmDeleteDownload = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Download", role: .destructive) {
                if let r = confirmDeleteDownload { Installer.deleteImage(r) }
                refresh += 1
                availableSpace = Installer.availableSpace
            }
        }

        if customIPSW != nil {
            Text("The IPSW must be a UniversalMac restore image (for virtual Macs); a device IPSW will not restore.")
                .font(.system(size: 13)).foregroundStyle(Desk.dim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 8)
        }
        if let customError {
            Text(customError).font(.system(size: 13)).foregroundStyle(Desk.bad)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 8)
        }

        DeskHeading("New Mac", symbol: "macwindow.badge.plus")
        VStack(spacing: 0) {
            TextField("Name", text: $name)
                .font(.system(size: 16))
                .padding(.horizontal, 17)
                .padding(.vertical, 14)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Stepper(value: $ramGB, in: Device.memoryChoices) {
                HStack {
                    Text("Memory").font(.system(size: 16))
                    Spacer()
                    Text("\(ramGB) GB").font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            if let note = Device.memoryNote(ramGB) {
                Text(note)
                    .font(.system(size: 13))
                    .foregroundStyle(Desk.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 17)
                    .padding(.bottom, 10)
            }
            if customIPSW == nil {
                Rectangle().fill(Desk.hairline).frame(height: 0.5)
                Toggle("Delete the download after", isOn: $deleteAfter)
                    .font(.system(size: 16))
                    .padding(.horizontal, 17)
                    .padding(.vertical, 10)
            }
        }
        .deskCard()

        preflight

        Button(customIPSW == nil ? installTitle : L10n.t("Install from IPSW")) {
            if let ipsw = customIPSW {
                installer.startCustom(ipsw: ipsw, name: name.isEmpty ? "Mac" : name, ramMB: ramGB * 1024, cpus: cpus)
            } else {
                installer.start(release, name: name.isEmpty ? "Mac" : name, ramMB: ramGB * 1024, cpus: cpus, keepImage: !deleteAfter)
            }
        }
        .buttonStyle(DeskButtonStyle(enabled: canInstall))
        .disabled(!canInstall)
        .padding(.top, 16)

        Text("Keep Henge open and the device plugged in during installation.")
            .font(.system(size: 13))
            .foregroundStyle(Desk.dim)
            .multilineTextAlignment(.center)
            .padding(.top, 10)
    }

    private var requiredSpace: Int64 {
        customIPSW == nil ? Installer.spaceNeeded(release) : Installer.newMacBytes
    }

    private var canInstall: Bool {
        jitReady && !Device.chipTooOld && (availableSpace.map { $0 >= requiredSpace } ?? true)
    }

    private func storageText(_ bytes: Int64) -> String {
        ByteText.string(UInt64(max(bytes, 0)))
    }

    @ViewBuilder private var preflight: some View {
        DeskHeading("Before You Install", symbol: "checklist")
        VStack(alignment: .leading, spacing: 10) {
            if Device.chipTooOld {
                Text(Device.chipTooOldText).foregroundStyle(Desk.bad)
            }
            Label {
                if let free = availableSpace {
                    Text("About \(storageText(requiredSpace)) needed · \(storageText(free)) free")
                        .foregroundStyle(free < requiredSpace ? Desk.bad : Desk.text)
                } else {
                    Text("About \(storageText(requiredSpace)) needed")
                }
            } icon: {
                Image(systemName: "internaldrive")
            }

            if customIPSW == nil, Installer.haveImage(release) {
                Text("The restore image is already downloaded.")
                    .foregroundStyle(Desk.dim)
            }
            if let free = availableSpace, free < requiredSpace {
                Text("Free up about \(storageText(requiredSpace - free)) to continue.")
                    .foregroundStyle(Desk.bad)
                Button("Manage Storage", systemImage: "internaldrive", action: openStorage)
                if !Device.chipTooOld {
                    ForEach(MacOSRelease.all.filter { $0 != release && Installer.spaceNeeded($0) < requiredSpace }
                        .sorted { Installer.spaceNeeded($0) < Installer.spaceNeeded($1) }.prefix(2)) { alternative in
                        let needed = Installer.spaceNeeded(alternative)
                        Button {
                            customIPSW = nil
                            customError = nil
                            release = alternative
                        } label: {
                            Label("\(alternative.name) · about \(storageText(needed)) needed", systemImage: "arrow.right.circle")
                        }
                    }
                }
            }

            Divider()
            Label {
                if jitReady { Text("JIT ready") } else { Text("JIT required") }
            } icon: {
                Image(systemName: jitReady ? "checkmark.circle.fill" : "bolt.fill")
                    .foregroundStyle(jitReady ? Desk.good : Desk.warn)
            }
            if !jitReady && !Device.chipTooOld {
                Text(JITBootstrap.lastFailure ?? jit.automaticDescription)
                    .foregroundStyle(Desk.dim)
                Button("Turn On JIT") { jit.enable() }
                    .fontWeight(.semibold)
            }
        }
        .font(.subheadline)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .deskCard()
    }

    private var installTitle: String {
        if Installer.haveImage(release) { return L10n.t("Install") }
        if Installer.downloadReady(release) { return L10n.t("Continue Installation") }
        if Installer.partSize(release) != nil { return L10n.t("Resume Download") }
        return L10n.t("Download and Install")
    }

    private var ipswTypes: [UTType] {
        if let t = UTType(filenameExtension: "ipsw") { return [t] }
        return [.data]
    }

    private func versionRow(_ r: MacOSRelease) -> some View {
        HStack(spacing: 12) {
            Group {
                if let uiImage = UIImage(named: r.iconName) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 40, height: 40)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.9)))
                } else {
                    DeskGlyph(systemName: r.glyph, tint: r.glyphTint, size: 40, symbolSize: 18)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(r.name).font(.system(size: 16, weight: .medium)).foregroundStyle(Desk.text)
                if let size = Installer.imageSize(r) {
                    Text("Downloaded, \(ByteText.string(UInt64(size)))").font(.system(size: 13)).foregroundStyle(Desk.good)
                } else if Installer.downloadReady(r), let part = Installer.partSize(r) {
                    Text("Downloaded, \(ByteText.string(UInt64(part)))").font(.system(size: 13)).foregroundStyle(Desk.good)
                } else if let part = Installer.partSize(r) {
                    Text("\(ByteText.string(UInt64(part))) of \(ByteText.string(UInt64(r.bytes))) downloaded: goes on from there")
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                } else {
                    Text("\(ByteText.string(UInt64(r.bytes))) download").font(.system(size: 13)).foregroundStyle(Desk.dim)
                }
                Text(r.note).font(.system(size: 13)).foregroundStyle(Desk.dim)
            }
            Spacer()
            if release == r {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Desk.accentLight)
                    .symbolRenderingMode(.hierarchical)
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    // MARK: Going

    private static var stages: [String] {
        [L10n.t("Download"), L10n.t("Start installer"), L10n.t("Write macOS"),
         L10n.t("Check macOS"), L10n.t("Finish")]
    }

    private var stage: Int {
        switch installer.phase {
        case .downloading: return 0
        case .preparing: return 1
        default:
            switch installer.step {
            case 0, 1: return 1
            case 2: return 2
            case 3: return 3
            default: return 4
            }
        }
    }

    private var fraction: Double {
        if case .downloading = installer.phase {
            return installer.expected > 0 ? Double(installer.received) / Double(installer.expected) : 0
        }
        return installer.stepProgress
    }

    /// From how this step has gone so far; nothing until there is enough to go on.
    private var timeLeft: String? {
        let elapsed = Date().timeIntervalSince(stageStarted)
        guard stageSeen == stage, fraction > 0.03, fraction < 1, elapsed > 10 else { return nil }
        let minutes = Int((elapsed / fraction * (1 - fraction) / 60).rounded(.up))
        return minutes <= 1 ? L10n.t("About a minute left in this step") : L10n.t("About \(minutes) minutes left in this step")
    }

    private var progressNote: String {
        let what = customIPSW?.deletingPathExtension().lastPathComponent ?? release.name
        if case .downloading = installer.phase {
            return L10n.t("\(what) on this \(Device.name). You can hide Henge while it downloads; keep it open for the install.")
        }
        return L10n.t("\(what) on this \(Device.name). Keep Henge open.")
    }

    @ViewBuilder private var progress: some View {
        Text(progressNote)
            .font(.system(size: 16))
            .foregroundStyle(Desk.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.bottom, 16)

        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 0) {
                Text("\(Int(fraction * 100))%")
                    .font(.system(size: 66, weight: .bold))
                    .monospacedDigit()
                Text(timeLeft ?? L10n.t("Step \(stage + 1) of \(Self.stages.count)"))
                    .font(.system(size: 15))
                    .foregroundStyle(Desk.dim)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                DeskBar(fraction: fraction, height: 11)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .deskCard(radius: 30)
        }
        .onChange(of: stage) { value in
            stageSeen = value
            stageStarted = Date()
        }
        .onAppear {
            stageSeen = stage
            stageStarted = Date()
        }

        DeskHeading("Steps")
        VStack(spacing: 0) {
            ForEach(Array(Self.stages.enumerated()), id: \.offset) { i, title in
                HStack {
                    Text(title)
                        .font(.system(size: 16, weight: i == stage ? .semibold : .regular))
                        .foregroundStyle(i > stage ? Desk.faint : Desk.text)
                    Spacer()
                    if i < stage {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Desk.good)
                    } else if i == stage {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
                if i < Self.stages.count - 1 { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
        }
        .deskCard()

        Button(details ? "Hide details" : "Show details") { withAnimation { details.toggle() } }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Desk.accentLight)
            .padding(.top, 14)
        if details {
            VStack(spacing: 12) {
                if case .installing = installer.phase {
                    BootDisplay(display: display, role: .device)
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                LogTail()
            }
            .padding(14)
            .deskCard()
            .padding(.top, 10)
        }
    }

    private func finished(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(Desk.good).padding(.top, 8)
            Text("Installed").font(.system(size: 24, weight: .bold))
            Text(text).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .deskCard(radius: 30)
        .padding(.top, 8)
    }

    private func paused(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 54)).foregroundStyle(Desk.accentLight).padding(.top, 8)
            Text("Downloaded").font(.system(size: 24, weight: .bold))
            Text(text).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
            Button("Continue") { installer.reset() }.buttonStyle(DeskButtonStyle()).padding(.top, 6)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .deskCard(radius: 30)
        .padding(.top, 8)
    }

    @ViewBuilder private func failed(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("It did not work").font(.system(size: 22, weight: .bold))
            Text(text).font(.system(size: 15))
            Text("Quit Henge (swipe it away) and open it again before trying again: only one Mac can start per launch.")
                .font(.system(size: 13)).foregroundStyle(Desk.dim)
            Button("Back") { installer.reset() }.buttonStyle(DeskButtonStyle()).padding(.top, 6)
        }
        .padding(18)
        .deskCard(radius: 30)
        .padding(.top, 8)
        DeskHeading("Log")
        LogTail().padding(14).frame(maxWidth: .infinity, alignment: .leading).deskCard()
    }
}

/// The last lines of Henge's log.
private struct LogTail: View {
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                lines = Array(HengeLog.recentLines(14))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

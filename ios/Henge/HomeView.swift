import SwiftUI
import UniformTypeIdentifiers

/// Your Mac as you left it, and one big button.
struct HomeView: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var installer = Installer.shared
    @Binding var running: VirtualMac?
    @Binding var tab: RootView.Tab
    var sessionNamespace: Namespace.ID
    var sessionActive = false
    @State private var picking = false
    @State private var jitReady = JITBootstrap.ready
    @State private var chosen: UUID?
    @State private var showMacApps = false
    @State private var jitJustOn = false
    @AppStorage(MacAppsFeature.key) private var macApps = false

    /// The Mac on show: the one picked, or the one used last.
    private var mac: VirtualMac? {
        if let chosen, let mac = machines.all.first(where: { $0.id == chosen }) { return mac }
        return machines.all.max { ($0.lastUsed ?? $0.added) < ($1.lastUsed ?? $1.added) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    notices
                    if !jitReady {
                        JITNeededBanner(note: shortJITReason, turnOn: { jit.enable() })
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .move(edge: .top)),
                                removal: .opacity.combined(with: .scale(scale: 0.96))
                            ))
                    }
                    if let mac {
                        MacHero(mac: mac, jitReady: jitReady, jitJustOn: jitJustOn,
                                sessionNamespace: sessionNamespace,
                                sessionActive: sessionActive,
                                start: {
                                    DeskMotion.softImpact()
                                    withAnimation(DeskMotion.session) { running = mac }
                                },
                                jitReason: jitReady ? nil : shortJITReason)
                        others(besides: mac)
                    } else {
                        firstMac
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .deskColumn()
                .animation(DeskMotion.jit, value: jitReady)
            }
            .background(Desk.page)
            .navigationTitle("Henge")
            .navigationDestination(for: VirtualMac.self) { MacSettingsView(mac: $0, sessionActive: sessionActive) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { tab = .install } label: {
                            Label("Install macOS…", systemImage: "arrow.down.circle")
                        }
                        Button { picking = true } label: {
                            Label("Bring in a Mac from a computer…", systemImage: "square.and.arrow.down")
                        }
                        if macApps {
                            Button { showMacApps = true } label: {
                                Label("Mac Apps…", systemImage: "shippingbox")
                            }
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Desk.accentLight)
                    }
                    .accessibilityLabel("Add a Mac")
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                if case let .success(url) = result { machines.importFolder(url) }
            }
            .sheet(isPresented: $showMacApps) { MacAppsView() }
            .task {
                while !Task.isCancelled { // the region may be claimed after a hand-off to StikDebug
                    let ready = JITBootstrap.ready
                    if ready && !jitReady {
                        withAnimation(DeskMotion.jit) {
                            jitReady = true
                            jitJustOn = true
                        }
                        DeskMotion.mediumImpact()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            withAnimation(DeskMotion.jit) { jitJustOn = false }
                        }
                    } else if ready != jitReady {
                        withAnimation(DeskMotion.jit) { jitReady = ready }
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    /// One line for the home banner / disabled Start — not the full setup prose.
    private var shortJITReason: String {
        if let failure = JITBootstrap.lastFailure, !failure.isEmpty {
            // Keep the banner short: first sentence or ~80 chars.
            let first = failure.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? failure
            return first.count > 90 ? String(first.prefix(87)) + "…" : first
        }
        return jit.automaticDescription
    }

    @ViewBuilder private var notices: some View {
        if Device.chipTooOld {
            NoticeRow(symbol: "exclamationmark.triangle.fill", text: Device.chipTooOldText, tint: Desk.bad)
        }
        if installer.busy {
            Button { tab = .install } label: {
                NoticeRow(symbol: "arrow.down.circle.fill", text: L10n.t("Installing \(installer.machineName)…"), trailing: L10n.t("See"))
            }
        }
        if let name = machines.importing {
            NoticeRow(symbol: "square.and.arrow.down.fill",
                      text: machines.unpacked > 0 ? String(format: L10n.t("Unpacking %@'s disk… %.0f%%"), name, machines.unpacked * 100) : L10n.t("Bringing in \(name)…"))
        }
        if let error = machines.lastError {
            NoticeRow(symbol: "exclamationmark.triangle.fill", text: error, tint: Desk.bad)
        }
    }

    private var firstMac: some View {
        VStack(spacing: 18) {
            TimelineView(.animation(minimumInterval: 1 / 20, paused: sessionActive)) { timeline in
                let pulse = 0.55 + 0.12 * sin(timeline.date.timeIntervalSinceReferenceDate / 2.4)
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(red: 0.04, green: 0.06, blue: 0.18),
                            Color(red: 0.30, green: 0.10, blue: 0.63).opacity(0.85 + 0.15 * pulse)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    VStack(spacing: 14) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 56, weight: .ultraLight))
                            .foregroundStyle(.white.opacity(0.85 + 0.1 * pulse))
                            .symbolRenderingMode(.hierarchical)
                            .scaleEffect(0.98 + 0.02 * pulse)
                        Text("macOS on this \(Device.name)")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .padding(.vertical, 28)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))

            VStack(spacing: 8) {
                Text("No Mac yet")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Desk.text)
                Text("Install macOS here, or bring in a Mac you made on a computer.")
                    .font(.system(size: 15))
                    .foregroundStyle(Desk.dim)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                Button {
                    tab = .install
                } label: {
                    Label("Install macOS", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(DeskButtonStyle())
                Button {
                    picking = true
                } label: {
                    Label {
                        Text("Bring in a Mac")
                            .font(.system(size: 17, weight: .semibold))
                    } icon: {
                        Image(systemName: "square.and.arrow.down.fill")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .foregroundStyle(Desk.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Desk.raised, in: Capsule())
                    .overlay(Capsule().stroke(Desk.hairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .deskCard(radius: 30)
    }

    @ViewBuilder private func others(besides shown: VirtualMac) -> some View {
        let rest = machines.all.filter { $0.id != shown.id }
        if !rest.isEmpty {
            DeskHeading("Other Macs")
            VStack(spacing: 0) {
                ForEach(rest) { other in
                    Button { chosen = other.id } label: {
                        HStack(spacing: 12) {
                            DeskGlyph(systemName: "macwindow", tint: Desk.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(other.name).font(.system(size: 16, weight: .medium)).foregroundStyle(Desk.text)
                                Text(other.summary).font(.system(size: 13)).foregroundStyle(Desk.dim)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.faint)
                        }
                        .padding(.horizontal, 17)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    if other.id != rest.last?.id { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
                }
            }
            .deskCard()
        }
    }
}

/// Home banner: JIT is required before a Mac can run.
private struct JITNeededBanner: View {
    let note: String
    let turnOn: () -> Void

    var body: some View {
        Button(action: turnOn) {
            HStack(alignment: .center, spacing: 12) {
                DeskGlyph(systemName: "bolt.badge.automatic.fill", tint: Desk.warn, size: 34, symbolSize: 16)
                VStack(alignment: .leading, spacing: 4) {
                    Text("JIT needed to run a Mac")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Desk.text)
                    Text(note)
                        .font(.system(size: 13))
                        .foregroundStyle(Desk.dim)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Text("Set up")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Desk.accentLight)
            }
            .padding(14)
            .deskCard()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens JIT setup")
    }
}

extension VirtualMac {
    var bytesUsed: Int64 {
        Int64((try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }

    var lastUsedText: String {
        guard let lastUsed else { return L10n.t("Never") }
        if Calendar.current.isDateInToday(lastUsed) { return L10n.t("Today") }
        if Calendar.current.isDateInYesterday(lastUsed) { return L10n.t("Yesterday") }
        return lastUsed.formatted(.dateTime.month(.abbreviated).day())
    }

    var summary: String {
        var parts: [String] = []
        if let osName { parts.append(osName) }
        parts.append(L10n.t("\(ramMB / 1024) GB"))
        return parts.joined(separator: " · ")
    }
}

/// The picture of the Mac, its name, and Start.
private struct MacHero: View {
    let mac: VirtualMac
    let jitReady: Bool
    let jitJustOn: Bool
    var sessionNamespace: Namespace.ID
    var sessionActive = false
    let start: () -> Void
    let jitReason: String?
    @AppStorage("henge.cpus") private var cpus = 4

    private var canStart: Bool { jitReady }
    private var startTitle: String {
        if InstantResume.enabled && InstantResume.hasSave(for: mac) { return L10n.t("Resume") }
        return L10n.t("Start")
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationLink(value: mac) {
                VStack(spacing: 0) {
                    LivingMacPreview(
                        mac: mac,
                        matchedNamespace: sessionNamespace,
                        matchedID: DeskMotion.screenNamespace + "." + mac.id.uuidString,
                        paused: sessionActive
                    )
                    HStack(alignment: .firstTextBaseline) {
                        Text(mac.name)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(Desk.text)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Desk.faint)
                    }
                    .padding(.top, 16)
                    .padding(.horizontal, 5)
                    Text("\(mac.summary) · \(cpus) CPUs")
                        .font(.system(size: 15))
                        .foregroundStyle(Desk.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 5)
                        .padding(.top, 3)
                }
            }
            .buttonStyle(.plain)

            Button(action: start) {
                Label(startTitle, systemImage: "play.fill")
            }
            .buttonStyle(DeskButtonStyle(enabled: canStart))
            .disabled(!canStart)
            .scaleEffect(jitJustOn ? 1.03 : 1)
            .shadow(color: canStart ? Desk.accent.opacity(jitJustOn ? 0.45 : 0) : .clear, radius: jitJustOn ? 16 : 0)
            .animation(DeskMotion.jit, value: jitJustOn)
            .animation(DeskMotion.jit, value: canStart)
            .padding(.top, 16)

            if !canStart, let jitReason {
                Text(jitReason)
                    .font(.system(size: 13))
                    .foregroundStyle(Desk.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 5)
                    .padding(.top, 10)
                    .transition(.opacity)
            } else if jitReady {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Desk.good)
                        .frame(width: 7, height: 7)
                        .scaleEffect(jitJustOn ? 1.6 : 1)
                        .animation(DeskMotion.jit, value: jitJustOn)
                    Text("JIT on")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Desk.dim)
                    Spacer()
                }
                .padding(.horizontal, 5)
                .padding(.top, 12)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(14)
        .deskCard(radius: 30)
    }
}

struct NoticeRow: View {
    let symbol: String
    let text: String
    var trailing: String?
    var tint: Color = Desk.accentLight

    var body: some View {
        HStack(spacing: 12) {
            DeskGlyph(systemName: symbol, tint: tint)
            Text(text).font(.system(size: 15)).foregroundStyle(Desk.text).multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if let trailing { Text(trailing).font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.accentLight) }
        }
        .padding(14)
        .deskCard()
    }
}

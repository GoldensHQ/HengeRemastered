import SwiftUI

struct StorageView: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var installer = Installer.shared
    let sessionActive: Bool
    @State private var available = Installer.availableSpace
    @State private var selectedDownload: MacOSRelease?

    private var downloads: [(release: MacOSRelease, bytes: Int64)] {
        MacOSRelease.all.compactMap { release in
            guard let bytes = Installer.imageSize(release) ?? Installer.partSize(release) else { return nil }
            return (release, bytes)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let available {
                        Label("\(ByteText.string(UInt64(max(available, 0)))) free", systemImage: "internaldrive")
                    } else {
                        Text("Free space unavailable")
                    }
                }
                Section("Restore Images") {
                    if downloads.isEmpty {
                        Text("No restore images downloaded").foregroundStyle(.secondary)
                    }
                    ForEach(downloads, id: \.release.id) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.release.name)
                                Text(ByteText.string(UInt64(item.bytes)))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                selectedDownload = item.release
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete Download")
                            .disabled(installer.busy)
                        }
                    }
                }
                Section("Macs") {
                    if machines.all.isEmpty {
                        Text("No virtual Macs yet").foregroundStyle(.secondary)
                    }
                    ForEach(machines.all) { mac in
                        NavigationLink {
                            MacSnapshotsView(mac: mac, sessionActive: sessionActive)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: mac.name)
                                let disk = ByteText.string(UInt64(max(mac.bytesUsed, 0)))
                                Text("\(disk) on disk · Snapshots")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Storage")
            .confirmationDialog("Delete this download?", isPresented: Binding(
                get: { selectedDownload != nil },
                set: { if !$0 { selectedDownload = nil } }
            ), titleVisibility: .visible, presenting: selectedDownload) { release in
                Button("Delete Download", role: .destructive) {
                    guard !installer.busy else { return }
                    Installer.deleteImage(release)
                    available = Installer.availableSpace
                }
            }
            .task {
                while !Task.isCancelled {
                    available = Installer.availableSpace
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }
}

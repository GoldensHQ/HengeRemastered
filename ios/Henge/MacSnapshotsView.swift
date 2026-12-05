import Darwin
import SwiftUI

struct MacSnapshot: Identifiable, Codable {
    let id: UUID
    let name: String
    let date: Date

    static func folder(for id: UUID) -> URL {
        Machines.root.deletingLastPathComponent()
            .appendingPathComponent("Mac Snapshots", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func directory(for mac: VirtualMac) -> URL {
        Self.folder(for: mac.id).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func list(for mac: VirtualMac) throws -> [Self] {
        let root = folder(for: mac.id)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .map { try JSONDecoder().decode(Self.self, from: Data(contentsOf: $0.appendingPathComponent("snapshot.json"))) }
            .sorted { $0.date > $1.date }
    }

    func create(for mac: VirtualMac) throws {
        let destination = directory(for: mac)
        try stage(for: mac) { staging in
            try Self.cloneFiles(from: mac.directory, to: staging)
            try JSONEncoder().encode(self).write(to: staging.appendingPathComponent("snapshot.json"))
            try FileManager.default.moveItem(at: staging, to: destination)
        }
    }

    func restore(for mac: VirtualMac) throws {
        try stage(for: mac) { staging in
            try Self.cloneFiles(from: directory(for: mac), to: staging)
            // Swap both the disk and auxiliary storage together, even if the app exits mid-restore.
            guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, mac.directory.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    func delete(for mac: VirtualMac) throws {
        try FileManager.default.removeItem(at: directory(for: mac))
    }

    private func stage(for mac: VirtualMac, operation: (URL) throws -> Void) throws {
        let root = Self.folder(for: mac.id)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        Machines.excludeFromBackup(root.deletingLastPathComponent())
        let staging = root.appendingPathComponent(".staging", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try operation(staging)
    }

    private static func cloneFiles(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let required = ["disk.img", "auxiliary.bin", "AVPBooter.vmapple2.bin"]
        let optional = ["machine.json", Machines.installedMarker, "preview.jpg"]
        for name in required + optional {
            let input = source.appendingPathComponent(name)
            if optional.contains(name), !fm.fileExists(atPath: input.path) { continue }
            let output = destination.appendingPathComponent(name)
            guard clonefile(input.path, output.path, 0) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
}

struct MacSnapshotsView: View {
    let mac: VirtualMac
    let sessionActive: Bool
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var installer = Installer.shared
    @State private var snapshots: [MacSnapshot] = []
    @State private var creating = false
    @State private var name = ""
    @State private var restoring: MacSnapshot?
    @State private var deleting: MacSnapshot?
    @State private var problem: String?

    private var canEdit: Bool {
        let state = henge_vm_state()
        return !sessionActive && (state == 0 || state == 2) && !installer.busy && machines.exporting == nil
    }

    var body: some View {
        List {
            Section {
                Button {
                    name = ""
                    creating = true
                } label: {
                    Label("Create Snapshot", systemImage: "plus.circle")
                }
                .disabled(!canEdit)
            } footer: {
                Text("Shut down the Mac before taking or restoring a snapshot. Snapshots use more storage as the disk changes.")
            }
            if snapshots.isEmpty {
                Text("No snapshots yet").foregroundStyle(.secondary)
            }
            ForEach(snapshots) { snapshot in
                Menu {
                    Button("Restore Snapshot", systemImage: "arrow.counterclockwise") { restoring = snapshot }
                        .disabled(!canEdit)
                    Button("Delete Snapshot", systemImage: "trash", role: .destructive) { deleting = snapshot }
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: snapshot.name)
                        Text(snapshot.date, format: .dateTime.year().month().day().hour().minute())
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Snapshots")
        .onAppear { perform { } }
        .alert("Create Snapshot", isPresented: $creating) {
            TextField("Snapshot name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                guard canEdit else { return }
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let snapshot = MacSnapshot(id: UUID(), name: title.isEmpty ? L10n.t("Snapshot") : title, date: Date())
                perform { try snapshot.create(for: mac) }
            }
        }
        .confirmationDialog("Restore Snapshot", isPresented: presenting($restoring), titleVisibility: .visible, presenting: restoring) { snapshot in
            Button("Restore", role: .destructive) {
                guard canEdit else { return }
                perform { try snapshot.restore(for: mac) }
            }
        } message: { _ in
            Text("Changes made in the Mac after this snapshot will be lost. Any saved resume session will be discarded.")
        }
        .confirmationDialog("Delete Snapshot", isPresented: presenting($deleting), titleVisibility: .visible, presenting: deleting) { snapshot in
            Button("Delete", role: .destructive) { perform { try snapshot.delete(for: mac) } }
        }
        .alert("Snapshot Error", isPresented: presenting($problem), presenting: problem) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
    }

    private func presenting<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            snapshots = try MacSnapshot.list(for: mac)
        } catch {
            problem = error.localizedDescription
        }
    }
}

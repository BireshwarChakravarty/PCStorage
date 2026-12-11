import AppKit
import PCStorageCore
import SwiftUI

/// The panel that opens from the menu bar icon.
struct MenuView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if model.config.isConfigured {
                if model.config.shares.isEmpty {
                    Text("No drives chosen yet. Open Settings and click “Find Drives”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(model.config.enabledShares) { share in
                        ShareRow(model: model, name: share.name)
                    }
                }
            } else {
                Text("Connect your Windows PC to use its drives as storage for this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Set Up…") { Windows.showSettings(model: model) }
                    .buttonStyle(.borderedProminent)
            }

            if let message = model.message {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { model.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                }
            }

            if model.config.autoMoveDownloads, let last = model.downloadLog.first {
                Label(last, systemImage: "arrow.down.circle")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            Divider()
            actions
        }
        .padding(12)
        .frame(width: 340)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.statusSymbol)
                .font(.title2)
                .foregroundStyle(model.connectedCount > 0 ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.config.isConfigured ? model.config.host : "PC Storage").font(.headline)
                Text(model.statusText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.isConnecting { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private var actions: some View {
        if model.config.isConfigured {
            HStack {
                Button("Connect All") { Task { await model.connectAll(reason: .user) } }
                    .disabled(model.isConnecting)
                Button("Disconnect All") { Task { await model.disconnectAll() } }
                    .disabled(model.connectedCount == 0)
                Spacer()
                Button {
                    Task { await model.wakePC() }
                } label: { Label("Wake PC", systemImage: "power") }
                    .disabled(MACAddress(model.config.macAddress) == nil)
            }
            MenuButton(title: "Open “\(model.config.linkFolderName)” Folder", symbol: "folder") { model.openLinkFolder() }
            MenuButton(title: "Offload a Folder to the PC…", symbol: "arrow.up.forward.app") { Windows.showOffload(model: model) }
            MenuButton(title: "Show PC Drives in Finder Sidebar…", symbol: "sidebar.left") { Windows.showSidebarHelp() }
        }
        MenuButton(title: "Settings…", symbol: "gearshape") { Windows.showSettings(model: model) }
        MenuButton(title: "Quit PC Storage", symbol: "xmark.circle") { NSApp.terminate(nil) }
    }
}

private struct MenuButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 1)
    }
}

private struct ShareRow: View {
    @ObservedObject var model: AppModel
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundStyle(color)
                Text(name).fontWeight(.medium)
                Spacer()
                switch model.shares[name] ?? .disconnected {
                case .connected:
                    Button { model.reveal(name) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder")
                    Button { Task { await model.disconnect(name) } } label: { Image(systemName: "eject") }
                        .buttonStyle(.borderless).help("Disconnect")
                case .connecting:
                    ProgressView().controlSize(.small)
                default:
                    Button("Connect") { Task { await model.connect(name) } }
                        .controlSize(.small)
                }
            }
            if let capacity = model.capacities[name], capacity.total > 0 {
                ProgressView(value: Double(capacity.used), total: Double(capacity.total))
                    .tint(Double(capacity.free) / Double(capacity.total) < 0.1 ? .red : .accentColor)
                Text("\(format(capacity.free)) free of \(format(capacity.total))")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if case .failed(let why)? = model.shares[name] {
                Text(why).font(.caption2).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch model.shares[name] ?? .disconnected {
        case .connected: return "externaldrive.fill"
        case .failed: return "exclamationmark.triangle"
        default: return "externaldrive"
        }
    }

    private var color: Color {
        switch model.shares[name] ?? .disconnected {
        case .connected: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

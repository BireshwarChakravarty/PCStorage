import AppKit
import PCStorageCore
import SwiftUI

/// "Offload" = move a folder to a PC drive and leave a link in its place.
struct OffloadView: View {
    @ObservedObject var model: AppModel
    @StateObject private var controller: OffloadController

    init(model: AppModel) {
        self.model = model
        _controller = StateObject(wrappedValue: OffloadController(model: model))
    }

    private var connectedShares: [ShareConfig] {
        model.config.enabledShares.filter { model.mountPath(of: $0.name) != nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Free up space on your Mac").font(.title2).bold()
                Text("Move a big folder (old projects, video, archives…) to a PC drive. A link stays where the folder was, so Finder, apps and file paths keep working whenever the PC drive is connected.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Button("Choose Folder…") { controller.chooseFolder() }
                                .disabled(controller.isBusy)
                            if let source = controller.source {
                                Text(source.path).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        if let problem = controller.sourceProblem {
                            Label(problem, systemImage: "hand.raised.fill").foregroundStyle(.orange)
                        } else if let bytes = controller.sourceBytes {
                            Text("Size: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                                .foregroundStyle(.secondary)
                        }

                        if connectedShares.isEmpty {
                            Text("Connect a PC drive first.").foregroundStyle(.secondary)
                        } else {
                            Picker("Move to", selection: $controller.share) {
                                ForEach(connectedShares) { share in
                                    Text(share.name).tag(share.name)
                                }
                            }
                            .frame(maxWidth: 320)
                        }

                        HStack {
                            Button("Move to PC") { Task { await controller.start() } }
                                .buttonStyle(.borderedProminent)
                                .disabled(controller.source == nil || controller.sourceProblem != nil || controller.isBusy
                                          || model.mountPath(of: controller.share) == nil)
                            if controller.isBusy {
                                Button("Cancel") { controller.cancel() }
                            }
                        }
                        status
                    }
                    .padding(6)
                }

                if !model.config.offloads.isEmpty {
                    Text("Offloaded folders").font(.headline)
                    ForEach(model.config.offloads) { record in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text((record.originalPath as NSString).lastPathComponent).fontWeight(.medium)
                                Text("\(record.originalPath) → \(record.share)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Show") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.originalPath)])
                            }
                            Button("Bring Back") { Task { await controller.bringBack(record) } }
                                .disabled(controller.isBusy || model.mountPath(of: record.share) == nil)
                        }
                        Divider()
                    }
                }

                Text("Not allowed, for safety: your Library folder, apps' data, Photos/Music/TV libraries (Apple doesn't support them on network drives), iCloud Drive folders, and whole top-level folders like Documents (folders inside them are fine).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
        }
        .onAppear {
            if model.mountPath(of: controller.share) == nil, let first = connectedShares.first {
                controller.share = first.name
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch controller.phase {
        case .idle:
            EmptyView()
        case .scanning:
            HStack { ProgressView().controlSize(.small); Text("Checking…") }
        case .copying:
            if let progress = controller.progress {
                ProgressView(value: progress.fraction) {
                    Text("Copying \(progress.copiedFiles) of \(progress.totalFiles) files")
                } currentValueLabel: {
                    Text("\(ByteCountFormatter.string(fromByteCount: progress.copiedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)) · \(progress.currentItem)")
                        .lineLimit(1).truncationMode(.middle)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Copying…") }
            }
        case .verifying:
            HStack { ProgressView().controlSize(.small); Text("Checking every file on the PC…") }
        case .done(let text):
            Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let text):
            Label(text, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

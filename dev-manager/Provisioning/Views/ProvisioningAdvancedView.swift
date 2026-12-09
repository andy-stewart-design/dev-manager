import AppKit
import SwiftUI

struct AdvancedProvisioningSheet: View {
    @ObservedObject var model: ProvisioningModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Advanced setup")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let presentation = model.messagePresentation,
                       presentation.isError || (model.activeInspectionID != nil && model.activeInspectionTargetID == nil && model.activeToolID == nil) {
                        Label {
                            Text(presentation.text)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: presentation.isError ? "exclamationmark.triangle.fill" : "ellipsis.circle")
                        }
                        .font(.callout)
                        .foregroundStyle(presentation.isError ? Color.orange : Color.secondary)
                    }

                    Button {
                        Task { await model.checkAgain() }
                    } label: {
                        Label("Check again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isBusy)

                    if let warning = model.installationLogWarning {
                        Label {
                            Text(warning)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }

                    if let failureLogURL = model.installationFailureLogURL {
                        Button("Reveal failed installation log", systemImage: "doc.text.magnifyingglass") {
                            revealLog(failureLogURL)
                        }
                        .help("Reveal the log written for the latest installation failure.")
                    } else if let logURL = model.installationLogURL {
                        Button("Reveal installation log", systemImage: "doc.text.magnifyingglass") {
                            revealLog(logURL)
                        }
                        .help("Reveal the app-owned provisioning installation log.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 650, minHeight: 400, idealHeight: 500)
    }

    private func revealLog(_ url: URL) {
        guard ProvisioningInstallationLog.existingLogURL() == url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

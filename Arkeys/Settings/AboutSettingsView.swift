import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AppUpdates
import InputRuntime
import KeymapCore
import Targeting

struct AboutSettingsView: View {
    @EnvironmentObject private var updates: AppUpdateController
    @EnvironmentObject private var runtime: InputRuntime
    @State private var notice: BackupNotice?

    private var versionString: String {
        let short = AppUpdate.currentVersion() ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, build != short {
            return "\(short) (\(build))"
        }
        return short
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("about.version") {
                    Text(versionString)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Button {
                    Task {
                        await updates.checkManually()
                    }
                } label: {
                    if updates.isChecking {
                        Text("about.checkUpdate.checking")
                    } else {
                        Text("about.checkUpdate")
                    }
                }
                .disabled(updates.isChecking)

                HStack(spacing: 8) {
                    Link("about.source", destination: AppLinks.repository)
                    Text(verbatim: "·")
                        .foregroundStyle(.secondary)
                    Link("about.issues", destination: AppLinks.issues)
                }
            }

            Section {
                HStack {
                    Button("support.backup.save", action: saveBackup)
                    Button("support.backup.load", action: chooseBackupToLoad)
                }
                .disabled(runtime.isEditing)
            } footer: {
                SettingsFooter("support.backup.footer")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .alert(
            alertTitle,
            isPresented: Binding(
                get: { notice != nil },
                set: { if !$0 { notice = nil } }
            ),
            presenting: notice
        ) { notice in
            switch notice {
            case .confirmLoad(let url):
                Button("support.backup.load.action", role: .destructive) {
                    DispatchQueue.main.async {
                        restore(from: url)
                    }
                }
                Button("common.cancel", role: .cancel) {}
            default:
                Button("common.ok", role: .cancel) {}
            }
        } message: { notice in
            Text(alertMessage(for: notice))
        }
    }

    private func saveBackup() {
        guard !runtime.isEditing else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = SupportBackup.suggestedFilename()
        presentPanel(panel) { url in
            runtime.flushSettings()
            do {
                try SupportBackup.export(to: url, appVersion: AppUpdate.currentVersion())
            } catch {
                AppLog.log(.target, "backup save failed: \(error)")
                notice = .saveFailed
            }
        }
    }

    private func chooseBackupToLoad() {
        guard !runtime.isEditing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        presentPanel(panel) { url in
            notice = .confirmLoad(url)
        }
    }

    private func restore(from url: URL) {
        guard !runtime.isEditing else { return }
        do {
            try SupportBackup.restore(from: url)
            runtime.reloadPersistedState()
        } catch let error as SupportBackupError {
            AppLog.log(.target, "backup restore failed: \(error)")
            switch error {
            case .invalidPackage:
                notice = .invalid
            case .unsupportedFormat:
                notice = .unsupported
            case .failed:
                notice = .loadFailed
            }
        } catch {
            AppLog.log(.target, "backup restore failed: \(error)")
            notice = .loadFailed
        }
    }

    private func presentPanel(_ panel: NSSavePanel, onChoose: @escaping (URL) -> Void) {
        let deliver: (URL) -> Void = { url in
            DispatchQueue.main.async { onChoose(url) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                deliver(url)
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            deliver(url)
        }
    }

    private var alertTitle: String {
        switch notice {
        case .confirmLoad:
            String(localized: "support.backup.load.confirm.title")
        case .saveFailed, .loadFailed, .invalid, .unsupported:
            String(localized: "support.backup.failed.title")
        case nil:
            ""
        }
    }

    private func alertMessage(for notice: BackupNotice) -> String {
        switch notice {
        case .confirmLoad(let url):
            String(format: String(localized: "support.backup.load.confirm.message"), url.lastPathComponent)
        case .saveFailed:
            String(localized: "support.backup.save.failed")
        case .loadFailed:
            String(localized: "support.backup.load.failed")
        case .invalid:
            String(localized: "support.backup.invalid")
        case .unsupported:
            String(localized: "support.backup.unsupported")
        }
    }
}

private enum BackupNotice {
    case confirmLoad(URL)
    case saveFailed
    case loadFailed
    case invalid
    case unsupported
}

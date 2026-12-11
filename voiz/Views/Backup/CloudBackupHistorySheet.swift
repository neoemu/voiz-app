import SwiftUI

struct CloudBackupHistorySheet: View {
    @ObservedObject private var coordinator = CloudBackupCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Histórico de backups", systemImage: "clock")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                if !coordinator.history.isEmpty {
                    Button("Limpar histórico", role: .destructive) {
                        coordinator.clearHistory()
                    }
                    .buttonStyle(GranolaPillButtonStyle(destructive: true))
                }
            }

            if coordinator.history.isEmpty {
                Text("Nenhum registro de execução de backup até o momento.")
                    .font(.system(size: 13))
                    .foregroundColor(VoizTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(coordinator.history.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { SettingsDivider() }
                            historyRow(item)
                        }
                    }
                    .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(VoizTheme.border))
                }
            }

            HStack {
                Spacer()
                Button("OK") { dismiss() }
                    .buttonStyle(GranolaPillButtonStyle(accented: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 360, idealHeight: 440)
        .background(VoizTheme.appBackground)
        .foregroundStyle(VoizTheme.primaryText)
    }

    private func historyRow(_ item: CloudBackupRunRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon(for: item.status))
                .foregroundColor(color(for: item.status))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.finishedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 13, weight: .medium))
                    Text(item.provider.shortName)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VoizTheme.elevatedBackground, in: Capsule())
                    Text(item.trigger.displayName)
                        .font(.system(size: 11))
                        .foregroundColor(VoizTheme.mutedText)
                    Text(item.contentMode.displayName)
                        .font(.system(size: 11))
                        .foregroundColor(VoizTheme.mutedText)
                }

                if item.status == .succeeded {
                    Text("Enviados: \(item.uploadedFiles) · Reaproveitados: \(item.skippedFiles) · \(ByteCountFormatter.string(fromByteCount: item.uploadedBytes, countStyle: .file))")
                        .font(.system(size: 11))
                        .foregroundColor(VoizTheme.mutedText)
                } else if let error = item.errorSummary, !error.isEmpty {
                    Text(verbatim: error)
                        .font(.system(size: 11))
                        .foregroundColor(item.status == .failed ? .red : VoizTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            Text(item.status.displayName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(color(for: item.status))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func icon(for status: CloudBackupRunStatus) -> String {
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        case .deferredBusy: return "clock.fill"
        }
    }

    private func color(for status: CloudBackupRunStatus) -> Color {
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return VoizTheme.mutedText
        case .deferredBusy: return .orange
        }
    }
}

import SwiftUI

struct CloudBackupRestoreSheet: View {
    @ObservedObject private var coordinator = CloudBackupCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedProvider: CloudBackupProviderKind
    @State private var snapshots: [CloudBackupRemoteSnapshotSummary] = []
    @State private var selectedSnapshotID: String?
    @State private var isLoadingSnapshots = false
    @State private var loadError: String?
    @State private var destination: CloudBackupRestoreDestination = .newLocalLibrary
    @State private var restoreAudioIfAvailable = true
    @State private var restoreTemplatesAndPreferences = true
    @State private var restoreProfile = true
    @State private var report: CloudBackupRestoreReport?
    @State private var confirmingReplace = false

    init(initialProvider: CloudBackupProviderKind? = nil) {
        let provider = initialProvider ?? CloudBackupCoordinator.shared.configuration.activeProvider
        _selectedProvider = State(initialValue: provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Restaurar backup na nuvem", systemImage: "icloud.and.arrow.down")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                SettingsDropdown(
                    options: CloudBackupProviderKind.allCases.map { ($0, $0.displayName) },
                    selection: $selectedProvider
                )
                .disabled(isBusy)
                Button {
                    Task { await fetchSnapshots() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(GranolaIconButtonStyle())
                .disabled(isBusy || isLoadingSnapshots)
            }

            if let report {
                reportView(report)
            } else {
                contentBody
            }

            footerButtons
        }
        .padding(24)
        .frame(minWidth: 640, idealWidth: 680, minHeight: 460, idealHeight: 540)
        .background(VoizTheme.appBackground)
        .foregroundStyle(VoizTheme.primaryText)
        .interactiveDismissDisabled(isBusy)
        .task {
            await fetchSnapshots()
        }
        .onChange(of: selectedProvider) { _, _ in
            Task { await fetchSnapshots() }
        }
        .confirmationDialog(
            "Substituir a biblioteca atual?",
            isPresented: $confirmingReplace,
            titleVisibility: .visible
        ) {
            Button("Substituir biblioteca", role: .destructive) {
                startRestore()
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("O Voiz fará uma cópia de segurança local antes de substituir os dados pelos do backup selecionado.")
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if case .restoring(let progress) = coordinator.operationState {
            VStack(alignment: .leading, spacing: 10) {
                Text(progress.phaseDescription)
                    .font(.system(size: 13, weight: .medium))
                ProgressView(value: progress.fractionCompleted)
                    .tint(VoizTheme.accent)
                HStack {
                    Text("\(progress.completedUnits) de \(progress.totalUnits) arquivos")
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                    Spacer()
                    if progress.totalBytes > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: progress.completedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file))")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundColor(VoizTheme.mutedText)
                    }
                }
            }
            .padding(16)
            .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VoizTheme.border))
            Spacer()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    snapshotsSection
                    optionsSection
                }
            }
        }
    }

    private var snapshotsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Snapshots disponíveis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(VoizTheme.mutedText)

            if isLoadingSnapshots {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Buscando snapshots em \(selectedProvider.displayName)…")
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
            } else if let loadError {
                Text(verbatim: loadError)
                    .font(.system(size: 12))
                    .foregroundColor(.red)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
            } else if snapshots.isEmpty {
                Text("Nenhum snapshot encontrado neste destino.")
                    .font(.system(size: 12))
                    .foregroundColor(VoizTheme.mutedText)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(snapshots.enumerated()), id: \.element.snapshotID) { index, snapshot in
                        if index > 0 { SettingsDivider() }
                        snapshotRow(snapshot)
                    }
                }
                .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(VoizTheme.border))
            }
        }
    }

    private func snapshotRow(_ snapshot: CloudBackupRemoteSnapshotSummary) -> some View {
        let isSelected = selectedSnapshotID == snapshot.snapshotID
        return Button {
            selectedSnapshotID = snapshot.snapshotID
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? VoizTheme.accent : VoizTheme.mutedText)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(VoizTheme.primaryText)
                        Text(snapshot.contentMode.displayName)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(VoizTheme.elevatedBackground, in: Capsule())
                        Text(verbatim: snapshot.deviceLabel)
                            .font(.system(size: 11))
                            .foregroundColor(VoizTheme.mutedText)
                    }
                    Text("\(snapshot.counts.meetings) reuniões · \(snapshot.counts.dictations) ditados · \(snapshot.counts.translations) traduções · \(snapshot.counts.chats) chats · \(ByteCountFormatter.string(fromByteCount: snapshot.counts.totalBytes, countStyle: .file))")
                        .font(.system(size: 11))
                        .foregroundColor(VoizTheme.mutedText)
                }

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(isSelected ? VoizTheme.selectedBackground : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var optionsSection: some View {
        SettingsGroup(title: "Opções de restauração") {
            SettingsRow(
                icon: "folder.badge.gearshape",
                title: Text("Destino"),
                subtitle: Text(verbatim: destination.detailDescription)
            ) {
                SettingsDropdown(
                    options: CloudBackupRestoreDestination.allCases.map { ($0, $0.displayName) },
                    selection: $destination
                )
            }
            SettingsDivider()
            SettingsRow(
                icon: "waveform",
                title: "Restaurar arquivos de áudio",
                subtitle: selectedSnapshot?.contentMode == .textOnly
                    ? "Este snapshot contém apenas textos."
                    : "Inclui gravações de reuniões e ditados quando presentes."
            ) {
                Toggle("", isOn: $restoreAudioIfAvailable)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(VoizTheme.accent)
                    .disabled(selectedSnapshot?.contentMode == .textOnly)
            }
            SettingsDivider()
            SettingsRow(
                icon: "slider.horizontal.3",
                title: "Restaurar templates e preferências",
                subtitle: "Não substitui chaves de API ou tokens no Keychain."
            ) {
                Toggle("", isOn: $restoreTemplatesAndPreferences)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(VoizTheme.accent)
            }
            SettingsDivider()
            SettingsRow(icon: "person.crop.circle", title: "Restaurar perfil local") {
                Toggle("", isOn: $restoreProfile)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(VoizTheme.accent)
            }
        }
    }

    private func reportView(_ report: CloudBackupRestoreReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Restauração concluída", systemImage: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.green)
            Text("Destino: \(report.destination.displayName)")
                .font(.system(size: 13))
            Text("Reuniões: \(report.meetingsRestored) · Pastas: \(report.foldersRestored) · Ditados: \(report.dictationsRestored) · Traduções: \(report.translationsRestored) · Chats: \(report.chatsRestored) · Áudios: \(report.audioFilesRestored) · Templates: \(report.templatesRestored)")
                .font(.system(size: 12))
                .foregroundColor(VoizTheme.mutedText)
            if let safety = report.safetyCopyPath {
                Text("Cópia de segurança salva em: \(safety)")
                    .font(.system(size: 11))
                    .foregroundColor(VoizTheme.mutedText)
                    .textSelection(.enabled)
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VoizTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VoizTheme.border))
    }

    private var footerButtons: some View {
        HStack {
            if let error = loadError ?? coordinator.lastError, report == nil {
                Text(verbatim: error)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .lineLimit(2)
            }
            Spacer()
            if report != nil {
                Button("OK") { dismiss() }
                    .buttonStyle(GranolaPillButtonStyle(accented: true))
                    .keyboardShortcut(.defaultAction)
            } else if isBusy {
                Button("Cancelar restauração") {
                    coordinator.cancelActiveOperation()
                }
                .buttonStyle(GranolaPillButtonStyle())
            } else {
                Button("Cancelar") { dismiss() }
                    .buttonStyle(GranolaPillButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Restaurar snapshot") {
                    if destination == .replaceCurrentLibrary {
                        confirmingReplace = true
                    } else {
                        startRestore()
                    }
                }
                .buttonStyle(GranolaPillButtonStyle(accented: true))
                .disabled(selectedSnapshotID == nil)
            }
        }
    }

    private var isBusy: Bool {
        if case .restoring = coordinator.operationState { return true }
        return false
    }

    private var selectedSnapshot: CloudBackupRemoteSnapshotSummary? {
        snapshots.first { $0.snapshotID == selectedSnapshotID }
    }

    private func fetchSnapshots() async {
        isLoadingSnapshots = true
        loadError = nil
        defer { isLoadingSnapshots = false }
        do {
            let list = try await coordinator.listRemoteSnapshots(for: selectedProvider)
            snapshots = list
            if selectedSnapshotID == nil || !list.contains(where: { $0.snapshotID == selectedSnapshotID }) {
                selectedSnapshotID = list.first?.snapshotID
            }
        } catch {
            snapshots = []
            selectedSnapshotID = nil
            loadError = CloudBackupRedactor.redact(error.localizedDescription)
        }
    }

    private func startRestore() {
        guard let snapshotID = selectedSnapshotID else { return }
        loadError = nil
        let options = CloudBackupRestoreOptions(
            destination: destination,
            restoreTemplatesAndPreferences: restoreTemplatesAndPreferences,
            restoreProfile: restoreProfile,
            restoreAudioIfAvailable: restoreAudioIfAvailable
        )
        Task {
            do {
                report = try await coordinator.restore(snapshotID: snapshotID, from: selectedProvider, options: options)
            } catch {
                loadError = CloudBackupRedactor.redact(error.localizedDescription)
            }
        }
    }
}

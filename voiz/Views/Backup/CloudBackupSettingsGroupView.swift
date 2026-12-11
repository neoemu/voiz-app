import AppKit
import SwiftUI

struct CloudBackupSettingsGroupView: View {
    @ObservedObject private var coordinator = CloudBackupCoordinator.shared
    @State private var showsRestoreSheet = false
    @State private var showsHistorySheet = false
    @State private var copiedRedirectURI = false

    // Keychain secret drafts (loaded from coordinator when ready; saved explicitly on action)
    @State private var awsAccessKeyID = ""
    @State private var awsSecretAccessKey = ""
    @State private var awsSessionToken = ""
    @State private var r2AccessKeyID = ""
    @State private var r2SecretAccessKey = ""
    @State private var googleClientSecret = ""
    @State private var dropboxManualToken = ""
    @State private var cronDraft = "0 22 * * *"
    @State private var draftsSeeded = false

    var body: some View {
        SettingsGroup(title: "Backup na nuvem") {
            statusAndActionsBlock
            SettingsDivider()
            providerSelectionRow
            providerConfigBlock
            SettingsDivider()
            contentModeRow
            SettingsDivider()
            includeTemplatesRow
            SettingsDivider()
            autoBackupToggleRow
            if coordinator.configuration.isEnabled {
                SettingsDivider()
                scheduleFrequencyRow
                scheduleDetailsBlock
                SettingsDivider()
                syncOnChangesRow
                SettingsDivider()
                catchUpRow
            }
            SettingsDivider()
            retentionRow
            privacyFooter
        }
        .task {
            await coordinator.loadCredentialsIfNeeded()
            seedDraftsFromCoordinator()
        }
        .onChange(of: coordinator.credentials) { _, _ in
            seedDraftsFromCoordinator()
        }
        .onChange(of: coordinator.configuration.schedule.cronExpression) { _, newValue in
            if cronDraft != newValue { cronDraft = newValue }
        }
        .sheet(isPresented: $showsRestoreSheet) {
            CloudBackupRestoreSheet()
        }
        .sheet(isPresented: $showsHistorySheet) {
            CloudBackupHistorySheet()
        }
    }

    // MARK: - Status & Primary Actions

    private var statusAndActionsBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    Task { await coordinator.runBackup(trigger: .manual) }
                } label: {
                    Label("Fazer backup agora", systemImage: "icloud.and.arrow.up")
                }
                .buttonStyle(GranolaPillButtonStyle(accented: true))
                .disabled(coordinator.operationState.isBusy)

                Button {
                    showsRestoreSheet = true
                } label: {
                    Label("Restaurar…", systemImage: "icloud.and.arrow.down")
                }
                .buttonStyle(GranolaPillButtonStyle())
                .disabled(coordinator.operationState.isBusy)

                Button {
                    showsHistorySheet = true
                } label: {
                    Label("Histórico", systemImage: "clock")
                }
                .buttonStyle(GranolaPillButtonStyle())

                Spacer()
            }

            switch coordinator.operationState {
            case .idle:
                idleStatusStrip
            case .authenticating(let provider):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Autorizando \(provider.displayName) no navegador…")
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                    Spacer()
                }
            case .testing(let provider):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Testando conexão com \(provider.displayName)…")
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                    Spacer()
                }
            case .waitingForIdle:
                HStack(spacing: 8) {
                    Image(systemName: "clock.fill").foregroundColor(.orange)
                    Text("Aguardando gravação ou processamento terminar para iniciar o backup.")
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                    Spacer()
                    Button("Cancelar") { coordinator.cancelActiveOperation() }
                        .buttonStyle(GranolaPillButtonStyle())
                }
            case .backingUp(let progress), .restoring(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(progress.phaseDescription)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(VoizTheme.primaryText)
                        Spacer()
                        if progress.totalBytes > 0 {
                            Text("\(formattedBytes(progress.completedBytes)) / \(formattedBytes(progress.totalBytes))")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundColor(VoizTheme.mutedText)
                        } else if progress.totalUnits > 0 {
                            Text("\(progress.completedUnits)/\(progress.totalUnits)")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundColor(VoizTheme.mutedText)
                        }
                        Button("Cancelar") { coordinator.cancelActiveOperation() }
                            .buttonStyle(GranolaPillButtonStyle())
                    }
                    ProgressView(value: progress.fractionCompleted)
                        .tint(VoizTheme.accent)
                }
            }

            if let error = coordinator.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(verbatim: error)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            } else if let status = coordinator.statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(verbatim: status)
                        .font(.system(size: 12))
                        .foregroundColor(VoizTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var idleStatusStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let last = coordinator.configuration.lastSuccessfulBackupAt {
                Text("Último backup: \(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 12))
                    .foregroundColor(VoizTheme.mutedText)
            } else {
                Text("Nenhum backup concluído ainda.")
                    .font(.system(size: 12))
                    .foregroundColor(VoizTheme.mutedText)
            }
            if let next = coordinator.nextScheduledRunAt, coordinator.configuration.isEnabled {
                Text("Próximo backup agendado: \(next.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11))
                    .foregroundColor(VoizTheme.mutedText)
            }
        }
    }

    // MARK: - Provider Selection & Config

    private var providerSelectionRow: some View {
        SettingsRow(
            icon: coordinator.configuration.activeProvider.iconName,
            title: "Provedor de backup"
        ) {
            SettingsDropdown(
                options: CloudBackupProviderKind.allCases.map { ($0, $0.displayName) },
                selection: Binding(
                    get: { coordinator.configuration.activeProvider },
                    set: { provider in
                        coordinator.updateConfiguration { $0.activeProvider = provider }
                    }
                )
            )
        }
    }

    @ViewBuilder
    private var providerConfigBlock: some View {
        switch coordinator.configuration.activeProvider {
        case .dropbox:
            dropboxSection
        case .googleDrive:
            googleDriveSection
        case .awsS3:
            awsS3Section
        case .cloudflareR2:
            cloudflareR2Section
        }

        SettingsDivider()
        SettingsRow(
            icon: "checkmark.shield",
            title: "Verificar destino",
            subtitle: "Testa acesso e credenciais sem enviar arquivos."
        ) {
            Button("Testar conexão") {
                Task { await coordinator.testConnection() }
            }
            .buttonStyle(GranolaPillButtonStyle())
            .disabled(coordinator.operationState.isBusy)
        }
    }

    private var dropboxSection: some View {
        Group {
            SettingsDivider()
            SettingsRow(
                icon: "key",
                title: "Dropbox App Key",
                subtitle: "Crie um app Scoped (App Folder ou Full Dropbox) no Dropbox App Console."
            ) {
                plainField(
                    Binding(
                        get: { coordinator.configuration.dropbox.appKey },
                        set: { value in coordinator.updateConfiguration { $0.dropbox.appKey = value } }
                    ),
                    placeholder: "app_key"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "folder", title: "Pasta no Dropbox") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.dropbox.folderPath },
                        set: { value in coordinator.updateConfiguration { $0.dropbox.folderPath = value } }
                    ),
                    placeholder: "/VoizBackup"
                )
            }
            SettingsDivider()
            SettingsRow(
                icon: "link",
                title: Text("Redirect URI"),
                subtitle: Text(verbatim: CloudBackupOAuthHelper.dropboxRedirectURI())
            ) {
                Button {
                    let uri = CloudBackupOAuthHelper.dropboxRedirectURI()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(uri, forType: .string)
                    copiedRedirectURI = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedRedirectURI = false
                    }
                } label: {
                    Label(copiedRedirectURI ? "Copiado" : "Copiar URI", systemImage: copiedRedirectURI ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(GranolaPillButtonStyle())
            }
            SettingsDivider()
            SettingsRow(
                icon: "person.crop.circle",
                title: Text("Conta Dropbox"),
                subtitle: dropboxAccountSubtitle
            ) {
                HStack(spacing: 8) {
                    if coordinator.credentials.hasCredentials(for: .dropbox) {
                        Button("Desconectar", role: .destructive) {
                            Task { await coordinator.disconnectProvider(.dropbox) }
                        }
                        .buttonStyle(GranolaPillButtonStyle(destructive: true))
                        .disabled(coordinator.operationState.isBusy)
                    }
                    Button(coordinator.credentials.hasCredentials(for: .dropbox) ? "Reconectar" : "Conectar Dropbox") {
                        Task { await coordinator.connectDropbox() }
                    }
                    .buttonStyle(GranolaPillButtonStyle(accented: !coordinator.credentials.hasCredentials(for: .dropbox)))
                    .disabled(coordinator.operationState.isBusy)
                }
            }
            SettingsDivider()
            SettingsRow(
                icon: "lock",
                title: "Token manual (opcional)",
                subtitle: "Alternativa ao OAuth para tokens gerados manualmente."
            ) {
                HStack(spacing: 8) {
                    secureField($dropboxManualToken, placeholder: "sl.…", width: 200)
                    if dropboxManualToken != coordinator.credentials.dropboxAccessToken {
                        Button("Salvar") {
                            var updated = coordinator.credentials
                            updated.dropboxAccessToken = dropboxManualToken.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { _ = await coordinator.saveCredentials(updated) }
                        }
                        .buttonStyle(GranolaPillButtonStyle(accented: true))
                        .disabled(coordinator.isSavingCredentials)
                    }
                }
            }
        }
    }

    private var googleDriveSection: some View {
        Group {
            SettingsDivider()
            SettingsRow(
                icon: "key",
                title: "Google OAuth Client ID",
                subtitle: "Tipo Desktop App no Google Cloud Console (escopo drive.file)."
            ) {
                plainField(
                    Binding(
                        get: { coordinator.configuration.googleDrive.clientID },
                        set: { value in coordinator.updateConfiguration { $0.googleDrive.clientID = value } }
                    ),
                    placeholder: "123456-abc.apps.googleusercontent.com"
                )
            }
            SettingsDivider()
            SettingsRow(
                icon: "lock",
                title: "Client Secret (se exigido)",
                subtitle: "Armazenado somente no Keychain."
            ) {
                HStack(spacing: 8) {
                    secureField($googleClientSecret, placeholder: "GOCSPX-…", width: 200)
                    if googleClientSecret != coordinator.credentials.googleDriveClientSecret {
                        Button("Salvar") {
                            var updated = coordinator.credentials
                            updated.googleDriveClientSecret = googleClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { _ = await coordinator.saveCredentials(updated) }
                        }
                        .buttonStyle(GranolaPillButtonStyle(accented: true))
                        .disabled(coordinator.isSavingCredentials)
                    }
                }
            }
            SettingsDivider()
            SettingsRow(icon: "folder", title: "Pasta no Google Drive") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.googleDrive.folderName },
                        set: { value in coordinator.updateConfiguration { $0.googleDrive.folderName = value } }
                    ),
                    placeholder: "VoizBackup"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "folder.badge.gearshape", title: "ID da pasta pai (opcional)") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.googleDrive.parentFolderID },
                        set: { value in coordinator.updateConfiguration { $0.googleDrive.parentFolderID = value } }
                    ),
                    placeholder: "Raiz do Meu Drive"
                )
            }
            SettingsDivider()
            SettingsRow(
                icon: "person.crop.circle",
                title: Text("Conta Google Drive"),
                subtitle: googleAccountSubtitle
            ) {
                HStack(spacing: 8) {
                    if coordinator.credentials.hasCredentials(for: .googleDrive) {
                        Button("Desconectar", role: .destructive) {
                            Task { await coordinator.disconnectProvider(.googleDrive) }
                        }
                        .buttonStyle(GranolaPillButtonStyle(destructive: true))
                        .disabled(coordinator.operationState.isBusy)
                    }
                    Button(coordinator.credentials.hasCredentials(for: .googleDrive) ? "Reconectar" : "Conectar Google Drive") {
                        Task { await coordinator.connectGoogleDrive() }
                    }
                    .buttonStyle(GranolaPillButtonStyle(accented: !coordinator.credentials.hasCredentials(for: .googleDrive)))
                    .disabled(coordinator.operationState.isBusy)
                }
            }
        }
    }

    private var awsS3Section: some View {
        Group {
            SettingsDivider()
            SettingsRow(icon: "tray", title: "Bucket S3") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.awsS3.bucket },
                        set: { value in coordinator.updateConfiguration { $0.awsS3.bucket = value } }
                    ),
                    placeholder: "meu-bucket-voiz"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "globe", title: "Região AWS") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.awsS3.region },
                        set: { value in coordinator.updateConfiguration { $0.awsS3.region = value } }
                    ),
                    placeholder: "us-east-1"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "folder", title: "Prefixo (pasta)") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.awsS3.prefix },
                        set: { value in coordinator.updateConfiguration { $0.awsS3.prefix = value } }
                    ),
                    placeholder: "voiz-backups"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "link", title: "Endpoint customizado (opcional)") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.awsS3.customEndpoint },
                        set: { value in coordinator.updateConfiguration { $0.awsS3.customEndpoint = value } }
                    ),
                    placeholder: "https://s3.us-east-1.amazonaws.com"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "slider.horizontal.2.square", title: "Usar path-style URL") {
                settingsToggle(Binding(
                    get: { coordinator.configuration.awsS3.usePathStyle },
                    set: { value in coordinator.updateConfiguration { $0.awsS3.usePathStyle = value } }
                ))
            }
            SettingsDivider()
            SettingsRow(icon: "key", title: "Access Key ID") {
                secureField($awsAccessKeyID, placeholder: "AKIA…")
            }
            SettingsDivider()
            SettingsRow(icon: "lock", title: "Secret Access Key") {
                secureField($awsSecretAccessKey, placeholder: "Secret Key")
            }
            SettingsDivider()
            SettingsRow(icon: "lock.rotation", title: "Session Token (opcional)") {
                secureField($awsSessionToken, placeholder: "Opcional")
            }
            if hasAWSCredentialDrafts {
                SettingsDivider()
                SettingsRow(icon: "checkmark.circle", title: "Credenciais AWS S3") {
                    Button("Salvar no Keychain") {
                        var updated = coordinator.credentials
                        updated.awsS3AccessKeyID = awsAccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.awsS3SecretAccessKey = awsSecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.awsS3SessionToken = awsSessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { _ = await coordinator.saveCredentials(updated) }
                    }
                    .buttonStyle(GranolaPillButtonStyle(accented: true))
                    .disabled(coordinator.isSavingCredentials)
                }
            }
        }
    }

    private var cloudflareR2Section: some View {
        Group {
            SettingsDivider()
            SettingsRow(icon: "number", title: "Account ID (Cloudflare)") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.cloudflareR2.accountID },
                        set: { value in coordinator.updateConfiguration { $0.cloudflareR2.accountID = value } }
                    ),
                    placeholder: "32 caracteres hex"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "tray", title: "Bucket R2") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.cloudflareR2.bucket },
                        set: { value in coordinator.updateConfiguration { $0.cloudflareR2.bucket = value } }
                    ),
                    placeholder: "voiz-backup"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "folder", title: "Prefixo (pasta)") {
                plainField(
                    Binding(
                        get: { coordinator.configuration.cloudflareR2.prefix },
                        set: { value in coordinator.updateConfiguration { $0.cloudflareR2.prefix = value } }
                    ),
                    placeholder: "voiz-backups"
                )
            }
            SettingsDivider()
            SettingsRow(
                icon: "link",
                title: "Endpoint jurisdicional (opcional)",
                subtitle: "Deixe vazio para usar o endpoint padrão da sua conta R2."
            ) {
                plainField(
                    Binding(
                        get: { coordinator.configuration.cloudflareR2.jurisdictionEndpoint },
                        set: { value in coordinator.updateConfiguration { $0.cloudflareR2.jurisdictionEndpoint = value } }
                    ),
                    placeholder: "https://<account>.eu.r2.cloudflarestorage.com"
                )
            }
            SettingsDivider()
            SettingsRow(icon: "key", title: "R2 Access Key ID") {
                secureField($r2AccessKeyID, placeholder: "Access Key ID")
            }
            SettingsDivider()
            SettingsRow(icon: "lock", title: "R2 Secret Access Key") {
                secureField($r2SecretAccessKey, placeholder: "Secret Access Key")
            }
            if hasR2CredentialDrafts {
                SettingsDivider()
                SettingsRow(icon: "checkmark.circle", title: "Credenciais Cloudflare R2") {
                    Button("Salvar no Keychain") {
                        var updated = coordinator.credentials
                        updated.cloudflareR2AccessKeyID = r2AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.cloudflareR2SecretAccessKey = r2SecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { _ = await coordinator.saveCredentials(updated) }
                    }
                    .buttonStyle(GranolaPillButtonStyle(accented: true))
                    .disabled(coordinator.isSavingCredentials)
                }
            }
        }
    }

    // MARK: - Content Options

    private var contentModeRow: some View {
        SettingsRow(
            icon: "waveform.and.magnifyingglass",
            title: Text("Conteúdo do backup"),
            subtitle: Text(verbatim: coordinator.configuration.contentMode.summaryDescription)
        ) {
            SettingsDropdown(
                options: CloudBackupContentMode.allCases.map { ($0, $0.displayName) },
                selection: Binding(
                    get: { coordinator.configuration.contentMode },
                    set: { mode in coordinator.updateConfiguration { $0.contentMode = mode } }
                )
            )
        }
    }

    private var includeTemplatesRow: some View {
        SettingsRow(
            icon: "slider.horizontal.3",
            title: "Incluir templates, perfil e preferências",
            subtitle: "Chaves de API de provedores e tokens nunca são incluídos no backup."
        ) {
            settingsToggle(Binding(
                get: { coordinator.configuration.includeTemplatesAndPreferences },
                set: { value in coordinator.updateConfiguration { $0.includeTemplatesAndPreferences = value } }
            ))
        }
    }

    // MARK: - Schedule / Sync / Cron

    private var autoBackupToggleRow: some View {
        SettingsRow(
            icon: "clock.arrow.2.circlepath",
            title: "Backup automático agendado",
            subtitle: "Executa automaticamente em segundo plano enquanto o Voiz estiver aberto."
        ) {
            settingsToggle(Binding(
                get: { coordinator.configuration.isEnabled },
                set: { enabled in
                    coordinator.updateConfiguration {
                        $0.isEnabled = enabled
                        if enabled && $0.schedule.mode == .manual {
                            $0.schedule.mode = .daily
                        }
                    }
                }
            ))
        }
    }

    private var scheduleFrequencyRow: some View {
        SettingsRow(icon: "calendar.badge.clock", title: "Modo de agendamento") {
            SettingsDropdown(
                options: CloudBackupScheduleMode.allCases.map { ($0, $0.displayName) },
                selection: Binding(
                    get: { coordinator.configuration.schedule.mode },
                    set: { mode in coordinator.updateConfiguration { $0.schedule.mode = mode } }
                )
            )
        }
    }

    @ViewBuilder
    private var scheduleDetailsBlock: some View {
        switch coordinator.configuration.schedule.mode {
        case .manual:
            EmptyView()

        case .interval:
            SettingsDivider()
            SettingsRow(icon: "timer", title: "Intervalo entre backups") {
                HStack(spacing: 8) {
                    SettingsDropdown(
                        options: intervalDropdownOptions,
                        selection: Binding(
                            get: { coordinator.configuration.schedule.clampedIntervalMinutes },
                            set: { minutes in coordinator.updateConfiguration { $0.schedule.intervalMinutes = minutes } }
                        )
                    )
                    Stepper(
                        "\(coordinator.configuration.schedule.clampedIntervalMinutes) min",
                        value: Binding(
                            get: { coordinator.configuration.schedule.clampedIntervalMinutes },
                            set: { minutes in coordinator.updateConfiguration { $0.schedule.intervalMinutes = minutes } }
                        ),
                        in: 5...10_080,
                        step: 5
                    )
                    .font(.system(size: 12).monospacedDigit())
                    .fixedSize()
                }
            }

        case .daily:
            SettingsDivider()
            SettingsRow(icon: "clock", title: "Horário diário") {
                dailyTimePicker
            }

        case .weekly:
            SettingsDivider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Dias da semana")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(VoizTheme.primaryText)
                    Spacer()
                    dailyTimePicker
                }
                HStack(spacing: 6) {
                    ForEach(weekdayItems, id: \.weekday) { item in
                        let selected = coordinator.configuration.schedule.normalizedWeeklyDays.contains(item.weekday)
                        Button(item.label) {
                            coordinator.updateConfiguration { cfg in
                                var days = Set(cfg.schedule.normalizedWeeklyDays)
                                if days.contains(item.weekday) {
                                    if days.count > 1 { days.remove(item.weekday) }
                                } else {
                                    days.insert(item.weekday)
                                }
                                cfg.schedule.weeklyDays = days.sorted()
                            }
                        }
                        .buttonStyle(GranolaPillButtonStyle(accented: selected))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

        case .cron:
            SettingsDivider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Expressão Cron (5 campos)")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(VoizTheme.primaryText)
                        Text("Formato: minuto hora dia mês dia-da-semana (ou @hourly, @daily, @weekly)")
                            .font(.system(size: 11))
                            .foregroundColor(VoizTheme.mutedText)
                    }
                    Spacer()
                    Menu("Modelos") {
                        Button("A cada 30 min (*/30 * * * *)") { applyCronPreset("*/30 * * * *") }
                        Button("De hora em hora (0 * * * *)") { applyCronPreset("0 * * * *") }
                        Button("Diário às 22:00 (0 22 * * *)") { applyCronPreset("0 22 * * *") }
                        Button("Dias úteis às 19:00 (0 19 * * 1-5)") { applyCronPreset("0 19 * * 1-5") }
                        Button("Domingos às 09:00 (0 9 * * 0)") { applyCronPreset("0 9 * * 0") }
                    }
                    .menuStyle(.button)
                    .buttonStyle(VoizDropdownButtonStyle())
                    .fixedSize()
                }

                HStack(spacing: 8) {
                    TextField("0 22 * * *", text: $cronDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(VoizTheme.primaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(VoizTheme.elevatedBackground)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(VoizTheme.border))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .onChange(of: cronDraft) { _, value in
                            if (try? BackupCronExpression.parse(value)) != nil {
                                coordinator.updateConfiguration { $0.schedule.cronExpression = value }
                            }
                        }

                    if cronDraft != coordinator.configuration.schedule.cronExpression,
                       (try? BackupCronExpression.parse(cronDraft)) != nil {
                        Button("Aplicar") {
                            coordinator.updateConfiguration { $0.schedule.cronExpression = cronDraft }
                        }
                        .buttonStyle(GranolaPillButtonStyle(accented: true))
                    }
                }

                cronValidationPreview
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var cronValidationPreview: some View {
        switch Result(catching: { try BackupCronExpression.parse(cronDraft) }) {
        case .success(let expr):
            let upcoming = expr.nextRunDates(after: Date(), count: 3)
            VStack(alignment: .leading, spacing: 3) {
                Label("Expressão válida — próximas execuções:", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.green)
                ForEach(Array(upcoming.enumerated()), id: \.offset) { _, date in
                    Text("• \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 11))
                        .foregroundColor(VoizTheme.mutedText)
                }
            }
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundColor(.red)
        }
    }

    private var syncOnChangesRow: some View {
        SettingsRow(
            icon: "arrow.triangle.2.circlepath",
            title: "Sincronizar após alterações locais",
            subtitle: "Executa após um intervalo de silêncio quando você editar reuniões ou ditados."
        ) {
            HStack(spacing: 8) {
                if coordinator.configuration.schedule.syncOnLocalChanges {
                    SettingsDropdown(
                        options: [
                            (60, String(localized: "Após 1 min")),
                            (300, String(localized: "Após 5 min")),
                            (900, String(localized: "Após 15 min")),
                            (1800, String(localized: "Após 30 min"))
                        ],
                        selection: Binding(
                            get: { coordinator.configuration.schedule.clampedChangeDebounceSeconds },
                            set: { seconds in coordinator.updateConfiguration { $0.schedule.changeDebounceSeconds = seconds } }
                        )
                    )
                }
                settingsToggle(Binding(
                    get: { coordinator.configuration.schedule.syncOnLocalChanges },
                    set: { value in coordinator.updateConfiguration { $0.schedule.syncOnLocalChanges = value } }
                ))
            }
        }
    }

    private var catchUpRow: some View {
        SettingsRow(
            icon: "sunrise",
            title: "Executar backup atrasado ao abrir",
            subtitle: "Recupera agendamentos perdidos quando o Mac ou o app estavam fechados."
        ) {
            settingsToggle(Binding(
                get: { coordinator.configuration.schedule.catchUpMissedRuns },
                set: { value in coordinator.updateConfiguration { $0.schedule.catchUpMissedRuns = value } }
            ))
        }
    }

    private var retentionRow: some View {
        SettingsRow(
            icon: "tray.full",
            title: "Retenção de snapshots",
            subtitle: "Snapshots antigos excedentes e blobs órfãos são removidos com segurança."
        ) {
            SettingsDropdown<Int>(
                options: [
                    (0, String(localized: "Manter todos")),
                    (7, String(localized: "Últimos 7")),
                    (15, String(localized: "Últimos 15")),
                    (30, String(localized: "Últimos 30")),
                    (90, String(localized: "Últimos 90"))
                ],
                selection: Binding(
                    get: { coordinator.configuration.schedule.normalizedRetentionLimit ?? 0 },
                    set: { value in
                        coordinator.updateConfiguration {
                            $0.schedule.retentionLimit = value == 0 ? nil : value
                        }
                    }
                )
            )
        }
    }

    private var privacyFooter: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "lock.shield")
                .foregroundColor(VoizTheme.accent)
            Text("Tokens e chaves de acesso ficam somente no Keychain deste Mac e nunca são enviados nos arquivos de backup.")
                .font(.system(size: 11))
                .foregroundColor(VoizTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private var dailyTimePicker: some View {
        DatePicker(
            "",
            selection: Binding(
                get: {
                    var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                    comps.hour = coordinator.configuration.schedule.clampedDailyHour
                    comps.minute = coordinator.configuration.schedule.clampedDailyMinute
                    return Calendar.current.date(from: comps) ?? Date()
                },
                set: { date in
                    let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                    coordinator.updateConfiguration {
                        $0.schedule.dailyHour = comps.hour ?? 22
                        $0.schedule.dailyMinute = comps.minute ?? 0
                    }
                }
            ),
            displayedComponents: .hourAndMinute
        )
        .labelsHidden()
        .fixedSize()
    }

    private var weekdayItems: [(weekday: Int, label: String)] {
        [
            (1, String(localized: "Dom")),
            (2, String(localized: "Seg")),
            (3, String(localized: "Ter")),
            (4, String(localized: "Qua")),
            (5, String(localized: "Qui")),
            (6, String(localized: "Sex")),
            (7, String(localized: "Sáb"))
        ]
    }

    private var intervalDropdownOptions: [(value: Int, label: String)] {
        let presets: [(value: Int, label: String)] = [
            (15, String(localized: "A cada 15 min")),
            (30, String(localized: "A cada 30 min")),
            (60, String(localized: "A cada 1 hora")),
            (360, String(localized: "A cada 6 horas")),
            (720, String(localized: "A cada 12 horas")),
            (1440, String(localized: "A cada 24 horas"))
        ]
        let current = coordinator.configuration.schedule.clampedIntervalMinutes
        if presets.contains(where: { $0.value == current }) {
            return presets
        }
        return presets + [(current, String(localized: "\(current) min"))]
    }

    private var dropboxAccountSubtitle: Text {
        if let email = coordinator.configuration.dropbox.accountEmail, !email.isEmpty {
            return Text(verbatim: email)
        }
        if let name = coordinator.configuration.dropbox.accountDisplayName, !name.isEmpty {
            return Text(verbatim: name)
        }
        if coordinator.credentials.hasCredentials(for: .dropbox) {
            return Text("Conectado (credenciais no Keychain)")
        }
        return Text("Não conectado")
    }

    private var googleAccountSubtitle: Text {
        if let email = coordinator.configuration.googleDrive.accountEmail, !email.isEmpty {
            return Text(verbatim: email)
        }
        if let name = coordinator.configuration.googleDrive.accountDisplayName, !name.isEmpty {
            return Text(verbatim: name)
        }
        if coordinator.credentials.hasCredentials(for: .googleDrive) {
            return Text("Conectado (credenciais no Keychain)")
        }
        return Text("Não conectado")
    }

    private var hasAWSCredentialDrafts: Bool {
        awsAccessKeyID != coordinator.credentials.awsS3AccessKeyID
            || awsSecretAccessKey != coordinator.credentials.awsS3SecretAccessKey
            || awsSessionToken != coordinator.credentials.awsS3SessionToken
    }

    private var hasR2CredentialDrafts: Bool {
        r2AccessKeyID != coordinator.credentials.cloudflareR2AccessKeyID
            || r2SecretAccessKey != coordinator.credentials.cloudflareR2SecretAccessKey
    }

    private func seedDraftsFromCoordinator() {
        let creds = coordinator.credentials
        if !draftsSeeded || !hasAWSCredentialDrafts {
            awsAccessKeyID = creds.awsS3AccessKeyID
            awsSecretAccessKey = creds.awsS3SecretAccessKey
            awsSessionToken = creds.awsS3SessionToken
        }
        if !draftsSeeded || !hasR2CredentialDrafts {
            r2AccessKeyID = creds.cloudflareR2AccessKeyID
            r2SecretAccessKey = creds.cloudflareR2SecretAccessKey
        }
        if !draftsSeeded || googleClientSecret == creds.googleDriveClientSecret {
            googleClientSecret = creds.googleDriveClientSecret
        }
        if !draftsSeeded || dropboxManualToken == creds.dropboxAccessToken {
            dropboxManualToken = creds.dropboxAccessToken
        }
        cronDraft = coordinator.configuration.schedule.cronExpression
        draftsSeeded = true
    }

    private func applyCronPreset(_ expression: String) {
        cronDraft = expression
        coordinator.updateConfiguration { $0.schedule.cronExpression = expression }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func settingsToggle(_ binding: Binding<Bool>) -> some View {
        Toggle("", isOn: binding)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(VoizTheme.accent)
    }

    private func plainField(_ binding: Binding<String>, placeholder: String, width: CGFloat = 260) -> some View {
        TextField(placeholder, text: binding)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .foregroundColor(VoizTheme.primaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(width: width)
            .background(VoizTheme.elevatedBackground)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(VoizTheme.border))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func secureField(_ binding: Binding<String>, placeholder: String, width: CGFloat = 260) -> some View {
        SecureField(placeholder, text: binding)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .foregroundColor(VoizTheme.primaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(width: width)
            .background(VoizTheme.elevatedBackground)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(VoizTheme.border))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

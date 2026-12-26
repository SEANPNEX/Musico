import SwiftUI
import UniformTypeIdentifiers

struct AddCloudFolderSheet: View {
    private let explicitLibrary: LibraryStore?
    private let explicitExtensionStore: ExtensionStore?
    @Environment(LibraryStore.self) private var envLibrary: LibraryStore?
    @Environment(\.extensionStore) private var envExtensionStore
    @Environment(\.themeManager) private var themeManager
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var cookieText = ""
    @State private var selectedProviderID: String? = nil
    @State private var isLoading = false
    @State private var errorMessage: String?

    init(library: LibraryStore? = nil, extensionStore: ExtensionStore? = nil) {
        self.explicitLibrary = library
        self.explicitExtensionStore = extensionStore
    }

    private var library: LibraryStore? { explicitLibrary ?? envLibrary }
    private var extensionStore: ExtensionStore { explicitExtensionStore ?? envExtensionStore }

    private var availableProviders: [any CloudSourceProvider] {
        extensionStore.registry.allProviders().filter(\.supportsCollection)
    }

    private var selectedProvider: (any CloudSourceProvider)? {
        guard let selectedProviderID else { return nil }
        return extensionStore.registry.provider(forID: selectedProviderID)
    }

    private var extractedSource: String {
        CloudSourceInput.extractFast(from: urlText, registry: extensionStore.registry)
    }

    private var detectedProviderName: String? {
        guard selectedProviderID == nil, !extractedSource.isEmpty else { return nil }
        guard let match = extensionStore.registry.matchFast(rawText: urlText, extractedURL: extractedSource) else {
            return nil
        }
        return extensionStore.registry.provider(forID: match.providerID)?.displayName
    }

    private var shouldShowCookieField: Bool {
        selectedProvider?.supportsCookie ?? true
    }

    private var urlExamplesFooter: String {
        let extNames = extensionStore.registry.extensionProviders().map(\.displayName)
        if extNames.isEmpty {
            return L10n.tr("Examples: drive.google.com/drive/folders/…, drive.google.com/file/d/…. Install extensions in Extensions to add more cloud sources.")
        }
        return L10n.tr("Supported sources: Google Drive, %@. Example: drive.google.com/drive/folders/…", extNames.joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.tr("Source")) {
                    Picker(L10n.tr("Provider"), selection: $selectedProviderID) {
                        Text(L10n.tr("Auto-Detect")).tag(nil as String?)
                        ForEach(availableProviders, id: \.id) { provider in
                            Text(provider.displayName).tag(Optional(provider.id))
                        }
                    }
                    if let detectedProviderName {
                        LabeledContent(L10n.tr("Detected")) {
                            Text(detectedProviderName)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    TextField(L10n.tr("Cloud URL or ID"), text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text(L10n.tr("Playlist, Folder, or Video Link"))
                } footer: {
                    Text(urlExamplesFooter)
                }

                if shouldShowCookieField {
                    Section {
                        TextField(L10n.tr("Cookie (optional)"), text: $cookieText, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...4)
                    } header: {
                        Text(L10n.tr("Authentication"))
                    } footer: {
                        Text(L10n.tr("Public links work without signing in. Add a Cookie only for private playlists, restricted Google Drive links, or extension-authenticated sources."))
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .hiddenScrollBackgroundIfThemed(themeManager)
            .background { ThemeBackdropView() }
            .navigationTitle(L10n.tr("Add Cloud Folder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("Cancel")) { dismiss() }
                        .disabled(isLoading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isLoading {
                        ProgressView()
                    } else {
                        Button(L10n.tr("Add")) { add() }
                            .disabled(extractedSource.isEmpty || library == nil)
                    }
                }
            }
        }
    }

    private func add() {
        guard let library else { return }
        errorMessage = nil
        isLoading = true
        let rawSource = urlText
        let cookie = shouldShowCookieField ? cookieText : nil
        let preferredProvider = selectedProviderID
        Task {
            do {
                try await library.addCloudRoot(
                    sourceURL: rawSource,
                    cookie: cookie,
                    preferredProviderID: preferredProvider
                )
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }
}

struct SaveCloudPlaylistSheet: View {
    let root: LibraryRoot
    var isWholeRootExport: Bool = true
    private let explicitLibrary: LibraryStore?
    private let explicitDownloadManager: DownloadManager?
    @Environment(LibraryStore.self) private var envLibrary: LibraryStore?
    @Environment(\.downloadManager) private var envDownloadManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.dismiss) private var dismiss

    @State private var folderName: String
    @State private var parentFolderURL: URL?
    @State private var addToLibrary = true
    @State private var showLocationPicker = false
    @State private var activeJobID: UUID?
    @State private var pickerErrorMessage: String?

    init(
        root: LibraryRoot,
        isWholeRootExport: Bool = true,
        library: LibraryStore? = nil,
        downloadManager: DownloadManager? = nil
    ) {
        self.root = root
        self.isWholeRootExport = isWholeRootExport
        self.explicitLibrary = library
        self.explicitDownloadManager = downloadManager
        _folderName = State(initialValue: CloudExporter.sanitizeFileName(root.name, fallback: "Cloud Playlist"))
    }

    private var library: LibraryStore? { explicitLibrary ?? envLibrary }
    private var downloadManager: DownloadManager { explicitDownloadManager ?? envDownloadManager }

    private var activeJob: DownloadJob? {
        activeJobID.flatMap { id in downloadManager.jobs.first(where: { $0.id == id }) }
    }

    private var isExporting: Bool {
        activeJob?.state == .running
    }

    private var summary: CloudExporter.ExportSummary? {
        activeJob?.exportSummary
    }

    private var errorMessage: String? {
        if let pickerErrorMessage { return pickerErrorMessage }
        switch activeJob?.state {
        case .cancelled:
            return activeJob?.summaryMessage ?? L10n.tr("Export cancelled.")
        case .failed(let message):
            return message
        default:
            return nil
        }
    }

    private var cloudTracks: [Track] {
        library?.tracks(under: root.id, path: "").filter(\.isCloud) ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.tr("Destination")) {
                    TextField(L10n.tr("Folder Name"), text: $folderName)
                        .disabled(isExporting || summary != nil)
                    HStack(spacing: 8) {
                        Text(L10n.tr("Location"))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        Button {
                            showLocationPicker = true
                        } label: {
                            Text(parentFolderURL?.lastPathComponent ?? L10n.tr("Choose Folder…"))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .disabled(isExporting || summary != nil)
                    }
                    Toggle(L10n.tr("Add saved folder to Library"), isOn: $addToLibrary)
                        .disabled(isExporting || summary != nil)
                }

                if isExporting, let job = activeJob {
                    Section(L10n.tr("Progress")) {
                        VStack(alignment: .leading, spacing: 8) {
                            let total = max(job.totalTracks, 1)
                            let currentStep = min(job.completedTracks + (job.completedTracks < job.totalTracks ? 1 : 0), total)
                            if let fraction = job.overallFraction {
                                ProgressView(value: fraction)
                            } else {
                                ProgressView(value: Double(job.completedTracks), total: Double(total))
                            }
                            DownloadProgressMetricsView(
                                job: job,
                                stepText: L10n.tr("Saving %@ of %@ songs…", String(currentStep), String(job.totalTracks))
                            )
                        }
                        .padding(.vertical, 4)

                        Button(L10n.tr("Run in Background")) {
                            dismiss()
                        }
                    }
                }

                if let summary {
                    Section(L10n.tr("Summary")) {
                        Label(
                            L10n.tr("Saved %@ to “%@”", L10n.songCount(summary.savedCount), summary.destinationURL.lastPathComponent),
                            systemImage: summary.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                        )
                        .foregroundStyle(summary.failedCount == 0 ? Color.green : Color.orange)

                        if summary.failedCount > 0 {
                            Text(L10n.tr("%@ failed to download.", L10n.songCount(summary.failedCount)))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if activeJob?.keptCloudRootOnPartialFailure == true {
                                Text(L10n.tr("Original cloud folder was kept so playlists and history stay intact. Retry export to finish merging."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(summary.errors.prefix(5).enumerated()), id: \.offset) { _, errorText in
                                Text(errorText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .hiddenScrollBackgroundIfThemed(themeManager)
            .background { ThemeBackdropView() }
            .navigationTitle(L10n.tr("Save Cloud Playlist"))
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showLocationPicker, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url):
                    parentFolderURL = url
                    pickerErrorMessage = nil
                case .failure(let error):
                    pickerErrorMessage = error.localizedDescription
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isExporting, let jobID = activeJobID {
                        Button(L10n.tr("Cancel"), role: .cancel) {
                            downloadManager.cancel(jobID: jobID)
                        }
                    } else {
                        Button(summary == nil ? L10n.tr("Cancel") : L10n.tr("Done")) {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isExporting {
                        Button(L10n.tr("Hide")) {
                            dismiss()
                        }
                    } else if summary == nil {
                        Button(L10n.tr("Save")) {
                            startExport()
                        }
                        .disabled(
                            parentFolderURL == nil
                            || cloudTracks.isEmpty
                            || folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
            }
        }
    }

    private func startExport() {
        guard let parentURL = parentFolderURL else { return }
        pickerErrorMessage = nil
        let job = downloadManager.startPlaylistExport(
            root: root,
            tracks: cloudTracks,
            parentURL: parentURL,
            folderName: folderName,
            addToLibrary: addToLibrary,
            library: library,
            isWholeRootExport: isWholeRootExport
        )
        activeJobID = job.id
    }
}

struct UpdateTrackedFolderSheet: View {
    let root: LibraryRoot
    let subfolderPath: String
    let subfolderName: String?
    private let explicitLibrary: LibraryStore?
    private let explicitDownloadManager: DownloadManager?
    @Environment(LibraryStore.self) private var envLibrary: LibraryStore?
    @Environment(\.downloadManager) private var envDownloadManager
    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.dismiss) private var dismiss

    @State private var activeJobID: UUID?
    @State private var didAttemptStart = false
    @State private var showEditSheet = false

    init(
        root: LibraryRoot,
        subfolderPath: String = "",
        subfolderName: String? = nil,
        library: LibraryStore? = nil,
        downloadManager: DownloadManager? = nil
    ) {
        self.root = root
        self.subfolderPath = LibraryRoot.normalizeFolderPath(subfolderPath)
        self.subfolderName = subfolderName
        self.explicitLibrary = library
        self.explicitDownloadManager = downloadManager
    }

    private var library: LibraryStore? { explicitLibrary ?? envLibrary }
    private var downloadManager: DownloadManager { explicitDownloadManager ?? envDownloadManager }

    private var displayFolderName: String {
        if let subfolderName, !subfolderName.isEmpty {
            return subfolderName
        }
        if !subfolderPath.isEmpty {
            return (subfolderPath as NSString).lastPathComponent
        }
        return L10n.displayRootName(root)
    }

    private var currentTracking: CloudTrackingInfo? {
        if let live = library?.cloudTracking(rootID: root.id, path: subfolderPath) {
            return live
        }
        if subfolderPath.isEmpty, let src = root.sourceURL, !src.isEmpty {
            return CloudTrackingInfo(
                sourceURL: src,
                remoteID: root.remoteID,
                cloudKind: root.effectiveCloudKind ?? .cloudExtension,
                cookie: root.cookie,
                lastSynced: root.lastSynced,
                providerID: root.effectiveProviderID
            )
        }
        return root.normalizedTrackedSubfolders[subfolderPath]
    }

    private var activeJob: DownloadJob? {
        activeJobID.flatMap { id in downloadManager.jobs.first(where: { $0.id == id }) }
    }

    private var isUpdating: Bool {
        activeJob?.state == .running
    }

    private var summary: CloudExporter.CloudUpdateSummary? {
        activeJob?.updateSummary
    }

    private var errorMessage: String? {
        switch activeJob?.state {
        case .cancelled:
            return activeJob?.summaryMessage ?? L10n.tr("Update cancelled.")
        case .failed(let message):
            return message
        default:
            return nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let sourceURL = currentTracking?.sourceURL, !sourceURL.isEmpty {
                    Section(L10n.tr("Cloud Source")) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(sourceURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button {
                                showEditSheet = true
                            } label: {
                                Text(L10n.tr("Edit"))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.borderless)
                            .layoutPriority(1)
                            .disabled(library == nil)
                        }
                    }
                }

                if isUpdating, let job = activeJob {
                    Section(L10n.tr("Syncing")) {
                        VStack(alignment: .leading, spacing: 8) {
                            if job.totalTracks > 0 {
                                let step = min(job.completedTracks + (job.completedTracks < job.totalTracks ? 1 : 0), job.totalTracks)
                                if let fraction = job.overallFraction {
                                    ProgressView(value: fraction)
                                } else {
                                    ProgressView(value: Double(job.completedTracks), total: Double(max(job.totalTracks, 1)))
                                }
                                DownloadProgressMetricsView(
                                    job: job,
                                    stepText: L10n.tr("Checking %@ of %@ songs…", String(step), String(job.totalTracks))
                                )
                            } else {
                                ProgressView()
                                Text(L10n.tr("Fetching latest cloud playlist…"))
                                    .font(.subheadline)
                            }
                        }
                        .padding(.vertical, 4)

                        Button(L10n.tr("Run in Background")) {
                            dismiss()
                        }
                    }
                }

                if let summary {
                    Section(L10n.tr("Result")) {
                        Label(
                            summary.addedCount > 0
                                ? L10n.tr("Added %@ new (%@ already saved).", L10n.songCount(summary.addedCount), String(summary.skippedCount))
                                : L10n.tr("Already up to date (%@).", L10n.songCount(summary.skippedCount)),
                            systemImage: summary.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                        )
                        .foregroundStyle(summary.failedCount == 0 ? Color.green : Color.orange)

                        if summary.failedCount > 0 {
                            Text(L10n.tr("%@ failed.", L10n.songCount(summary.failedCount)))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            ForEach(Array(summary.errors.prefix(5).enumerated()), id: \.offset) { _, err in
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .hiddenScrollBackgroundIfThemed(themeManager)
            .background { ThemeBackdropView() }
            .navigationTitle(L10n.tr("Update “%@”", displayFolderName))
            .navigationBarTitleDisplayMode(.inline)
            .task {
                startUpdateIfNeeded()
            }
            .sheet(isPresented: $showEditSheet) {
                let sheet = EditCloudTrackingSheet(
                    root: root,
                    path: subfolderPath,
                    folderName: displayFolderName,
                    library: library,
                    onSaved: {
                        restartUpdateAfterAddressEdit()
                    }
                )
                .environment(\.extensionStore, ExtensionStore.shared)
                .environment(\.languageManager, languageManager)
                .environment(\.locale, languageManager.effectiveLocale)
                .applyTheme(themeManager)
                if let library {
                    sheet.environment(library)
                } else {
                    sheet
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isUpdating, let jobID = activeJobID {
                        Button(L10n.tr("Cancel"), role: .cancel) {
                            downloadManager.cancel(jobID: jobID)
                        }
                    } else {
                        Button(L10n.tr("Done")) { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isUpdating {
                        Button(L10n.tr("Hide")) {
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    private func startUpdateIfNeeded() {
        guard !didAttemptStart else { return }
        didAttemptStart = true
        guard let library else { return }
        activeJobID = downloadManager.startTrackedFolderUpdate(
            root: root,
            subfolderPath: subfolderPath,
            tracking: currentTracking,
            library: library
        ).id
    }

    private func restartUpdateAfterAddressEdit() {
        if let jobID = activeJobID, activeJob?.state == .running {
            downloadManager.cancel(jobID: jobID)
        }
        guard let library else { return }
        activeJobID = downloadManager.startTrackedFolderUpdate(
            root: root,
            subfolderPath: subfolderPath,
            tracking: currentTracking,
            library: library
        ).id
    }
}

struct EditCloudTrackingSheet: View {
    let root: LibraryRoot
    let path: String
    let folderName: String?
    let preselectedProviderID: String?
    var onSaved: (() -> Void)? = nil
    private let explicitLibrary: LibraryStore?
    @Environment(LibraryStore.self) private var envLibrary: LibraryStore?
    @Environment(\.extensionStore) private var extensionStore
    @Environment(\.themeManager) private var themeManager
    @Environment(\.dismiss) private var dismiss

    @State private var urlText: String
    @State private var cookieText: String
    @State private var selectedProviderID: String?
    @State private var selectedStreamQualityID: String?
    @State private var selectedDownloadQualityID: String?
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        root: LibraryRoot,
        path: String = "",
        folderName: String? = nil,
        library: LibraryStore? = nil,
        preselectedProviderID: String? = nil,
        onSaved: (() -> Void)? = nil
    ) {
        self.root = root
        let normPath = LibraryRoot.normalizeFolderPath(path)
        self.path = normPath
        self.folderName = folderName
        self.explicitLibrary = library
        self.preselectedProviderID = preselectedProviderID
        self.onSaved = onSaved

        let existingTracking = library?.cloudTracking(rootID: root.id, path: normPath)
            ?? (normPath.isEmpty
                ? root.sourceURL.map {
                    CloudTrackingInfo(
                        sourceURL: $0,
                        remoteID: root.remoteID,
                        cloudKind: root.effectiveCloudKind ?? .cloudExtension,
                        cookie: root.cookie,
                        lastSynced: root.lastSynced,
                        providerID: root.effectiveProviderID,
                        streamQualityID: root.streamQualityID,
                        downloadQualityID: root.downloadQualityID
                    )
                }
                : root.normalizedTrackedSubfolders[normPath])
        _urlText = State(initialValue: existingTracking?.sourceURL ?? "")
        _cookieText = State(initialValue: existingTracking?.cookie ?? "")
        _selectedProviderID = State(initialValue: preselectedProviderID ?? existingTracking?.resolvedProviderID)
        _selectedStreamQualityID = State(initialValue: existingTracking?.streamQualityID)
        _selectedDownloadQualityID = State(initialValue: existingTracking?.downloadQualityID)
    }

    private var library: LibraryStore? { explicitLibrary ?? envLibrary }

    private var displayFolderName: String {
        if let folderName, !folderName.isEmpty {
            return folderName
        }
        if !path.isEmpty {
            return (path as NSString).lastPathComponent
        }
        return L10n.displayRootName(root)
    }

    private var extractedURL: String {
        CloudSourceInput.extractFast(from: urlText, registry: extensionStore.registry)
    }

    private var compatibleProviders: [any CloudSourceProvider] {
        let all = extensionStore.registry.allProviders().filter(\.supportsCollection)
        let extracted = extractedURL
        guard !extracted.isEmpty else { return all }
        return all.filter { provider in
            if provider.matchesURLPattern(rawText: urlText, extractedURL: extracted) != nil {
                return true
            }
            if provider.id == BuiltInProviderID.googleDrive, GoogleDriveClient.isValidDriveID(extracted) {
                return true
            }
            return false
        }
    }

    private var missingSelectedProviderLabel: String? {
        guard let pid = selectedProviderID,
              !pid.isEmpty,
              extensionStore.registry.provider(forID: pid) == nil else {
            return nil
        }
        switch extensionStore.availability(forProviderID: pid) {
        case .available:
            return nil
        case .disabled(let name):
            return L10n.tr("%@ (Disabled)", name)
        case .missing(let providerID):
            return L10n.tr("%@ (Missing)", providerID)
        }
    }

    private var detectedProvider: (any CloudSourceProvider)? {
        guard selectedProviderID == nil, !extractedURL.isEmpty else { return nil }
        guard let match = extensionStore.registry.matchFast(rawText: urlText, extractedURL: extractedURL) else {
            return nil
        }
        return extensionStore.registry.provider(forID: match.providerID)
    }

    private var effectiveProviderForUI: (any CloudSourceProvider)? {
        if let selectedProviderID, !selectedProviderID.isEmpty {
            return extensionStore.registry.provider(forID: selectedProviderID)
        }
        return detectedProvider
    }

    private var availableQualities: [CloudQualityOption] {
        effectiveProviderForUI?.availableQualities ?? []
    }

    private var shouldShowCookieField: Bool {
        effectiveProviderForUI?.supportsCookie ?? false
    }

    private func defaultStreamLabel(for provider: (any CloudSourceProvider)?, qualities: [CloudQualityOption]) -> String {
        let defID = provider?.defaultStreamQualityID
        if let defID, let opt = qualities.first(where: { $0.id == defID }) {
            return L10n.tr("Default (%@)", opt.label)
        }
        return L10n.tr("Default")
    }

    private func defaultDownloadLabel(for provider: (any CloudSourceProvider)?, qualities: [CloudQualityOption]) -> String {
        let defID = provider?.defaultDownloadQualityID
        if let defID, let opt = qualities.first(where: { $0.id == defID }) {
            return L10n.tr("Default (%@)", opt.label)
        }
        return L10n.tr("Default")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.tr("Folder")) {
                    Text(displayFolderName)
                        .foregroundStyle(.secondary)
                }

                Section(L10n.tr("Source Provider")) {
                    Picker(L10n.tr("Provider"), selection: $selectedProviderID) {
                        Text(L10n.tr("Auto (Match URL)")).tag(nil as String?)
                        if let missingLabel = missingSelectedProviderLabel, let missingID = selectedProviderID {
                            Text(missingLabel).tag(Optional(missingID))
                        }
                        ForEach(compatibleProviders, id: \.id) { provider in
                            Text(provider.displayName).tag(Optional(provider.id))
                        }
                    }
                    if let detectedProvider {
                        LabeledContent(L10n.tr("Detected")) {
                            Text(detectedProvider.displayName)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    TextField(L10n.tr("Cloud URL or ID"), text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text(root.kind.isCloud ? L10n.tr("Cloud Source Address") : L10n.tr("Cloud Tracking Address"))
                } footer: {
                    Text(root.kind.isCloud
                         ? L10n.tr("Changing the URL or provider re-syncs this cloud folder while keeping its playlists and queues where possible.")
                         : L10n.tr("Updating the address links this local folder to the new cloud playlist or folder on future updates."))
                }

                if shouldShowCookieField {
                    Section {
                        TextField(L10n.tr("Cookie (optional)"), text: $cookieText, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...4)
                    } header: {
                        Text(L10n.tr("Authentication"))
                    }
                }

                if !availableQualities.isEmpty {
                    Section(L10n.tr("Audio Quality")) {
                        Picker(L10n.tr("Streaming Quality"), selection: $selectedStreamQualityID) {
                            Text(defaultStreamLabel(for: effectiveProviderForUI, qualities: availableQualities))
                                .tag(nil as String?)
                            ForEach(availableQualities) { quality in
                                Text(quality.label).tag(Optional(quality.id))
                            }
                        }

                        Picker(L10n.tr("Download Quality"), selection: $selectedDownloadQualityID) {
                            Text(defaultDownloadLabel(for: effectiveProviderForUI, qualities: availableQualities))
                                .tag(nil as String?)
                            ForEach(availableQualities) { quality in
                                Text(quality.label).tag(Optional(quality.id))
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .hiddenScrollBackgroundIfThemed(themeManager)
            .background { ThemeBackdropView() }
            .navigationTitle(L10n.tr("Edit Cloud Source"))
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if urlText.isEmpty, let live = library?.cloudTracking(rootID: root.id, path: path) {
                    urlText = live.sourceURL
                    cookieText = live.cookie ?? ""
                    if selectedProviderID == nil {
                        selectedProviderID = preselectedProviderID ?? live.resolvedProviderID
                    }
                    if selectedStreamQualityID == nil {
                        selectedStreamQualityID = live.streamQualityID
                    }
                    if selectedDownloadQualityID == nil {
                        selectedDownloadQualityID = live.downloadQualityID
                    }
                }
            }
            .onChange(of: effectiveProviderForUI?.id) { _, _ in
                let validIDs = Set(availableQualities.map(\.id))
                if let sq = selectedStreamQualityID, !validIDs.contains(sq) {
                    selectedStreamQualityID = nil
                }
                if let dq = selectedDownloadQualityID, !validIDs.contains(dq) {
                    selectedDownloadQualityID = nil
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("Cancel")) { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(L10n.tr("Save")) { save() }
                            .disabled(extractedURL.isEmpty || library == nil || missingSelectedProviderLabel != nil)
                    }
                }
            }
        }
    }

    private func save() {
        guard let library else { return }
        errorMessage = nil
        isSaving = true
        let effectiveCookie = shouldShowCookieField ? cookieText : nil
        let sourceURL = urlText
        let providerID = selectedProviderID
        let streamQ = selectedStreamQualityID
        let downloadQ = selectedDownloadQualityID
        if root.kind.isCloud {
            Task {
                do {
                    try await library.rebindCloudRoot(
                        root.id,
                        sourceURL: sourceURL,
                        cookie: effectiveCookie,
                        preferredProviderID: providerID,
                        streamQualityID: streamQ,
                        downloadQualityID: downloadQ
                    )
                    onSaved?()
                    dismiss()
                } catch {
                    errorMessage = error.localizedDescription
                    isSaving = false
                }
            }
        } else {
            Task {
                do {
                    try await library.updateCloudTrackingAddressAsync(
                        rootID: root.id,
                        path: path,
                        sourceURL: sourceURL,
                        cookie: effectiveCookie,
                        preferredProviderID: providerID,
                        streamQualityID: streamQ,
                        downloadQualityID: downloadQ
                    )
                    onSaved?()
                    dismiss()
                } catch {
                    errorMessage = error.localizedDescription
                    isSaving = false
                }
            }
        }
    }
}

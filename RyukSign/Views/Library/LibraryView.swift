//
//  ContentView.swift
//  RyukSign
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import Combine
import CoreData
import NimbleViews
import NimbleExtensions

// MARK: - View
struct LibraryView: View {
    @StateObject var downloadManager = DownloadManager.shared
    @ObservedObject private var tabSelection = TabSelectionObserver.shared
    @ObservedObject private var _updateChecker = AppUpdateChecker.shared
    @ObservedObject private var _selfUpdater = SelfUpdateManager.shared
    @State private var _importGitHub = false
    @AppStorage("RyukSign.libraryShowsUpdates") private var _showsUpdates = true
    @AppStorage("Feather.library.collapseSigned") private var _isSignedCollapsed = false
    @AppStorage("Feather.library.collapseImported") private var _isImportedCollapsed = false
    @State private var _updateRoute: UpdateRoute?
    @State private var _selfUpdateRelease: SelfUpdateRelease?
    @State private var _isCheckingUpdates = false

    @State private var _selectedInfoAppPresenting: AnyApp?
    @State private var _selectedSigningAppPresenting: AnyApp?
    @State private var _isDownloadingPresenting = false
    @State private var _alertDownloadString: String = "" // for _isDownloadingPresenting
    @State private var _urlImportError: String?
    
    // MARK: Selection State
    @State private var _selectedAppUUIDs: Set<String> = []
    @State private var _editMode: EditMode = .inactive
    @State private var _showDeleteConfirmation = false
    @State private var _batchRequest: BatchRequest?

    @State private var _searchText = ""
    @State private var _selectedScope: Scope = .all

    @State private var scrollProxy: ScrollViewProxy?
    
    @Namespace private var _namespace
    
    // MARK: Fetch
    @FetchRequest(
        entity: Signed.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \Signed.sortIndex, ascending: true)],
        animation: .snappy
    ) private var _signedApps: FetchedResults<Signed>

    @FetchRequest(
        entity: Imported.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \Imported.sortIndex, ascending: true)],
        animation: .snappy
    ) private var _importedApps: FetchedResults<Imported>
    
    // MARK: Computed Properties
    private var _canReorderApps: Bool {
        _searchText.isEmpty && _selectedScope != .updates
    }

    private var filteredSignedApps: [Signed] {
        _signedApps.filter(_matches)
    }
    
    private var filteredImportedApps: [Imported] {
        _importedApps.filter(_matches)
    }

    private func _matches(_ app: AppInfoPresentable) -> Bool {
        if _selectedScope == .updates, _update(for: app) == nil, _updateChecker.gitHubUpdate(for: app) == nil { return false }
        return _searchText.isEmpty || (app.name?.localizedCaseInsensitiveContains(_searchText) ?? false)
    }

    private func _update(for app: AppInfoPresentable) -> AppUpdate? {
        _updateChecker.update(for: app).flatMap { $0.libraryUUID == app.uuid ? $0 : nil }
    }
    
    private var shouldShowSignedSection: Bool {
        _selectedScope != .imported
    }
    
    private var shouldShowImportedSection: Bool {
        _selectedScope != .signed
    }

    private var _isSearching: Bool {
        !_searchText.isEmpty
    }

    // Search and a highlighted app reveal rows without overwriting the saved collapse preference.
    private var _showsSignedRows: Bool {
        _isSearching || !_isSignedCollapsed || _containsHighlightedApp(filteredSignedApps)
    }

    private var _showsImportedRows: Bool {
        _isSearching || !_isImportedCollapsed || _containsHighlightedApp(filteredImportedApps)
    }

    private func _containsHighlightedApp(_ apps: [AppInfoPresentable]) -> Bool {
        guard let uuid = tabSelection.highlightedAppUUID else { return false }
        return apps.contains { $0.uuid == uuid }
    }

    private var _displaysSignedSection: Bool {
        shouldShowSignedSection && !filteredSignedApps.isEmpty
    }

    private var _displaysImportedSection: Bool {
        shouldShowImportedSection && !filteredImportedApps.isEmpty
    }

    private var _selfUpdateRow: SelfUpdateRelease? {
        guard _selectedScope == .updates, !_isSearching, !_editMode.isEditing else { return nil }
        return _selfUpdater.available
    }

    // Collapsed sections still count as content: their headers stay on screen.
    private var hasNoContent: Bool {
        !_displaysSignedSection && !_displaysImportedSection && _selfUpdateRow == nil
    }

    // MARK: Body
    var body: some View {
        NBNavigationView(.localized("Library")) {
            mainContent
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if _editMode.isEditing {
                            HStack(spacing: 12) {
                                Button("Done") {
                                    withAnimation {
                                        _editMode = .inactive
                                        _selectedAppUUIDs.removeAll()
                                    }
                                }
                                Button(action: selectAllApps) {
                                    Text("Select All")
                                }
                            }
                        } else {
                            Button("Edit") {
                                withAnimation {
                                    _editMode = .active
                                }
                            }
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        if !_editMode.isEditing {
                            Menu {
                                importMenuActions
                            } label: {
                                Image(systemName: "plus")
                            }
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        if !_editMode.isEditing {
                            Menu {
                                Picker(.localized("Show"), selection: $_selectedScope) {
                                    ForEach(Scope.allCases, id: \.displayName) { scope in
                                        Label(scope.displayName, systemImage: scope.systemImage).tag(scope)
                                    }
                                }
                                Section {
                                    Toggle(isOn: $_showsUpdates) {
                                        Label(.localized("Show Updates"), systemImage: "arrow.down.circle")
                                    }
                                    Button {
                                        Task { await _checkForUpdates() }
                                    } label: {
                                        Label(
                                            _isCheckingUpdates ? String.localized("Checking for Updates…") : String.localized("Check for Updates"),
                                            systemImage: "arrow.clockwise"
                                        )
                                    }
                                    .disabled(_isCheckingUpdates)
                                }
                            } label: {
                                Image(systemName: "line.3.horizontal.decrease")
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if _editMode.isEditing {
                        selectionActionBar
                    }
                }
                .environment(\.editMode, $_editMode)
                .sheet(isPresented: $_importGitHub) {
                    NavigationStack {
                        GitHubRepositoriesView()
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { _importGitHub = false } } }
                    }
                }
                .sheet(item: $_updateRoute) { route in
                    NavigationStack {
                        UpdatePickerView(route: route)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(.localized("Done")) { _updateRoute = nil }
                                }
                            }
                    }
                }
                .sheet(item: $_selectedInfoAppPresenting) { app in
                    LibraryInfoView(app: app.base)
                }
                .sheet(item: $_selfUpdateRelease) { release in
                    SelfUpdateSheet(release: release)
                }
                .fullScreenCover(item: $_batchRequest, onDismiss: InstallCleanup.flush) { request in
                    BatchSignView(apps: request.apps, mode: request.mode)
                }
                .fullScreenCover(item: $_selectedSigningAppPresenting) { app in
                    SigningView(app: app.base)
                        .compatNavigationTransition(id: app.base.uuid ?? "", ns: _namespace)
                }
                .alert(.localized("Import from URL"), isPresented: $_isDownloadingPresenting) {
                    urlImportAlert
                }
                .alert(
                    .localized("Can't Import from URL"),
                    isPresented: Binding(get: { _urlImportError != nil }, set: { if !$0 { _urlImportError = nil } })
                ) {
                    Button(.localized("OK"), role: .cancel) {}
                } message: {
                    Text(_urlImportError ?? "")
                }
                .onChange(of: _editMode) { mode in
                    if mode == .inactive {
                        _selectedAppUUIDs.removeAll()
                    }
                }
                .alert(
                    deleteDialogTitle,
                    isPresented: $_showDeleteConfirmation
                ) {
                    Button("Delete", role: .destructive) {
                        bulkDeleteSelectedApps()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This action cannot be undone.")
                }
        }
    }

    private var deleteDialogTitle: String {
        let count = selectedApps().count
        return count == 1 ? .localized("Delete 1 App?") : .localized("Delete %lld Apps?", arguments: count)
    }
    
    // MARK: Main Content View
    @ViewBuilder
    private var mainContent: some View {
        ScrollViewReader { proxy in
            NBListAdaptable {
                if !hasNoContent {
                    appsListContent
                }
            }
            .searchable(text: $_searchText, placement: .platform())
            .compatSearchScopes($_selectedScope) {
                ForEach(Scope.allCases, id: \.displayName) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await _checkForUpdates()
            }
            .onAppear {
                scrollProxy = proxy
            }
            .onChange(of: tabSelection.highlightedAppUUID) { newUUID in
                if let uuid = newUUID {
                    withAnimation(.easeInOut(duration: 0.5)) {
                        proxy.scrollTo(uuid, anchor: .center)
                    }
                }
            }
        }
        .overlay {
            if hasNoContent {
                emptyStateView
            }
        }
    }
    
    // MARK: Apps List Content
    @ViewBuilder
    private var appsListContent: some View {
        if let release = _selfUpdateRow {
            _selfUpdateSection(release)
        }

        if _displaysSignedSection {
            signedAppsSection
        }

        if _displaysImportedSection {
            importedAppsSection
        }
    }

    private func _selfUpdateSection(_ release: SelfUpdateRelease) -> some View {
        Section {
            HStack(spacing: NBSpacing.row) {
                FRAppIconView(size: 57)
                NBTitleWithSubtitleView(
                    title: Bundle.main.name,
                    subtitle: "\(SelfUpdateManager.currentVersion) → \(release.version)",
                    linelimit: 0
                )
                Spacer(minLength: 8)
                UpdateCapsuleButton {
                    _selfUpdateRelease = release
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                _selfUpdateRelease = release
            }
        }
    }

    @ViewBuilder private func _cell(for app: AppInfoPresentable) -> some View {
        LibraryCellView(
            app: app,
            selectedInfoAppPresenting: $_selectedInfoAppPresenting,
            selectedSigningAppPresenting: $_selectedSigningAppPresenting,
            selectedAppUUIDs: $_selectedAppUUIDs,
            isHighlighted: app.uuid == tabSelection.highlightedAppUUID,
            update: _showsUpdates || _selectedScope == .updates ? _update(for: app) : nil,
            showsUpdateDetails: _selectedScope == .updates,
            onUpdate: _startUpdate,
            onSelectMore: { _beginSelection(with: app) }
        )
        if !_editMode.isEditing, _showsUpdates || _selectedScope == .updates, let update = _updateChecker.gitHubUpdate(for: app) {
            Button { downloadManager.startGitHubDownload(update) }
            label: { Label("Update \(app.name ?? update.asset.name) to \(update.release.tag_name)", image: "GitHubMark") }
        }
    }

    private func _startUpdate(_ update: AppUpdate) {
        // A row can outlive a refresh; act only on the checker's live entry.
        guard let current = _updateChecker.updates.first(where: { $0.id == update.id }) else {
            Toast.error(.localized("This update is no longer available."))
            return
        }
        if !_updateChecker.autoUpdate(current) {
            _updateRoute = UpdateRoute(key: current.id, sourceIDs: nil)
        }
    }

    private func _sectionCount(_ apps: [AppInfoPresentable]) -> String {
        let selected = apps.filter { app in
            guard let uuid = app.uuid else { return false }
            return _selectedAppUUIDs.contains(uuid)
        }.count
        return _editMode.isEditing && selected > 0
            ? .localized("%lld Selected", arguments: selected)
            : apps.count.description
    }

    // MARK: Signed Apps Section
    private var signedAppsSection: some View {
        _collapsibleSection(
            .localized("Signed"),
            count: _sectionCount(filteredSignedApps),
            isCollapsed: $_isSignedCollapsed,
            showsRows: _showsSignedRows
        ) {
            ForEach(filteredSignedApps, id: \.uuid) { app in
                _cell(for: app)
                    .compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
                    .id(app.uuid)
            }
            .onMove(perform: _canReorderApps ? _moveSignedApps : nil)
        }
    }

    // MARK: Imported Apps Section
    private var importedAppsSection: some View {
        _collapsibleSection(
            .localized("Imported"),
            count: _sectionCount(filteredImportedApps),
            isCollapsed: $_isImportedCollapsed,
            showsRows: _showsImportedRows
        ) {
            ForEach(filteredImportedApps, id: \.uuid) { app in
                _cell(for: app)
                    .compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
                    .id(app.uuid)
            }
            .onMove(perform: _canReorderApps ? _moveImportedApps : nil)
        }
    }

    // MARK: Collapsible Section
    private func _collapsibleSection<Rows: View>(
        _ title: String,
        count: String,
        isCollapsed: Binding<Bool>,
        showsRows: Bool,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        Section {
            if showsRows {
                rows()
            }
        } header: {
            Button {
                withAnimation(.snappy) { isCollapsed.wrappedValue.toggle() }
            } label: {
                HStack(alignment: .center, spacing: 6) {
                    Text(title)
                        .fontWeight(.bold)
                        .font(.title2)
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showsRows ? 0 : -90))
                    Spacer()
                    _countBadge(count)
                }
                .contentShape(Rectangle())
                .textCase(nil)
                .offset(y: 2)
            }
            .buttonStyle(.plain)
            .disabled(_isSearching)
            .accessibilityValue(Text(showsRows ? String.localized("Expanded") : String.localized("Collapsed")))
        }
        .headerProminence(.increased)
    }

    @ViewBuilder
    private func _countBadge(_ text: String) -> some View {
        let badge = Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
            .padding(.horizontal, 8)
            .padding(.vertical, 4.4)
            .background(Color(uiColor: .quaternarySystemFill))
            .clipShape(Capsule())

        if #available(iOS 26.0, *) {
            badge.glassEffect()
        } else {
            badge
        }
    }

    // MARK: Empty State View
    @ViewBuilder
    private var emptyStateView: some View {
        if _signedApps.isEmpty && _importedApps.isEmpty {
            _noAppsView
        } else if _isSearching {
            NBContentUnavailable(
                .localized("No Results"),
                systemImage: "magnifyingglass",
                description: .localized("No apps match “%@”.", arguments: _searchText)
            ) {}
        } else {
            switch _selectedScope {
            case .updates:
                NBContentUnavailable(
                    .localized("Up to Date"),
                    systemImage: "checkmark.circle",
                    description: .localized("No newer version in your sources.")
                ) {
                    Button(.localized("Check for Updates")) {
                        Task { await _checkForUpdates() }
                    }
                    .disabled(_isCheckingUpdates)
                }
            case .signed:
                NBContentUnavailable(
                    .localized("No Signed Apps"),
                    systemImage: "signature",
                    description: .localized("Apps you sign appear here.")
                ) {}
            case .imported:
                NBContentUnavailable(
                    .localized("No Imported Apps"),
                    systemImage: "square.and.arrow.down",
                    description: .localized("Imported apps waiting to be signed appear here.")
                ) {}
            case .all:
                _noAppsView
            }
        }
    }

    private var _noAppsView: some View {
        NBContentUnavailable(
            .localized("No Apps"),
            systemImage: "questionmark.app.fill",
            description: .localized("Get started by importing your first IPA file.")
        ) {
            Menu {
                importMenuActions
            } label: {
                NBButton(.localized("Import"), style: .text)
            }
        }
    }
    
    // MARK: Selection Action Bar
    @ViewBuilder
    private var selectionActionBar: some View {
        let selection = selectedApps()
        let canSign = selection.contains { !$0.isSigned }
        let canInstall = !selection.isEmpty && selection.allSatisfy { $0.isSigned }

        HStack(spacing: 10) {
            if canInstall {
                _actionButton(.localized("Install"), systemImage: "square.and.arrow.down", isDisabled: selection.isEmpty) {
                    _startBatch(.install)
                }
            } else {
                _actionButton(.localized("Sign"), systemImage: "signature", isDisabled: !canSign) {
                    _startBatch(.sign)
                }
                _actionButton(.localized("Sign & Install"), systemImage: "square.and.arrow.down.on.square", isDisabled: !canSign) {
                    _startBatch(.signAndInstall)
                }
            }

            Button(role: .destructive) {
                _showDeleteConfirmation = true
            } label: {
                Image(systemName: "trash")
                    .font(.body.weight(.medium))
                    .frame(height: 34)
                    .padding(.horizontal, 14)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(selection.isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .reportsBottomBarHeight()
    }

    @ViewBuilder
    private func _actionButton(
        _ title: String,
        systemImage: String,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isDisabled)
    }

    // MARK: Import Menu Actions
    @ViewBuilder
    private var importMenuActions: some View {
        Button("Import from GitHub", systemImage: "shippingbox") {
            Presentation.afterDismiss { _importGitHub = true }
        }
        Button(.localized("Import from Files"), systemImage: "folder") {
            DocumentPicker.open([.ipa, .tipa], multiple: true, folder: .apps) { urls in
                for url in urls {
                    downloadManager.startArchive(from: url, id: "FeatherManualDownload_\(UUID().uuidString)")
                }
            }
        }
        Button(.localized("Import from URL"), systemImage: "globe") {
            Presentation.afterDismiss { _isDownloadingPresenting = true }
        }
    }

    // MARK: URL Import Alert
    @ViewBuilder
    private var urlImportAlert: some View {
        TextField(.localized("URL"), text: $_alertDownloadString)
            .textInputAutocapitalization(.never)
        Button(.localized("Cancel"), role: .cancel) {
            _alertDownloadString = ""
        }
        Button(.localized("OK")) {
            _importFromURL()
        }
    }

    private func _importFromURL() {
        let text = _alertDownloadString.trimmingCharacters(in: .whitespacesAndNewlines)
        _alertDownloadString = ""
        guard let url = SourceURLPolicy.webURL(text) else {
            let message: String = text.isEmpty
                ? .localized("Enter a link to an IPA file that starts with https://.")
                : .localized("“%@” isn't a valid web link. Enter a full link that starts with https://.", arguments: Self._redacted(text))
            Presentation.afterDismiss { _urlImportError = message }
            return
        }
        _ = downloadManager.startDownload(
            from: url,
            id: "FeatherManualDownload_\(UUID().uuidString)"
        )
    }

    /// Error text never repeats credentials: userinfo, query and fragment are dropped.
    private static func _redacted(_ text: String) -> String {
        var value = text.prefix { $0 != "?" && $0 != "#" }
        let authorityStart = value.range(of: "://")?.upperBound ?? value.startIndex
        let authorityEnd = value[authorityStart...].firstIndex(of: "/") ?? value.endIndex
        if let at = value[authorityStart..<authorityEnd].lastIndex(of: "@") {
            value.removeSubrange(authorityStart...at)
        }
        return String(value)
    }
}

// MARK: - Extension: Batch
extension LibraryView {
    struct BatchRequest: Identifiable {
        let id = UUID()
        let apps: [AppInfoPresentable]
        let mode: BatchJobRunner.Mode
    }

    private func selectedApps() -> [AppInfoPresentable] {
        getAllApps().filter { app in
            guard let uuid = app.uuid else { return false }
            return _selectedAppUUIDs.contains(uuid)
        }
    }

    private func _beginSelection(with app: AppInfoPresentable) {
        guard let uuid = app.uuid else { return }

        withAnimation {
            _editMode = .active
            _selectedAppUUIDs = [uuid]
        }
    }

    private func _startBatch(_ mode: BatchJobRunner.Mode) {
        let apps = selectedApps()
        guard !apps.isEmpty else { return }

        _batchRequest = BatchRequest(apps: apps, mode: mode)
        _selectedAppUUIDs.removeAll()
        _editMode = .inactive
    }
}

// MARK: - Extension: Reorder
extension LibraryView {
    private func _moveSignedApps(from source: IndexSet, to destination: Int) {
        guard _canReorderApps else { return }
        var apps = filteredSignedApps
        apps.move(fromOffsets: source, toOffset: destination)

        for (index, app) in apps.enumerated() {
            app.sortIndex = Int32(index)
        }
        Storage.shared.saveContext()
    }

    private func _moveImportedApps(from source: IndexSet, to destination: Int) {
        guard _canReorderApps else { return }
        var apps = filteredImportedApps
        apps.move(fromOffsets: source, toOffset: destination)

        for (index, app) in apps.enumerated() {
            app.sortIndex = Int32(index)
        }
        Storage.shared.saveContext()
    }
}

// MARK: - Extension: Bulk Delete
extension LibraryView {
    private func bulkDeleteSelectedApps() {
        for app in selectedApps() {
            Storage.shared.deleteApp(for: app)
        }

        _selectedAppUUIDs.removeAll()
        _editMode = .inactive
    }
    
    /// Only rows on screen: apps hidden by search, scope or a collapsed section are never acted on.
    private func getAllApps() -> [AppInfoPresentable] {
        var allApps: [AppInfoPresentable] = []

        if _displaysSignedSection, _showsSignedRows {
            allApps.append(contentsOf: filteredSignedApps)
        }

        if _displaysImportedSection, _showsImportedRows {
            allApps.append(contentsOf: filteredImportedApps)
        }

        return allApps
    }

    private var areAllAppsSelected: Bool {
        let allUUIDs = Set(getAllApps().compactMap { $0.uuid })
        return !allUUIDs.isEmpty && allUUIDs.isSubset(of: _selectedAppUUIDs)
    }

    private func selectAllApps() {
        let allUUIDs = Set(getAllApps().compactMap { $0.uuid })
        if areAllAppsSelected {
            _selectedAppUUIDs.subtract(allUUIDs)
        } else {
            _selectedAppUUIDs.formUnion(allUUIDs)
        }
    }
}

// MARK: - Extension: Update Check
extension LibraryView {
    /// Manual only: pull to refresh or the menu. Reports up to date only after every source loaded.
    @MainActor
    private func _checkForUpdates() async {
        guard !_isCheckingUpdates else { return }
        _isCheckingUpdates = true
        defer { _isCheckingUpdates = false }

        let sources: [AltSource]
        var failures = 0
        do {
            try Storage.shared.requireReady()
            sources = try Storage.shared.context.fetch(AltSource.fetchRequest())
        } catch {
            sources = []
            failures += 1
        }
        let pass = UpdatePassObserver(checker: _updateChecker)
        let gitHub = GitHubSources.shared
        if failures == 0 {
            await SourcesViewModel.shared.fetchSources(sources, refresh: true)
        }
        for repository in gitHub.repositories {
            await gitHub.load(repository)
        }
        await SelfUpdateManager.shared.check()
        let selfCheckFailed = SelfUpdateManager.shared.lastCheckFailed
        guard await pass.wait(), !Task.isCancelled else { return }

        let loaded = SourcesViewModel.shared.sources
        let failed = SourcesViewModel.shared.failedSources
        failures += sources.filter { loaded[$0] == nil || failed.contains($0) }.count
            + gitHub.repositories.filter { gitHub.errors[$0] != nil }.count
            + (selfCheckFailed ? 1 : 0) + (_updateChecker.lastCheckFailed ? 1 : 0)
        if failures > 0 {
            Toast.error(.localized("Couldn't check %lld sources for updates. Check your connection and try again.", arguments: failures))
            return
        }

        let count = _updateChecker.updateCount + (_selfUpdater.available == nil ? 0 : 1)
        if count == 0 {
            Toast.success(.localized("Up to Date"))
        } else {
            Toast.info(.localized("%lld Updates Available", arguments: count), systemImage: "arrow.down.circle.fill")
        }
    }
}

/// Resolves once the update checker has published a pass covering the latest catalog change.
private final class UpdatePassObserver {
    // Main thread only: every observed publisher emits there and `wait` is main-actor isolated.
    private var _isPending = false
    private var _waiter: CheckedContinuation<Void, Never>?
    private var _subscription: AnyCancellable?

    @MainActor
    init(checker: AppUpdateChecker) {
        // Catalog invalidations can also publish updates; only a completed pass releases the wait.
        _subscription = Publishers.Merge3(
            SourcesViewModel.shared.$sources.dropFirst().map { _ in true },
            GitHubSources.shared.$releases.dropFirst().map { _ in true },
            checker.$lastCheckFailed.dropFirst().map { _ in false }
        )
        .sink { [weak self] isPending in self?._record(isPending) }
    }

    private func _record(_ isPending: Bool) {
        _isPending = isPending
        if !isPending { _resume() }
    }

    private func _resume() {
        let waiter = _waiter
        _waiter = nil
        waiter?.resume()
    }

    /// False when cancelled before the checker caught up.
    @MainActor
    func wait() async -> Bool {
        guard _isPending else { return true }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !_isPending {
                    continuation.resume()
                } else {
                    _waiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self._resume() }
        }
        return !Task.isCancelled
    }
}

// MARK: - Extension: View (Sort)
extension LibraryView {
    enum Scope: CaseIterable {
        case all
        case signed
        case imported
        case updates
        
        var displayName: String {
            switch self {
            case .all: return .localized("All")
            case .signed: return .localized("Signed")
            case .imported: return .localized("Imported")
            case .updates: return .localized("Updates")
            }
        }

        var systemImage: String {
            switch self {
            case .all: "square.grid.2x2"
            case .signed: "signature"
            case .imported: "square.and.arrow.down"
            case .updates: "arrow.down.circle"
            }
        }
    }
}

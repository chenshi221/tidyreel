import Foundation
import Testing
import TidyreelModels
import TidyreelPersistence
import TidyreelServices

struct StartupTests {
    /// Run this test alone in a fresh test process to include first-use framework costs.
    @Test @MainActor
    func measureStoreConstruction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.sqlite")
        let clock = ContinuousClock()
        let start = clock.now
        let initial = try SQLiteDatabase(url: url)
        let created = clock.now
        await initial.close()
        let reopen = clock.now
        let db = try SQLiteDatabase(url: url)
        let opened = clock.now
        let store = AppStore(db: db, prefs: .memory(), secrets: .memory(), tmdbCache: nil)
        let ready = clock.now
        print("Startup: create DB \(created - start), reopen DB \(opened - reopen), construct store \(ready - opened)")
        #expect(store.connections.isEmpty)
        store.shutdownSync()
    }

    @Test @MainActor
    func liveOpenRestoresPreferencesAndLoadsLegacyCardsOnDemand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let prefs = JsonPrefsStore(fileURL: try AppSupportPaths.prefsURL(in: directory))
        var settings = AppSettings()
        settings.appLanguage = .en
        settings.sidebarCollapsed = true
        prefs.saveSettings(settings)
        let local = ConnectionConfig(id: "disk", name: "Fixture", type: .local, endpoint: directory.path)
        prefs.saveConnections([local])
        let secrets = FileSecretStore(fileURL: try AppSupportPaths.secretsURL(in: directory))
        secrets.writeTmdbApiKey("fixture-key")

        let db = try SQLiteDatabase(url: AppSupportPaths.databaseURL(in: directory))
        let history = SQLiteTaskStore(db: db)
        let id: TaskId = "old"
        try await history.saveSummary(TaskSummary(
            id: id, connection: local.id, paths: ["/a"], mode: .inPlace,
            stage: .done, createdAt: Date()
        ))
        try await history.saveReview(
            id: id, scan: ScanResult(connection: local.id, roots: ["/a"], groups: []), decisions: [:]
        )
        try await db.execute("UPDATE tasks SET card_meta_json = NULL")
        await db.close()

        let store = try await AppStore.openLive(supportDirectory: directory)
        defer { store.shutdownSync() }
        #expect(store.connections == [local])
        #expect(store.isSidebarCollapsed)
        #expect(store.l10n == .en)
        #expect(store.settings.tmdbApiKey == "fixture-key")
        let deadline = ContinuousClock.now + .seconds(5)
        while store.tasks.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(store.tasks.map(\.id) == [id])
        #expect(store.taskCardMeta.isEmpty)
        #expect(try await store.database.query("SELECT card_meta_json FROM tasks") == [[.null]])

        async let first: Void = store.loadTaskCardMetaIfNeeded(id)
        async let second: Void = store.loadTaskCardMetaIfNeeded(id)
        _ = await (first, second)
        #expect(store.taskCardMeta[id] == TaskCardMeta())
        #expect(try await store.database.query("SELECT card_meta_json IS NOT NULL FROM tasks") == [[.integer(1)]])
    }

    @Test @MainActor
    func liveOpenLetsMainActorRunDuringDatabaseContention() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let writer = try SQLiteDatabase(url: AppSupportPaths.databaseURL(in: directory))
        defer { try? FileManager.default.removeItem(at: directory) }
        try await writer.executeScript("BEGIN IMMEDIATE")
        // A main-actor boot that synchronously waits for the writer would hit SQLite's busy timeout.
        let release = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(100))
            try await writer.executeScript("ROLLBACK")
        }
        let store = try await AppStore.openLive(supportDirectory: directory)
        defer { store.shutdownSync() }
        try await release.value
        await writer.close()
        #expect(!store.isDemoMode)
    }
}

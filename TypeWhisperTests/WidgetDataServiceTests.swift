import XCTest
@testable import TypeWhisper

final class WidgetDataServiceTests: XCTestCase {
    @MainActor
    func testBuildWidgetDataFromTranscriptionRecordsIsEncodableAndKeepsRecentHistoryFields() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let service = WidgetDataService(historyService: historyService)
        let now = Date()
        let newestID = UUID()
        let olderID = UUID()

        let newest = TranscriptionRecord(
            id: newestID,
            timestamp: now,
            rawText: "raw newest text",
            finalText: String(repeating: "new ", count: 30),
            appName: "Notes",
            appBundleIdentifier: "com.apple.Notes",
            durationSeconds: 12,
            engineUsed: "test-engine"
        )
        let older = TranscriptionRecord(
            id: olderID,
            timestamp: now.addingTimeInterval(-60),
            rawText: "older raw",
            finalText: "older final text",
            appName: "Mail",
            appBundleIdentifier: "com.apple.mail",
            durationSeconds: 6,
            engineUsed: "test-engine"
        )

        let data = service.buildWidgetData(records: [newest, older])
        let encoded = try JSONEncoder().encode(data)
        let decoded = try JSONDecoder().decode(WidgetData.self, from: encoded)

        XCTAssertEqual(decoded.recentHistory.count, 2)
        XCTAssertEqual(decoded.recentHistory[0].id, newestID)
        XCTAssertEqual(decoded.recentHistory[0].preview, String(newest.finalText.prefix(100)))
        XCTAssertEqual(decoded.recentHistory[0].appName, "Notes")
        XCTAssertEqual(decoded.recentHistory[0].bundleId, "com.apple.Notes")
        XCTAssertEqual(decoded.recentHistory[0].wordsCount, newest.wordsCount)
        XCTAssertEqual(decoded.recentHistory[1].id, olderID)
        XCTAssertEqual(decoded.stats.wordsToday, newest.wordsCount + older.wordsCount)
        XCTAssertEqual(decoded.stats.appsUsed, 2)
    }
}

import XCTest
@testable import TypeWhisper

final class WidgetDataServiceTests: XCTestCase {
    override func tearDown() {
        WidgetData.sharedFileURLOverride = nil
        super.tearDown()
    }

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

    func testWidgetDataSaveAndLoadRoundTripsThroughSharedJSONFile() throws {
        let directory = try TestSupport.makeTemporaryDirectory(prefix: "WidgetData")
        defer { TestSupport.remove(directory) }

        let fileURL = directory.appendingPathComponent(WidgetData.fileName)
        WidgetData.sharedFileURLOverride = fileURL
        let itemID = UUID()
        let data = WidgetData(
            stats: WidgetStatsData(
                wordsToday: 42,
                timeSavedToday: "1m",
                wordsThisWeek: 128,
                averageWPM: "96",
                appsUsed: 3
            ),
            chartPoints: [
                WidgetChartPoint(dateLabel: "Thu", date: Date(timeIntervalSince1970: 1_700_000_000), wordCount: 42),
            ],
            recentHistory: [
                WidgetHistoryItem(
                    id: itemID,
                    timestamp: Date(timeIntervalSince1970: 1_700_000_100),
                    preview: "saved widget preview",
                    appName: "TextEdit",
                    bundleId: "com.apple.TextEdit",
                    wordsCount: 3
                ),
            ],
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_200)
        )

        data.save()
        let loaded = WidgetData.load()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(loaded.stats.wordsToday, 42)
        XCTAssertEqual(loaded.stats.wordsThisWeek, 128)
        XCTAssertEqual(loaded.chartPoints.map(\.wordCount), [42])
        XCTAssertEqual(loaded.recentHistory.map(\.id), [itemID])
        XCTAssertEqual(loaded.recentHistory.first?.preview, "saved widget preview")
    }

    @MainActor
    func testHistoryChangeWritesWidgetJSONAndReloadsTimelines() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "WidgetHistory")
        let widgetDirectory = try TestSupport.makeTemporaryDirectory(prefix: "WidgetData")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(widgetDirectory)
        }

        let fileURL = widgetDirectory.appendingPathComponent(WidgetData.fileName)
        WidgetData.sharedFileURLOverride = fileURL
        let reloadExpectation = expectation(description: "Widget timelines reloaded")
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let service = WidgetDataService(historyService: historyService) {
            reloadExpectation.fulfill()
        }
        _ = service

        historyService.addRecord(
            rawText: "widget raw",
            finalText: "widget final text",
            appName: "TextEdit",
            appBundleIdentifier: "com.apple.TextEdit",
            durationSeconds: 3,
            language: "en",
            engineUsed: "test"
        )

        wait(for: [reloadExpectation], timeout: 3)
        let loaded = WidgetData.load()

        XCTAssertEqual(loaded.recentHistory.first?.preview, "widget final text")
        XCTAssertEqual(loaded.recentHistory.first?.appName, "TextEdit")
        XCTAssertEqual(loaded.stats.wordsToday, 3)
    }
}

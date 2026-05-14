import XCTest
@testable import TypeWhisper

final class ErrorLogServiceTests: XCTestCase {
    @MainActor
    func testRedactedDiagnosticMessageRemovesObviousLocalAPIAndPluginSecrets() {
        let message = """
        Authorization: Bearer local-api-secret
        x-typewhisper-api-token: widget-token
        api_key=openai-secret
        token: hf-plugin-secret
        """

        let redacted = ErrorLogService.redactedDiagnosticMessage(message)

        XCTAssertFalse(redacted.contains("local-api-secret"))
        XCTAssertFalse(redacted.contains("widget-token"))
        XCTAssertFalse(redacted.contains("openai-secret"))
        XCTAssertFalse(redacted.contains("hf-plugin-secret"))
        XCTAssertTrue(redacted.contains("Authorization: Bearer [REDACTED]"))
        XCTAssertTrue(redacted.contains("x-typewhisper-api-token: [REDACTED]"))
        XCTAssertTrue(redacted.contains("api_key=[REDACTED]"))
        XCTAssertTrue(redacted.contains("token: [REDACTED]"))
    }

    @MainActor
    func testAddingEntryPersistsOriginalMessageUnredacted() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = ErrorLogService(appSupportDirectory: appSupportDirectory)
        service.addEntry(message: "Authorization: Bearer persisted-secret", category: "api")

        let reloaded = ErrorLogService(appSupportDirectory: appSupportDirectory)

        XCTAssertEqual(reloaded.entries.first?.message, "Authorization: Bearer persisted-secret")
    }
}

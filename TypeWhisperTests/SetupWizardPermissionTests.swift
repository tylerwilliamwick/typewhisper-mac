import XCTest
@testable import TypeWhisper

final class SetupWizardPermissionTests: XCTestCase {
    func testMissingMicrophonePermissionShowsRecoveryWithoutResettingCompletedSetup() {
        let action = SetupWizardPermissionRecovery.launchAction(
            microphonePermissionGranted: false,
            setupWizardCompleted: true
        )

        XCTAssertTrue(action.shouldShowRecoveryUI)
        XCTAssertFalse(action.shouldResetSetupWizardCompleted)
    }

    func testGrantedMicrophonePermissionDoesNotShowRecoveryUI() {
        let action = SetupWizardPermissionRecovery.launchAction(
            microphonePermissionGranted: true,
            setupWizardCompleted: true
        )

        XCTAssertFalse(action.shouldShowRecoveryUI)
        XCTAssertFalse(action.shouldResetSetupWizardCompleted)
    }
}

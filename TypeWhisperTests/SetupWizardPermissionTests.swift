import XCTest
@testable import TypeWhisper

final class SetupWizardPermissionTests: XCTestCase {
    @MainActor
    func testPermissionRecoveryShowsSetupWizardWithoutMutatingCompletedSetup() throws {
        let defaults = UserDefaults.standard
        let completedValue = defaults.object(forKey: UserDefaultsKeys.setupWizardCompleted)
        let currentStepValue = defaults.object(forKey: UserDefaultsKeys.setupWizardCurrentStep)
        defer {
            restore(completedValue, forKey: UserDefaultsKeys.setupWizardCompleted)
            restore(currentStepValue, forKey: UserDefaultsKeys.setupWizardCurrentStep)
        }

        defaults.set(true, forKey: UserDefaultsKeys.setupWizardCompleted)
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "SetupWizardPermission")
        defer { TestSupport.remove(appSupportDirectory) }
        let viewModel = HomeViewModel(historyService: HistoryService(appSupportDirectory: appSupportDirectory))

        viewModel.showSetupWizardForPermissionRecovery()

        XCTAssertTrue(viewModel.showSetupWizard)
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.setupWizardCompleted))
    }

    @MainActor
    func testResetSetupWizardStillMarksSetupIncomplete() throws {
        let defaults = UserDefaults.standard
        let completedValue = defaults.object(forKey: UserDefaultsKeys.setupWizardCompleted)
        let currentStepValue = defaults.object(forKey: UserDefaultsKeys.setupWizardCurrentStep)
        defer {
            restore(completedValue, forKey: UserDefaultsKeys.setupWizardCompleted)
            restore(currentStepValue, forKey: UserDefaultsKeys.setupWizardCurrentStep)
        }

        defaults.set(true, forKey: UserDefaultsKeys.setupWizardCompleted)
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "SetupWizardPermission")
        defer { TestSupport.remove(appSupportDirectory) }
        let viewModel = HomeViewModel(historyService: HistoryService(appSupportDirectory: appSupportDirectory))

        viewModel.resetSetupWizard()

        XCTAssertTrue(viewModel.showSetupWizard)
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.setupWizardCompleted))
    }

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

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

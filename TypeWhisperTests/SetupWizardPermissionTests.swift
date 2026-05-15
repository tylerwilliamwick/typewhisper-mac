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

    func testHeadlessLaunchOptionsParseDedicatedAPIMode() throws {
        let options = try HeadlessLaunchOptions.parse([
            "/Applications/TypeWhisper.app/Contents/MacOS/TypeWhisper",
            "--headless-api",
            "--api-port",
            "9137",
            "--api-no-auth"
        ])

        XCTAssertTrue(options.isHeadlessAPI)
        XCTAssertEqual(options.port, 9137)
        XCTAssertFalse(options.requiresAuthentication)
    }

    func testHeadlessLaunchOptionsRejectInvalidPort() {
        XCTAssertThrowsError(try HeadlessLaunchOptions.parse([
            "TypeWhisper",
            "--headless-api",
            "--api-port",
            "99999"
        ])) { error in
            XCTAssertEqual(error as? HeadlessLaunchOptions.ParseError, .invalidPort("99999"))
        }
    }

    func testAppSupportDirectoryCanBeOverriddenByEnvironment() {
        let key = AppConstants.appSupportDirectoryEnvironmentKey
        let original = getenv(key).map { String(cString: $0) }
        let originalTestOverride = AppConstants.testAppSupportDirectoryOverride
        let override = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypeWhisperAppSupport-\(UUID().uuidString)", isDirectory: true)

        AppConstants.testAppSupportDirectoryOverride = nil
        setenv(key, override.path, 1)
        defer {
            AppConstants.testAppSupportDirectoryOverride = originalTestOverride
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertEqual(AppConstants.appSupportDirectory, override)
    }

    func testAppSupportDirectoryIgnoresBlankEnvironmentOverride() {
        let key = AppConstants.appSupportDirectoryEnvironmentKey
        let original = getenv(key).map { String(cString: $0) }
        let originalTestOverride = AppConstants.testAppSupportDirectoryOverride

        AppConstants.testAppSupportDirectoryOverride = nil
        setenv(key, "   ", 1)
        defer {
            AppConstants.testAppSupportDirectoryOverride = originalTestOverride
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertEqual(AppConstants.appSupportDirectory, AppConstants.defaultAppSupportDirectory)
    }

    func testAppSupportDirectoryTestOverrideTakesPrecedenceOverEnvironment() {
        let key = AppConstants.appSupportDirectoryEnvironmentKey
        let original = getenv(key).map { String(cString: $0) }
        let originalTestOverride = AppConstants.testAppSupportDirectoryOverride
        let testOverride = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypeWhisperTestOverride-\(UUID().uuidString)", isDirectory: true)
        let envOverride = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypeWhisperEnvOverride-\(UUID().uuidString)", isDirectory: true)

        AppConstants.testAppSupportDirectoryOverride = testOverride
        setenv(key, envOverride.path, 1)
        defer {
            AppConstants.testAppSupportDirectoryOverride = originalTestOverride
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertEqual(AppConstants.appSupportDirectory, testOverride)
    }

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

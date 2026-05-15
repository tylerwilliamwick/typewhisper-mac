import Foundation
import ApplicationServices
import AVFAudio

struct HeadlessLaunchOptions: Equatable {
    enum ParseError: Error, Equatable, LocalizedError {
        case missingPortValue
        case invalidPort(String)
        case unknownArgument(String)

        var errorDescription: String? {
            switch self {
            case .missingPortValue:
                return "--api-port requires a value."
            case .invalidPort(let value):
                return "Invalid --api-port value: \(value)."
            case .unknownArgument(let value):
                return "Unknown headless argument: \(value)."
            }
        }
    }

    let isHeadlessAPI: Bool
    let port: UInt16?
    let requiresAuthentication: Bool

    static func parse(_ arguments: [String] = CommandLine.arguments) throws -> HeadlessLaunchOptions {
        var isHeadlessAPI = false
        var port: UInt16?
        var requiresAuthentication = true
        var index = 1

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--headless-api":
                isHeadlessAPI = true
            case "--api-port":
                isHeadlessAPI = true
                let valueIndex = index + 1
                guard valueIndex < arguments.count else {
                    throw ParseError.missingPortValue
                }
                let value = arguments[valueIndex]
                guard let parsedPort = UInt16(value), parsedPort > 0 else {
                    throw ParseError.invalidPort(value)
                }
                port = parsedPort
                index += 1
            case "--api-no-auth":
                isHeadlessAPI = true
                requiresAuthentication = false
            case "--api-require-auth":
                isHeadlessAPI = true
                requiresAuthentication = true
            default:
                if argument.hasPrefix("--headless") || argument.hasPrefix("--api-") {
                    throw ParseError.unknownArgument(argument)
                }
            }
            index += 1
        }

        return HeadlessLaunchOptions(
            isHeadlessAPI: isHeadlessAPI,
            port: port,
            requiresAuthentication: requiresAuthentication
        )
    }
}

if CommandLine.arguments.contains("--request-accessibility-permission") {
    let options = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)
    print(trusted ? "accessibility=granted" : "accessibility=pending")
    exit(trusted ? 0 : 2)
}

if let insertIndex = CommandLine.arguments.firstIndex(of: "--smoke-accessibility-insert") {
    let valueIndex = insertIndex + 1
    guard valueIndex < CommandLine.arguments.count else {
        fputs("--smoke-accessibility-insert requires text.\n", stderr)
        exit(64)
    }

    let text = CommandLine.arguments[valueIndex]
    let deadline = Date().addingTimeInterval(10)
    var exitCode: Int32?

    Task { @MainActor in
        do {
            _ = try await TextInsertionService().insertText(text, preserveClipboard: true)
            print("accessibility_insert=ok")
            exitCode = 0
        } catch {
            fputs("accessibility_insert=failed: \(error.localizedDescription)\n", stderr)
            exitCode = 2
        }
    }

    while exitCode == nil && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }

    guard let exitCode else {
        fputs("accessibility_insert=failed: timed out\n", stderr)
        exit(124)
    }
    exit(exitCode)
}

if CommandLine.arguments.contains("--request-microphone-permission") {
    let permission = AVAudioApplication.shared.recordPermission
    if permission == .granted {
        print("microphone=granted")
        exit(0)
    }

    let semaphore = DispatchSemaphore(value: 0)
    var granted = false
    AVAudioApplication.requestRecordPermission {
        granted = $0
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 30)
    print(granted ? "microphone=granted" : "microphone=denied")
    exit(granted ? 0 : 2)
}

do {
    let headlessOptions = try HeadlessLaunchOptions.parse()
    if headlessOptions.isHeadlessAPI {
        Task { @MainActor in
            await ServiceContainer.shared.initializeHeadlessAPI(options: headlessOptions)
        }
        RunLoop.main.run()
        exit(0)
    }
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(64)
}

// Override Bundle.main's localization to support in-app language switching.
// This must happen before TypeWhisperApp.main() so that all String(localized:)
// calls resolve using the user's preferred language, not the system language.

private class OverrideBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        guard let lang = UserDefaults.standard.string(forKey: UserDefaultsKeys.preferredAppLanguage) else {
            return super.localizedString(forKey: key, value: value, table: tableName)
        }

        // Try language-specific .lproj first, then fall back to Base.lproj
        // (English is the source language and may live in Base.lproj or directly in Resources)
        let candidates = [lang, "Base"]
        for candidate in candidates {
            if let path = Bundle.main.path(forResource: candidate, ofType: "lproj"),
               let bundle = Bundle(path: path) {
                let result = bundle.localizedString(forKey: key, value: value, table: tableName)
                // If the bundle returned the key itself, the string wasn't found — try next
                if result != key { return result }
            }
        }

        // If the preferred language is the source language (English), return the key
        // as-is since it IS the English string for String(localized:).
        if lang == "en" {
            return value ?? key
        }

        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}

object_setClass(Bundle.main, OverrideBundle.self)

TypeWhisperApp.main()

import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class PluginRegistryServiceTests: XCTestCase {
    private let sdkCompatibilityVersion = "v1"

    func testFlatRegistryEntryWithoutReleasesDoesNotResolve() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.legacy",
                  "name": "Legacy Plugin",
                  "version": "1.0.5",
                  "minHostVersion": "1.2.0",
                  "author": "TypeWhisper",
                  "description": "Legacy flat entry",
                  "category": "utility",
                  "size": 42,
                  "downloadURL": "https://example.com/legacy.zip"
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertTrue(plugins.isEmpty)
    }

    func testMultiReleaseRegistryChoosesNewestCompatibleReleaseWithMatchingSDKCompatibilityVersion() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi",
                  "name": "Multi Plugin",
                  "author": "TypeWhisper",
                  "description": "Multi-release entry",
                  "category": "transcription",
                  "downloadCount": 100,
                  "releases": [
                    {
                      "version": "1.1.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/new.zip"
                    },
                    {
                      "version": "1.0.5",
                      "minHostVersion": "1.2.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/compatible.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.4",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.0.5")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/compatible.zip")
        XCTAssertEqual(plugins.first?.downloadCount, 100)
    }

    func testTopLevelReleaseMetadataDoesNotAffectMultiReleaseMatching() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.future",
                  "name": "Future Plugin",
                  "author": "TypeWhisper",
                  "description": "New releases are gated by host version.",
                  "category": "transcription",
                  "version": "9.9.9",
                  "minHostVersion": "1.0.0",
                  "sdkCompatibilityVersion": "v1",
                  "size": 1,
                  "downloadURL": "https://example.com/stale-top-level.zip",
                  "releases": [
                    {
                      "version": "1.2.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/requires-1.4.zip"
                    },
                    {
                      "version": "1.1.6",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/compatible-1.3.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let pre14Plugins = response.resolvedPlugins(
            appVersion: "1.3.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )
        let plugins14 = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(pre14Plugins.first?.version, "1.1.6")
        XCTAssertEqual(pre14Plugins.first?.downloadURL, "https://example.com/compatible-1.3.zip")
        XCTAssertEqual(plugins14.first?.version, "1.2.0")
        XCTAssertEqual(plugins14.first?.downloadURL, "https://example.com/requires-1.4.zip")
    }

    func testRegistryEntryDecodesMultipleCategoryIdentifiers() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi-capability",
                  "name": "Multi Capability Plugin",
                  "author": "TypeWhisper",
                  "description": "Transcribes and provides LLM processing.",
                  "category": "transcription",
                  "categories": ["transcription", "llm", "memory"],
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/plugin.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.category, "transcription")
        XCTAssertEqual(plugins.first?.categories, ["transcription", "llm", "memory"])
    }

    func testMultiReleaseRegistryRejectsReleaseWithMismatchedSDKCompatibilityVersionAtSameHostVersion() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi",
                  "name": "Multi Plugin",
                  "author": "TypeWhisper",
                  "description": "Multi-release entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.0.6",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v2",
                      "size": 12,
                      "downloadURL": "https://example.com/mismatched.zip"
                    },
                    {
                      "version": "1.0.5",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/matching.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.2",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.0.5")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/matching.zip")
    }

    func testMultiReleaseRegistryFiltersIncompatibleReleasesByArchitectureAndOS() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.arch",
                  "name": "Architecture Plugin",
                  "author": "TypeWhisper",
                  "description": "Architecture-sensitive entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.2.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "minOSVersion": "15.0",
                      "supportedArchitectures": ["arm64"],
                      "size": 20,
                      "downloadURL": "https://example.com/arm64-new.zip"
                    },
                    {
                      "version": "1.1.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "minOSVersion": "14.0",
                      "supportedArchitectures": ["x86_64"],
                      "size": 10,
                      "downloadURL": "https://example.com/intel-compatible.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let osVersion = OperatingSystemVersion(majorVersion: 14, minorVersion: 6, patchVersion: 0)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.4",
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            currentOSVersion: osVersion,
            architecture: "x86_64"
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.1.0")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/intel-compatible.zip")
    }

    func testRegistryEntryWithCloudHostingOverridesAPIKeyRequirementForClassification() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.openai",
                  "name": "OpenAI / ChatGPT",
                  "author": "TypeWhisper",
                  "description": "Cloud transcription plus OpenAI/ChatGPT prompts.",
                  "category": "transcription",
                  "hosting": "cloud",
                  "requiresAPIKey": false,
                  "releases": [
                    {
                      "version": "1.1.5",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/openai.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugin = try XCTUnwrap(response.resolvedPlugins(
            appVersion: "1.3.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        ).first)

        XCTAssertEqual(plugin.hosting, .cloud)
        XCTAssertEqual(plugin.requiresAPIKey, false)
        XCTAssertEqual(plugin.resolvedHosting, .cloud)
    }

    func testRegistryEntryWithoutHostingFallsBackToAPIKeyRequirementForClassification() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.remote",
                  "name": "Remote Plugin",
                  "author": "TypeWhisper",
                  "description": "Remote entry",
                  "category": "transcription",
                  "requiresAPIKey": true,
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/remote.zip"
                    }
                  ]
                },
                {
                  "id": "com.typewhisper.local",
                  "name": "Local Plugin",
                  "author": "TypeWhisper",
                  "description": "Local entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/local.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.3.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        let remote = try XCTUnwrap(plugins.first { $0.id == "com.typewhisper.remote" })
        let local = try XCTUnwrap(plugins.first { $0.id == "com.typewhisper.local" })
        XCTAssertNil(remote.hosting)
        XCTAssertEqual(remote.resolvedHosting, .cloud)
        XCTAssertNil(local.hosting)
        XCTAssertEqual(local.resolvedHosting, .local)
    }

    func testMalformedPluginEntryIsSkippedInsteadOfFailingEntireRegistry() throws {
        // A single bad entry (wrong type on a required field) must not empty
        // the marketplace: the decoder reports the error and keeps the rest.
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": 42,
                  "name": "Malformed plugin id",
                  "author": "Test",
                  "description": "Bad entry",
                  "category": "utility",
                  "releases": []
                },
                {
                  "id": "com.typewhisper.ok",
                  "name": "Good Plugin",
                  "author": "TypeWhisper",
                  "description": "Entry without releases",
                  "category": "utility",
                  "size": 10
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(response.plugins.count, 1)
        XCTAssertTrue(plugins.isEmpty)
    }

    func testRegistryFeedUsesV1ForPre14Builds() {
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.2.2",
                releaseChannel: .stable
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.2.2",
                releaseChannel: .releaseCandidate
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.2.2",
                releaseChannel: .daily
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.3.0",
                releaseChannel: .releaseCandidate
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.3.0",
                releaseChannel: .daily
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.3.0",
                releaseChannel: .stable
            ),
            .v1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.3.1",
                releaseChannel: .stable
            ),
            .v1
        )
    }

    func testRegistryFeedUsesCommunityFeedFor14PreviewAndStableBuilds() {
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.4.0-rc1",
                releaseChannel: .releaseCandidate
            ),
            .communityV1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.4.0",
                releaseChannel: .daily
            ),
            .communityV1
        )
        XCTAssertEqual(
            PluginRegistryService.registryFeed(
                appVersion: "1.4.0",
                releaseChannel: .stable
            ),
            .communityV1
        )
    }

    func testRegistryPluginSourceDefaultsToOfficialAndDecodesCommunity() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.official",
                  "name": "Official Plugin",
                  "author": "TypeWhisper",
                  "description": "Official entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/official.zip"
                    }
                  ]
                },
                {
                  "id": "com.community.volcengine",
                  "source": "community",
                  "name": "Community Plugin",
                  "author": "Community Author",
                  "description": "Community entry",
                  "category": "llm",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 12,
                      "downloadURL": "https://example.com/community.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.map(\.source), [.official, .community])
    }

    @MainActor
    func testFetchRegistryUsesReleaseChannelSpecificFeedAndWritesLastKnownGoodCache() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        let payload = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.cached",
                  "name": "Cached Plugin",
                  "author": "TypeWhisper",
                  "description": "Cacheable entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/cached.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        var requestedURL: URL?
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.3.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.releaseCandidate.rawValue,
            ],
            fetchData: { request in
                requestedURL = request.url
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (payload, response)
            }
        )

        await service.fetchRegistry(force: true)

        XCTAssertEqual(requestedURL?.absoluteString, "https://example.com/plugins-v1.json")
        XCTAssertEqual(service.fetchState, .loaded)
        XCTAssertEqual(service.registry.map(\.id), ["com.typewhisper.cached"])

        let cachedData = try Data(contentsOf: cacheDirectory.appendingPathComponent("plugins-v1.json"))
        let cachedResponse = try JSONDecoder().decode(PluginRegistryResponse.self, from: cachedData)
        XCTAssertEqual(cachedResponse.plugins.map(\.id), ["com.typewhisper.cached"])
    }

    @MainActor
    func testFetchRegistryFallsBackToLastKnownGoodCacheWhenRemoteFetchFails() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        let payload = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.cached",
                  "name": "Cached Plugin",
                  "author": "TypeWhisper",
                  "description": "Cacheable entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/cached.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )
        try payload.write(to: cacheDirectory.appendingPathComponent("plugins-v1.json"))

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.3.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.daily.rawValue,
            ],
            fetchData: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )

        await service.fetchRegistry(force: true)

        XCTAssertEqual(service.fetchState, .loaded)
        XCTAssertEqual(service.registry.map(\.id), ["com.typewhisper.cached"])
    }

    @MainActor
    func testInstallFromFileKeepsExistingBundleWhenPluginIsActive() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryAppSupport")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryIncoming")
        let modelManager = ServiceContainer.shared.modelManagerService
        let previousPluginManager: PluginManager? = PluginManager.shared
        defer {
            PluginManager.shared = previousPluginManager ?? PluginManager(appSupportDirectory: appSupportDirectory)
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            TestSupport.remove(incomingDirectory)
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)

        let pluginId = "com.typewhisper.active-install"
        let existingBundleURL = try makePluginBundle(
            at: PluginManager.shared.pluginsDirectory,
            bundleName: "ActiveInstall.bundle",
            pluginId: pluginId,
            pluginName: "Active Install Plugin"
        )
        let incomingBundleURL = try makePluginBundle(
            at: incomingDirectory,
            bundleName: "ActiveInstall.bundle",
            pluginId: pluginId,
            pluginName: "Active Install Plugin",
            version: "2.0.0"
        )
        let plugin = ActiveInstallPlugin()

        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Active Install Plugin",
                    version: "1.0.0",
                    principalClass: "ActiveInstallPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: existingBundleURL,
                isEnabled: true
            )
        ]

        let activity = modelManager.beginAutoUnloadActivity(for: plugin)
        defer {
            modelManager.endAutoUnloadActivity(activity)
            modelManager.cancelAutoUnloadState(for: plugin)
        }

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        do {
            try await service.installFromFile(incomingBundleURL)
            XCTFail("Installing over an active plugin should fail")
        } catch {
            XCTAssertEqual((error as NSError).domain, "PluginRegistry")
            XCTAssertEqual((error as NSError).code, 6)
        }

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: existingBundleURL.path),
            "Failed install must not remove the currently installed bundle"
        )
        XCTAssertEqual(PluginManager.shared.loadedPlugins.map(\.manifest.id), [pluginId])
    }

    @MainActor
    func testUninstallKeepsExistingBundleWhenPluginIsActive() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryAppSupport")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        let modelManager = ServiceContainer.shared.modelManagerService
        let previousPluginManager: PluginManager? = PluginManager.shared
        defer {
            PluginManager.shared = previousPluginManager ?? PluginManager(appSupportDirectory: appSupportDirectory)
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)

        let pluginId = "com.typewhisper.active-install"
        let existingBundleURL = try makePluginBundle(
            at: PluginManager.shared.pluginsDirectory,
            bundleName: "ActiveInstall.bundle",
            pluginId: pluginId,
            pluginName: "Active Install Plugin"
        )
        let plugin = ActiveInstallPlugin()

        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Active Install Plugin",
                    version: "1.0.0",
                    principalClass: "ActiveInstallPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: existingBundleURL,
                isEnabled: true
            )
        ]

        let activity = modelManager.beginAutoUnloadActivity(for: plugin)
        defer {
            modelManager.endAutoUnloadActivity(activity)
            modelManager.cancelAutoUnloadState(for: plugin)
        }

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        service.uninstallPlugin(pluginId)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: existingBundleURL.path),
            "Uninstall must not remove a plugin while it is active"
        )
        XCTAssertEqual(PluginManager.shared.loadedPlugins.map(\.manifest.id), [pluginId])
    }

    @MainActor
    func testInstallFromFileReplacesExistingBundleAndRefreshesLoadedRecord() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryAppSupport")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryIncoming")
        let previousPluginManager: PluginManager? = PluginManager.shared
        let pluginId = "com.typewhisper.marketplace-update"
        defer {
            UserDefaults.standard.removeObject(forKey: "plugin.\(pluginId).enabled")
            PluginManager.shared = previousPluginManager ?? PluginManager(appSupportDirectory: appSupportDirectory)
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            TestSupport.remove(incomingDirectory)
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        UserDefaults.standard.set(false, forKey: "plugin.\(pluginId).enabled")

        let existingBundleURL = try makePluginBundle(
            at: PluginManager.shared.pluginsDirectory,
            bundleName: "MarketplacePlugin.bundle",
            pluginId: pluginId,
            pluginName: "Marketplace Plugin",
            version: "1.0.0"
        )
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Marketplace Plugin",
                    version: "1.0.0",
                    principalClass: "NSObject"
                ),
                instance: ActiveInstallPlugin(),
                bundle: Bundle.main,
                sourceURL: existingBundleURL,
                isEnabled: false
            )
        ]

        let incomingBundleURL = try makePluginBundle(
            at: incomingDirectory,
            bundleName: "MarketplacePlugin.bundle",
            pluginId: pluginId,
            pluginName: "Marketplace Plugin",
            version: "2.0.0"
        )

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        try await service.installFromFile(incomingBundleURL)

        let installedManifest = try JSONDecoder().decode(
            PluginManifest.self,
            from: Data(contentsOf: existingBundleURL.appendingPathComponent("Contents/Resources/manifest.json"))
        )
        XCTAssertEqual(installedManifest.version, "2.0.0")
        XCTAssertEqual(PluginManager.shared.loadedPlugins.map(\.manifest.version), ["2.0.0"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: incomingBundleURL.path))
    }

    @MainActor
    func testDownloadAndInstallExtractsArchiveAndRefreshesLoadedRecord() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryAppSupport")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryIncoming")
        let previousPluginManager: PluginManager? = PluginManager.shared
        let pluginId = "com.typewhisper.marketplace-download"
        defer {
            UserDefaults.standard.removeObject(forKey: "plugin.\(pluginId).enabled")
            PluginManager.shared = previousPluginManager ?? PluginManager(appSupportDirectory: appSupportDirectory)
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            TestSupport.remove(incomingDirectory)
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        UserDefaults.standard.set(false, forKey: "plugin.\(pluginId).enabled")

        let incomingBundleURL = try makePluginBundle(
            at: incomingDirectory,
            bundleName: "MarketplaceDownload.bundle",
            pluginId: pluginId,
            pluginName: "Marketplace Download Plugin",
            version: "1.2.3"
        )
        let archiveURL = try makeZipArchive(containing: incomingBundleURL, in: incomingDirectory)
        let downloadURL = URL(string: "https://example.com/marketplace-download.zip")!
        var requestedURL: URL?
        var progressValues: [Double] = []

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) },
            downloadArchive: { url, onProgress in
                requestedURL = url
                onProgress(0.5)
                progressValues.append(0.5)
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/zip"]
                )!
                return (archiveURL, response)
            }
        )
        let plugin = RegistryPlugin(
            id: pluginId,
            source: .official,
            name: "Marketplace Download Plugin",
            version: "1.2.3",
            minHostVersion: "1.0.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            minOSVersion: nil,
            supportedArchitectures: nil,
            author: "TypeWhisper",
            description: "Marketplace ZIP install fixture",
            category: PluginCategory.utility.rawValue,
            categories: [PluginCategory.utility.rawValue],
            size: 10,
            downloadURL: downloadURL.absoluteString,
            iconSystemName: nil,
            requiresAPIKey: false,
            hosting: .local,
            descriptions: nil,
            downloadCount: nil
        )

        await service.downloadAndInstall(plugin)

        let installedBundleURL = PluginManager.shared.pluginsDirectory.appendingPathComponent("MarketplaceDownload.bundle", isDirectory: true)
        let installedManifest = try JSONDecoder().decode(
            PluginManifest.self,
            from: Data(contentsOf: installedBundleURL.appendingPathComponent("Contents/Resources/manifest.json"))
        )
        XCTAssertEqual(requestedURL, downloadURL)
        XCTAssertEqual(progressValues, [0.5])
        XCTAssertEqual(installedManifest.id, pluginId)
        XCTAssertEqual(installedManifest.version, "1.2.3")
        XCTAssertEqual(PluginManager.shared.loadedPlugins.map(\.manifest.id), [pluginId])
        XCTAssertEqual(PluginManager.shared.loadedPlugins.map(\.manifest.version), ["1.2.3"])
        XCTAssertNil(service.installStates[pluginId])
    }

    @MainActor
    func testUninstallDeletesBundlePluginDataAndEnabledPreference() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryAppSupport")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        let previousPluginManager: PluginManager? = PluginManager.shared
        let pluginId = "com.typewhisper.delete-data"
        defer {
            UserDefaults.standard.removeObject(forKey: "plugin.\(pluginId).enabled")
            PluginManager.shared = previousPluginManager ?? PluginManager(appSupportDirectory: appSupportDirectory)
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        UserDefaults.standard.set(true, forKey: "plugin.\(pluginId).enabled")

        let existingBundleURL = try makePluginBundle(
            at: PluginManager.shared.pluginsDirectory,
            bundleName: "DeleteData.bundle",
            pluginId: pluginId,
            pluginName: "Delete Data Plugin"
        )
        let pluginDataDirectory = appSupportDirectory
            .appendingPathComponent("PluginData", isDirectory: true)
            .appendingPathComponent(pluginId, isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDataDirectory, withIntermediateDirectories: true)
        try Data("persisted".utf8).write(to: pluginDataDirectory.appendingPathComponent("state.json"))

        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Delete Data Plugin",
                    version: "1.0.0",
                    principalClass: "ActiveInstallPlugin"
                ),
                instance: ActiveInstallPlugin(),
                bundle: Bundle.main,
                sourceURL: existingBundleURL,
                isEnabled: false
            )
        ]

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        service.uninstallPlugin(pluginId, deleteData: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: existingBundleURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pluginDataDirectory.path))
        XCTAssertNil(UserDefaults.standard.object(forKey: "plugin.\(pluginId).enabled"))
        XCTAssertTrue(PluginManager.shared.loadedPlugins.isEmpty)
    }

    private func makePluginBundle(
        at directory: URL,
        bundleName: String,
        pluginId: String,
        pluginName: String,
        version: String = "1.0.0",
        sdkCompatibilityVersion: String? = PluginSDKCompatibility.currentVersion,
        principalClass: String = "NSObject",
        category: String? = nil
    ) throws -> URL {
        let bundleURL = directory.appendingPathComponent(bundleName, isDirectory: true)
        let resourcesURL = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let manifest = PluginManifest(
            id: pluginId,
            name: pluginName,
            version: version,
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            principalClass: principalClass,
            category: category
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: resourcesURL.appendingPathComponent("manifest.json"))
        return bundleURL
    }

    private func makeZipArchive(containing bundleURL: URL, in directory: URL) throws -> URL {
        let archiveURL = directory.appendingPathComponent("\(UUID().uuidString).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-ck", "--keepParent", bundleURL.path, archiveURL.path]
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "PluginRegistryServiceTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create plugin ZIP archive"]
            )
        }

        return archiveURL
    }
}

private final class ActiveInstallPlugin: NSObject, TypeWhisperPlugin, @unchecked Sendable {
    static var pluginId: String { "com.typewhisper.active-install" }
    static var pluginName: String { "Active Install Plugin" }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
}

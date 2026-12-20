import Testing
@testable import dev_manager

@MainActor
struct AppLaunchTests {
    @Test func hostedBundleUsesTheEmptyApp() {
        #expect(AppLaunch.current == .testHost)
    }

    @Test func testLaunchDoesNotRequireTheSharedScheme() {
        #expect(AppLaunch(environment: ["XCTestConfigurationFilePath": "/tmp/host.xctestconfiguration"]) == .testHost)
        #expect(AppLaunch(environment: ["DEV_MANAGER_TEST_HOST": "1"]) == .testHost)
    }

    @Test func normalLaunchUsesTheProductionApp() {
        #expect(AppLaunch(environment: [:]) == .application)
        #expect(AppLaunch(environment: ["DEV_MANAGER_TEST_HOST": "0"]) == .application)
    }
}

import XCTest

final class AppIdentityTests: XCTestCase {
    func testHomebrewPathsOutliveUpgrades() {
        XCTAssertEqual(AppIdentityResolver.stablePath("/opt/homebrew/Cellar/node/26.1.0/bin/node"), "/opt/homebrew/opt/node/bin/node")
        XCTAssertEqual(AppIdentityResolver.stablePath("/usr/local/Cellar/gh/2.1/bin/gh"), "/usr/local/opt/gh/bin/gh")
        XCTAssertEqual(AppIdentityResolver.stablePath("/usr/local/bin/tool"), "/usr/local/bin/tool")
        XCTAssertEqual(AppIdentityResolver.stablePath("/x/Cellar/tool"), "/x/Cellar/tool")
    }

    func testSystemProcessIsApple() async throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["5"]
        try sleep.run()
        defer { sleep.terminate() }
        let found = await AppIdentityResolver().identity(of: sleep.processIdentifier)
        XCTAssertEqual(found?.app.key, "apple/com.apple.sleep")
        XCTAssertEqual(found?.app.name, "sleep")
        let missing = await AppIdentityResolver().identity(of: 99_999_999)
        XCTAssertNil(missing)
    }
}

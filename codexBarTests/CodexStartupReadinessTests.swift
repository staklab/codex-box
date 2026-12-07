import XCTest

final class CodexStartupReadinessTests: XCTestCase {
    func testOnlyMountedCurrentMainProcessPermitsTakeover() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // 跨 UTC 午夜启动。日志目录可能按启动日或首次写入日创建。
        let launch = Date(timeIntervalSince1970: 1_735_689_599)
        let now = launch.addingTimeInterval(2)
        let day = root.appendingPathComponent("2025/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let boot = "2025-01-01T00:00:00Z info [window-manager] window ready-to-show"
        let ready = "2025-01-01T00:00:01Z info [electron-message-handler] [startup][renderer] app routes mounted after 5041ms"
        let main = day.appendingPathComponent("codex-desktop-session-123-t0-i1-000000-0.log")
        try boot.write(to: main, atomically: true, encoding: .utf8)
        for name in ["codex-desktop-session-9123-t0-i1-000000-0.log", "codex-desktop-session-123-t5-i1-000000-0.log"] {
            try ready.write(to: day.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        XCTAssertFalse(CodexStartupReadiness.hasMountedRenderer(pid: 123, launchedAt: launch, now: now, logRoot: root))
        try ready.write(to: main, atomically: true, encoding: .utf8)
        XCTAssertTrue(CodexStartupReadiness.hasMountedRenderer(pid: 123, launchedAt: launch, now: now, logRoot: root))
    }
}

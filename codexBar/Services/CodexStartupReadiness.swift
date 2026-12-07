import Foundation

/// didLaunch 和窗口首次显示都早于 Codex 主程序初始化。只接受本次主进程的启动完成事件。
enum CodexStartupReadiness {
    nonisolated static func hasMountedRenderer(pid: Int32, launchedAt: Date, now: Date = Date(),
                                   logRoot: URL = FileManager.default.homeDirectoryForCurrentUser
                                    .appendingPathComponent("Library/Logs/com.openai.codex")) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy/MM/dd"
        let days = Set([formatter.string(from: launchedAt), formatter.string(from: now)])
        let marker = Data(" info [electron-message-handler] [startup][renderer] app routes mounted after ".utf8)
        for day in days {
            let directory = logRoot.appendingPathComponent(day)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.creationDateKey])) ?? []
            for file in files where file.lastPathComponent.hasPrefix("codex-desktop-")
                && file.lastPathComponent.contains("-\(pid)-t0-i1-") && file.pathExtension == "log" {
                guard let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate,
                      created >= launchedAt.addingTimeInterval(-1),
                      let handle = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? handle.close() }
                // 只检查启动阶段；无法确认就保留当前进程。
                if let prefix = try? handle.read(upToCount: 512 * 1024),
                   prefix.range(of: marker) != nil { return true }
            }
        }
        return false
    }
}

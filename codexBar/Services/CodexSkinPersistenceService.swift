import AppKit
import Combine
import Foundation
import ServiceManagement

/// 开机自启 + 主题持久化 + 自动接管 Codex 启动。
///
/// 背景：Codex 的界面配色改不了配置文件，只能注入（实测把 config.toml 的
/// surface 写成 #ff0000 界面仍是默认 #181818）。而注入需要 Codex 以调试端口启动，
/// 所以"皮肤一直在"这件事只能靠 codex-box 在你打开 Codex 时接管一次启动。
@MainActor
final class CodexSkinPersistenceService: ObservableObject {
    static let shared = CodexSkinPersistenceService()

    private enum Key {
        static let autoReapply = "codexbar.skin.autoReapply"
        static let takeOverLaunch = "codexbar.skin.takeOverLaunch"
    }

    /// codex-box 启动时自动把上次的主题重新注入
    @Published var autoReapplyOnStart: Bool {
        didSet { UserDefaults.standard.set(self.autoReapplyOnStart, forKey: Key.autoReapply) }
    }

    /// 侦测到 Codex 被直接打开（没有调试端口）时，接管重启并注入
    @Published var takeOverCodexLaunch: Bool {
        didSet {
            UserDefaults.standard.set(self.takeOverCodexLaunch, forKey: Key.takeOverLaunch)
            self.updateLaunchObserver()
        }
    }

    /// 开机自启（登录项）
    @Published private(set) var launchAtLogin: Bool = false

    private var launchObserver: NSObjectProtocol?
    private var isTakingOver = false

    init() {
        let defaults = UserDefaults.standard
        self.autoReapplyOnStart = defaults.object(forKey: Key.autoReapply) as? Bool ?? true
        self.takeOverCodexLaunch = defaults.object(forKey: Key.takeOverLaunch) as? Bool ?? false
        self.launchAtLogin = Self.readLaunchAtLogin()
        self.updateLaunchObserver()
    }

    // MARK: - 开机自启

    private static func readLaunchAtLogin() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        guard #available(macOS 13.0, *) else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        self.launchAtLogin = Self.readLaunchAtLogin()
    }

    // MARK: - 启动时重新应用

    /// codexbar 启动后调用。上次应用过主题就重新注入一次。
    func reapplyIfNeeded(
        themeService: CodexThemeService,
        injection: CodexSkinInjectionService
    ) async {
        guard self.autoReapplyOnStart,
              let themeID = themeService.state.appliedThemeID,
              themeService.installedTheme(id: themeID) != nil
        else { return }

        // Codex 没在跑就不打扰；等它被打开时由接管逻辑处理
        guard NSWorkspace.shared.runningApplications
            .contains(where: { $0.bundleIdentifier == "com.openai.codex" }) else { return }

        // codex-box 自身更新/重启时，Codex 很可能已经带调试端口运行。
        // 此时只需热注入，绝不能再调用 launchCodexWithDebugging() 重启桌面端。
        if await injection.hasLiveDebugTarget() {
            try? await injection.injectSkin(themeID: themeID, themeService: themeService)
            return
        }

        // 自动恢复只复用现有连接；需要重新启动时由用户主动应用主题。
    }

    // MARK: - 接管 Codex 启动

    private func updateLaunchObserver() {
        if let launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(launchObserver)
            self.launchObserver = nil
        }
        guard self.takeOverCodexLaunch else { return }

        self.launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication,
                application.bundleIdentifier == "com.openai.codex" else { return }
            Task { @MainActor in
                await self?.handleCodexLaunched(application)
            }
        }
    }

    private func handleCodexLaunched(_ application: NSRunningApplication) async {
        let injection = CodexSkinInjectionService.shared
        guard !self.isTakingOver, !injection.isStartingDebugSession,
              let launchedAt = application.launchDate else { return }
        let themeService = CodexThemeService.shared
        guard let themeID = themeService.state.appliedThemeID,
              themeService.installedTheme(id: themeID) != nil else { return }

        self.isTakingOver = true
        defer { self.isTakingOver = false }

        // 正常打开时先让主程序完成初始化，超时或用户退出时保留用户的启动选择。
        let pid = application.processIdentifier
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            guard self.takeOverCodexLaunch, !application.isTerminated,
                  !injection.isStartingDebugSession, themeService.state.appliedThemeID == themeID else { return }
            let ready = await Task.detached(priority: .utility) {
                CodexStartupReadiness.hasMountedRenderer(pid: pid, launchedAt: launchedAt)
            }.value
            if ready {
                guard self.takeOverCodexLaunch, !application.isTerminated,
                      themeService.state.appliedThemeID == themeID else { return }
                do {
                    _ = try await injection.launchCodexWithDebugging(replacing: application)
                    try await injection.injectSkin(themeID: themeID, themeService: themeService)
                } catch { return }
                return
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}

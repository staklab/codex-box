import AppKit
import Combine
import Foundation

/// 壁纸/皮肤注入服务（CDP）。
///
/// ⚠️ 安全边界，改动前务必读完：
/// 本服务需要以 `--remote-debugging-port` 启动 Codex 桌面版，并通过 Chrome DevTools Protocol
/// 往渲染进程注入 CSS。这会在 127.0.0.1 上开一个调试端口，**任何本地进程都能连上去
/// 完全控制该应用窗口**（读取页面内容、执行任意 JS）。这是壁纸功能的固有代价，
/// 换个 App 实现也一样——风险来自注入本身，不来自谁实现它。
///
/// 因此本服务的设计原则：
/// 1. 默认关闭，只有用户显式开启才启动带调试端口的实例；
/// 2. 端口绑定 127.0.0.1，且随机化，不用固定的 9229；
/// 3. 只注入样式，不注入任何会回传数据的脚本；
/// 4. 配色/字体走 `CodexThemeService` 的原生 config.toml 路径，不依赖本服务。
///    即使从不开启注入，主题的颜色部分依然生效。
@MainActor
final class CodexSkinInjectionService: ObservableObject {
    static let shared = CodexSkinInjectionService()

    enum Status: Equatable {
        case idle
        case launching
        case connected(port: Int)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle

    private static let persistedDebugPortKey = "codexbox.skin.debugPort"

    /// 深色模式下主表面（对话区、卡片）的不透明度。
    static let darkSurfaceAlpha = 0.55

    /// 深色模式下次级面板（侧栏、输入框底）的不透明度。
    static let darkPanelAlpha = 0.45

    /// 浅色模式的大面积容器保持透明，这组低 alpha 仅承托卡片、选中项等局部表面。
    static let lightSurfaceAlpha = 0.14
    static let lightPanelAlpha = 0.10

    /// `#rrggbb` → `rgba(r, g, b, a)`。支持 3/6/8 位十六进制。
    static func rgbaString(from value: String?, alpha: Double) -> String? {
        guard let normalized = CodexThemeService.normalizedHex(value) else { return nil }
        var hex = normalized.dropFirst()
        if hex.count == 3 {
            hex = Substring(hex.map { "\($0)\($0)" }.joined())
        }
        guard hex.count >= 6, let value = UInt32(hex.prefix(6), radix: 16) else { return nil }
        let red = (value >> 16) & 0xFF
        let green = (value >> 8) & 0xFF
        let blue = value & 0xFF
        return "rgba(\(red), \(green), \(blue), \(alpha))"
    }

    private let session: URLSession
    private var debugPort: Int?
    private(set) var isStartingDebugSession = false

    init(session: URLSession? = nil) {
        self.session = session ?? Self.makeLoopbackSession()
        let persistedPort = UserDefaults.standard.integer(forKey: Self.persistedDebugPortKey)
        self.debugPort = persistedPort > 0 ? persistedPort : nil
    }

    private static func makeLoopbackSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // 系统代理可能会接管 127.0.0.1，表现为端口明明监听却无法读取 /json。
        // CDP 只访问本机回环地址，明确关闭所有代理类型。
        configuration.connectionProxyDictionary = [
            "HTTPEnable": false,
            "HTTPSEnable": false,
            "SOCKSEnable": false,
        ]
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration)
    }

    // MARK: - 启动

    /// 以调试端口启动 Codex 桌面版。已在运行的实例注入不进去，必须由本方法启动。
    func launchCodexWithDebugging(replacing expected: NSRunningApplication? = nil) async throws -> Int {
        guard !self.isStartingDebugSession else {
            throw CodexThemeError.downloadFailed("Codex 正在启动")
        }
        self.isStartingDebugSession = true
        defer { self.isStartingDebugSession = false }
        if await self.hasLiveDebugTarget(), let port = self.debugPort {
            self.status = .connected(port: port)
            return port
        }
        self.status = .launching

        let port = Int.random(in: 49_152...65_535)
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
            ?? Self.fallbackAppURL() else {
            self.status = .failed("找不到 Codex 桌面版")
            throw CodexThemeError.configMissing
        }

        // 已在运行的实例必须先退出：macOS 对运行中的应用只会激活，不会应用新的启动参数，
        // 调试端口也就不会打开。
        try await self.terminateRunningCodex(expected: expected)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.arguments = ["--remote-debugging-port=\(port)"]

        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        self.debugPort = port
        UserDefaults.standard.set(port, forKey: Self.persistedDebugPortKey)

        // 等待调试端口就绪
        for _ in 0..<40 {
            if (try? await self.pageTargets(port: port))?.isEmpty == false {
                self.status = .connected(port: port)
                return port
            }
            try? await Task.sleep(for: .milliseconds(500))
        }

        self.status = .failed("调试端口未就绪（应用可能禁用了远程调试）")
        throw CodexThemeError.downloadFailed("remote debugging port \(port) not ready")
    }

    /// 请求正在运行的 Codex 正常退出，并等待其真正结束。
    /// 用 `terminate()` 而非 `forceTerminate()`，让应用有机会保存状态。
    private func terminateRunningCodex(expected: NSRunningApplication?) async throws {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == "com.openai.codex" }
        if let expected {
            guard !expected.isTerminated, running.count == 1,
                  running.first?.processIdentifier == expected.processIdentifier else {
                throw CancellationError()
            }
        }
        guard running.isEmpty == false else { return }

        for application in running where !application.terminate() && !application.isTerminated {
            throw CodexThemeError.downloadFailed("Codex 未接受退出请求")
        }

        for _ in 0..<40 {
            let stillRunning = NSWorkspace.shared.runningApplications
                .contains { $0.bundleIdentifier == "com.openai.codex" }
            if stillRunning == false { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CodexThemeError.downloadFailed("等待 Codex 退出超时")
    }

    private static func fallbackAppURL() -> URL? {
        let candidate = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    // MARK: - CDP 目标发现

    struct CDPTarget: Decodable {
        let id: String
        let type: String
        let title: String
        let url: String
        let webSocketDebuggerUrl: String?
    }

    /// 当前是否已有可注入的调试目标。
    /// 用来判断一个刚启动的 Codex 是不是由 codex-box 拉起的——
    /// 是的话就不必再接管重启。
    func hasLiveDebugTarget() async -> Bool {
        let cached = self.debugPort
        if let cached, (try? await self.pageTargets(port: cached))?.contains(where: Self.isMainPageTarget) == true {
            return true
        }
        if let actual = Self.discoverRunningDebugPort(), actual != cached,
           (try? await self.pageTargets(port: actual))?.contains(where: Self.isMainPageTarget) == true {
            self.debugPort = actual
            return true
        }
        self.debugPort = nil
        UserDefaults.standard.removeObject(forKey: Self.persistedDebugPortKey)
        return false
    }

    /// 返回 Codex 桌面主渲染页。线程控制与皮肤共用同一个受控 CDP 连接，
    /// 不另启 app-server，也不接触认证文件。
    func mainPageTarget() async throws -> CDPTarget {
        for attempt in 0..<2 {
            if self.debugPort == nil { self.debugPort = Self.discoverRunningDebugPort() }
            guard let port = self.debugPort else {
                throw CodexThemeError.downloadFailed("Codex 未开放可用调试连接")
            }
            let targets: [CDPTarget]
            do {
                targets = try await self.pageTargets(port: port)
            } catch {
                self.debugPort = nil
                UserDefaults.standard.removeObject(forKey: Self.persistedDebugPortKey)
                if attempt == 1 { throw error }
                continue
            }
            let main = targets.filter(Self.isMainPageTarget)
            var observations: [(target: CDPTarget, focused: Bool, lastFocus: Double)] = []
            for target in main {
                guard let url = target.webSocketDebuggerUrl.flatMap(URL.init(string:)) else { continue }
                let value = try? await self.evaluate(javascript: Self.windowFocusScript,
                    webSocketURL: url, awaitPromise: false, timeout: 2)
                let state = value as? [String: Any]
                observations.append((target, state?["focused"] as? Bool ?? false,
                    state?["lastFocus"] as? Double ?? 0))
            }
            if main.count == 1, let target = main.first { return target }
            if let index = Self.activeWindowIndex(observations.map { ($0.focused, $0.lastFocus) }) {
                return observations[index].target
            }
            throw CodexThemeError.downloadFailed("请先点击需要控制的 Codex 窗口，再打开 codex-box。")
        }
        throw CodexThemeError.downloadFailed("Codex 调试连接不可用")
    }

    static func isMainPageTarget(_ target: CDPTarget) -> Bool {
        guard target.type == "page", let url = URLComponents(string: target.url) else { return false }
        return url.scheme == "app" && url.host == "-" && url.path == "/index.html"
    }

    // 菜单弹出时 Codex 会失去焦点，因此记录最后一次真正获得焦点的窗口。
    // 记录存在各自页面内，关闭或重新加载页面后自动失效。
    static let windowFocusScript = """
    (() => {
      if (!window.__codexBoxWindowFocus) {
        const state = {lastFocus: 0};
        window.__codexBoxWindowFocus = state;
        window.addEventListener('focus', () => { state.lastFocus = Date.now(); });
      }
      const focused = document.hasFocus();
      if (focused) window.__codexBoxWindowFocus.lastFocus = Date.now();
      return {focused, lastFocus: window.__codexBoxWindowFocus.lastFocus};
    })()
    """

    static func activeWindowIndex(_ states: [(focused: Bool, lastFocus: Double)]) -> Int? {
        let focused = states.indices.filter { states[$0].focused }
        if focused.count == 1 { return focused[0] }
        guard focused.isEmpty, let latest = states.map(\.lastFocus).max(), latest > 0 else { return nil }
        let matches = states.indices.filter { states[$0].lastFocus == latest }
        return matches.count == 1 ? matches[0] : nil
    }

    /// 从正在监听的 ChatGPT/Codex 进程发现调试端口。
    /// 这是对 UserDefaults 持久化端口的兜底，避免 codex-box 自身更新后误重启桌面端。
    private static func discoverRunningDebugPort() -> Int? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let data: Data
        do {
            try process.run()
            data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: .newlines) where line.hasPrefix("ChatGPT") {
            guard let range = line.range(of: #"127\.0\.0\.1:(\d+) \(LISTEN\)"#, options: .regularExpression) else {
                continue
            }
            let matched = String(line[range])
            guard let colon = matched.firstIndex(of: ":"),
                  let space = matched[colon...].firstIndex(of: " "),
                  let port = Int(matched[matched.index(after: colon)..<space]) else { continue }
            UserDefaults.standard.set(port, forKey: Self.persistedDebugPortKey)
            return port
        }
        return nil
    }

    func evaluateDesktop(javascript: String, awaitPromise: Bool = true, timeout: TimeInterval = 15) async throws -> Any? {
        let target = try await self.mainPageTarget()
        guard let wsURL = target.webSocketDebuggerUrl.flatMap(URL.init(string:)) else {
            throw CodexThemeError.downloadFailed("Codex 调试目标缺少 WebSocket 地址")
        }
        return try await self.evaluate(
            javascript: javascript,
            webSocketURL: wsURL,
            awaitPromise: awaitPromise,
            timeout: timeout
        )
    }

    func pageTargets(port: Int) async throws -> [CDPTarget] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        // 调试端口是本机回环，必须绕过系统代理，否则会被代理拦截
        request.networkServiceType = .responsiveData

        let (data, _) = try await self.session.data(for: request)
        let targets = try JSONDecoder().decode([CDPTarget].self, from: data)
        return targets.filter { $0.type == "page" && $0.webSocketDebuggerUrl != nil }
    }

    // MARK: - 注入

    /// 把主题的壁纸与 CSS 注入到桌面主页面。
    func injectSkin(themeID: String, themeService: CodexThemeService) async throws {
        guard let port = self.debugPort else {
            throw CodexThemeError.downloadFailed("尚未以调试端口启动 Codex")
        }
        let definition = try themeService.loadDefinition(id: themeID)
        let css = try self.buildCSS(themeID: themeID, definition: definition, themeService: themeService)

        let targets = try await self.pageTargets(port: port)
        for target in targets where Self.isMainPageTarget(target) {
            guard let wsURL = target.webSocketDebuggerUrl.flatMap(URL.init(string:)) else { continue }
            _ = try await self.evaluate(
                javascript: try Self.installerJS(css: css),
                webSocketURL: wsURL,
                awaitPromise: false
            )
        }
    }

    /// 移除注入的样式（不需要重启应用）。
    func removeSkin() async throws {
        guard await self.hasLiveDebugTarget(), let port = self.debugPort else { return }
        let targets = try await self.pageTargets(port: port)
        let js = """
        (async () => {
          const settingsCleanup = window.__codexboxSkinSettings?.restore();
          delete window.__codexboxSkinSettings;
          window.__codexbarSkinAppearance?.restore();
          delete window.__codexbarSkinAppearance;
          const el = document.getElementById('codexbar-skin');
          if (el) el.remove();
          await settingsCleanup;
          return 'removed';
        })()
        """
        for target in targets {
            guard let wsURL = target.webSocketDebuggerUrl.flatMap(URL.init(string:)) else { continue }
            _ = try await self.evaluate(javascript: js, webSocketURL: wsURL, awaitPromise: true)
        }
    }

    private func buildCSS(
        themeID: String,
        definition: CodexThemeDefinition,
        themeService: CodexThemeService
    ) throws -> String {
        let colors = definition.colors
        var rules: [String] = []

        // 覆盖 Codex 真正用来渲染界面的 CSS 变量。
        //
        // 重要教训：`config.toml` 里的 `[desktop.appearance*ChromeTheme]` **不驱动界面配色**。
        // 实测把 surface 写成 #ff0000 重启后，界面仍是默认的 #181818；
        // 那张表只有 `opaqueWindows` 之类的窗口属性会生效。
        // 界面配色来自下面这组变量，只能通过注入覆盖。
        // 遮罩取自**应用自身的明暗模式**，而不是主题的明暗。
        //
        // 这是反复试错换来的结论：早先用主题背景色去覆盖 surface 和文字色，
        // 浅色主题（背景 #f1f7f3、文字 #24332e）套在深色模式的 Codex 上，
        // 会与应用自己的「浅色文字」配对方式打架——要么首页卡片变成实心白块，
        // 要么正文糊得读不清。壁纸才是主题的视觉主体，配色只负责点缀。
        //
        // 因此：遮罩按模式给中性色（保证对比度），主题色只用于强调与 diff。
        var accents: [String] = []
        func put(_ name: String, _ value: String?) {
            guard let hex = CodexThemeService.normalizedHex(value) else { return }
            accents.append("  \(name): \(hex) !important;")
        }
        put("--wb-focus", colors.accent)
        put("--diffs-addition-color-override", colors.secondary)
        put("--diffs-deletion-color-override", colors.highlight)

        // 兼容桌面端的 class 与 data-theme 两套外观标记。
        rules.append("""
        :is(.electron-dark, [data-theme="dark"]) {
          --cb-scrim: rgba(24, 24, 24, \(Self.darkSurfaceAlpha));
          --cb-scrim-2: rgba(20, 20, 20, \(Self.darkPanelAlpha));
          --codexbox-skin-glass: rgba(18, 20, 20, 0.18);
        }
        :is(.electron-light, [data-theme="light"]) {
          --cb-scrim: rgba(245, 245, 247, \(Self.lightSurfaceAlpha));
          --cb-scrim-2: rgba(240, 240, 242, \(Self.lightPanelAlpha));
          --codexbox-skin-glass: rgba(248, 250, 249, 0.14);
        }
        :root, :is(.electron-dark, [data-theme="dark"]), :is(.electron-light, [data-theme="light"]) {
          --wb-surface-primary: var(--cb-scrim) !important;
          --color-background-surface: var(--cb-scrim) !important;
          --wb-surface-secondary: var(--cb-scrim-2) !important;
          --color-background-surface-under: var(--cb-scrim-2) !important;
        \(accents.joined(separator: "\n"))
        }

        /* 大面积容器在深浅模式下都保持透明。侧栏自带 70% 模式底色，main 又从
           侧栏边界开始而实际内容晚 16px 起步；分别着色会形成左上色块和竖向分隔带。 */
        :is(.electron-light, [data-theme="light"]) .app-shell-left-panel,
        :is(.electron-dark, [data-theme="dark"]) .app-shell-left-panel,
        :is(.electron-light, [data-theme="light"]) main.bg-surface,
        :is(.electron-dark, [data-theme="dark"]) main.bg-surface,
        :is(.electron-light, [data-theme="light"]) main:is([class*="_MainContentSurface_"], [data-app-shell-main-surface]),
        :is(.electron-dark, [data-theme="dark"]) main:is([class*="_MainContentSurface_"], [data-app-shell-main-surface]),
        :is(.electron-light, [data-theme="light"]) header.h-toolbar,
        :is(.electron-dark, [data-theme="dark"]) header.h-toolbar,
        :is(.electron-light, [data-theme="light"]) header[class*="h-toolbar"],
        :is(.electron-dark, [data-theme="dark"]) header[class*="h-toolbar"] {
          background: transparent !important;
          border-color: transparent !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }

        /* 新版窗口将页面底色移到了 frame/page-surface，并在工作区追加背景伪元素。
           只清理外壳底色，保留局部卡片、菜单和输入框自己的表面。 */
        [data-app-shell-frame][data-app-shell-workspace-tab-chrome],
        [data-app-shell-page-surface="true"],
        [data-app-shell-surface-backing],
        [data-app-shell-main-surface],
        [data-app-shell-main-titlebar],
        [data-app-shell-left-panel-appearance],
        [data-app-shell-main-surface] [class*="_WorkspaceContent_"]::before {
          background: transparent !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }

        /* 设置详情沿用 full-bleed 布局，但另有 electron:bg-surface 的整页容器。
           用直属滚动区限定页面层，避免把设置项、弹窗或预览卡片一起变透明。 */
        [data-app-shell-main-content-layout="full-bleed"]
        [class~="electron:bg-surface"].flex.h-full.min-h-0.flex-col:has(> .scrollbar-stable.overflow-y-auto) {
          background: transparent !important;
        }

        /* 空间浏览页的站点列表另有整页、内容区和 tabpanel 三层 surface。
           按页面布局限定背景层，网站缩略图、内容预览和控件继续使用原有表面。 */
        [data-app-shell-main-surface] .flex.h-full.min-h-0.flex-col.bg-surface:has([data-app-shell-inline-page-header]),
        [data-app-shell-main-surface] [data-app-shell-inline-page-header] .mx-auto.flex.w-full.flex-1.flex-col.bg-surface:is(.min-h-0, .min-h-full),
        [data-app-shell-main-surface] [data-app-shell-inline-page-header] [data-sticky]:is([data-expand-search], [class*="_shell_"])::before,
        [data-app-shell-main-surface] [data-app-shell-inline-page-header] .sticky.z-30.bg-surface,
        [data-app-shell-main-surface] [data-app-shell-inline-page-header] .sticky.z-30.bg-surface::after {
          background: transparent !important;
        }

        /* 资料空间的文件标签单独绘制页面和预览底板。表格画布及文档内容保留自身底色。 */
        [data-app-shell-tab-panel-controller][data-tab-id^="spaces-file-"] > .h-full.flex-col.bg-surface,
        [data-app-shell-tab-panel-controller][data-tab-id^="spaces-file-"] > .h-full.flex-col.bg-surface > .flex-1 > .h-full > section.h-full.bg-surface,
        [data-app-shell-tab-panel-controller][data-tab-id^="spaces-file-"] :is([data-codex-popcorn-editor], [data-artifact-search-surface]).bg-token-bg-primary,
        [data-app-shell-tab-panel-controller][data-tab-id^="spaces-file-"] :is([data-testid="popcorn-formula-bar"], [data-testid="popcorn-pages-bar"]).bg-token-bg-primary {
          background: transparent !important;
        }

        /* 设置分组通过内联变量或不同 variant 的 utility 着色。
           仅在设置布局内替换卡片表面，保持边界、行分隔和按钮状态；
           模式变量让已打开的卡片在明暗切换时同步更新。 */
        [data-density][class~="group/settings"] {
          --color-background-panel: var(--codexbox-skin-glass) !important;
        }

        [data-density][class~="group/settings"] .flex.flex-col.rounded-2xl:is(
          [style*="--color-background-panel"],
          [class~="bg-surface-secondary/92"],
          [class~="dark:bg-surface-secondary/92"],
          [class~="bg-(--color-background-primary-soft-alpha)/50"]
        ) {
          background: var(--codexbox-skin-glass) !important;
          -webkit-backdrop-filter: blur(6px) !important;
          backdrop-filter: blur(6px) !important;
        }

        /* 设置面板的平铺分组自行指定透明表面，让壁纸连续显示到行分隔线。 */
        [data-settings-panel] [data-density][class~="group/settings"] .flex.flex-col.rounded-2xl[style*="--settings-surface-background"] {
          background: var(--settings-surface-background, var(--codexbox-skin-glass)) !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }

        /* 个人资料的独立页面以 bg-surface 铺底，用资料滚动区限定页面层。
           设置中的代码审查通过独立 webview 渲染，宿主底色也应透出壁纸。 */
        [data-app-shell-main-surface] .flex.h-full.min-h-0.flex-col:is(.bg-surface, [class~="electron:bg-surface"]):has(> .scrollbar-stable[data-profile-scroll]),
        [data-app-shell-main-surface] [data-profile-scroll] > [class*="_shell_"]::before,
        [data-density][class~="group/settings"] [data-mcp-app-portal-target] [class~="group/mcp-app"],
        [data-density][class~="group/settings"] [data-mcp-app-portal-target] [class~="group/mcp-app"] > webview {
          background: transparent !important;
        }

        [data-app-shell-main-surface] .flex.h-full.min-h-0.flex-col:has(> .scrollbar-stable[data-profile-scroll]) > .relative.z-30.shrink-0.border-b[class~="bg-surface/80"] {
          background: var(--codexbox-skin-glass) !important;
        }

        /* 代码审查的 PR 文档既可能在页面内，也可能移到全局嵌入宿主。
           用文档标题限定审查宿主，跨文档样式由 skin-settings-webviews.js 同步。 */
        [data-mcp-extension-surface],
        :is([data-embedded-frame-host-root], [data-mcp-app-portal-target]) [class~="group/mcp-app"]:has(> webview:is([title="Code Review" i], [title="代码审查"])),
        :is([data-embedded-frame-host-root], [data-mcp-app-portal-target]) [class~="group/mcp-app"] > webview:is([title="Code Review" i], [title="代码审查"]) {
          background: transparent !important;
        }

        /* 精选作品空卡片和用量图的零级底色透出壁纸；非零刻度继续沿用图表配色。
           覆盖图表自身的内联变量，使每天、每周、累计及悬停状态一致。 */
        [data-profile-scroll] [class*="_showcaseEmptyState_"] {
          background: var(--codexbox-skin-glass) !important;
        }
        [data-profile-scroll] [role="img"][style*="--profile-usage-level-0"] {
          --profile-usage-level-0: var(--codexbox-skin-glass) !important;
        }

        /* 设置页的吸顶工具栏和底部渐变应透出壁纸，保留吸顶布局与控件状态。 */
        [data-app-shell-main-content-layout="full-bleed"] [data-density] > .sticky.z-30.bg-surface.pt-panel.pb-2,
        [data-app-shell-main-content-layout="full-bleed"] [data-density] > .sticky.z-30.bg-surface.pt-panel.pb-2::after,
        [data-app-shell-main-content-layout="full-bleed"] [data-density] > .sticky.z-30.bg-surface.pt-panel.pb-2 .bg-page-search {
          background: transparent !important;
        }

        /* 两层边栏共用的容器新增了 40% surface-secondary 底色；项目/设置列表
           还会叠加自己的 surface。清理容器底色，保留行状态、边界和拖动布局。 */
        .app-shell-left-panel #app-shell-sidebar,
        .app-shell-left-panel .sidebar-navigation {
          background: transparent !important;
        }

        /* 对话底部的装饰渐变随滚动区铺在输入框后方；让这层透出壁纸，
           保留占位高度，保证末条消息仍能滚动到输入框上方。 */
        main:is([class*="_MainContentSurface_"], [data-app-shell-main-surface]) [aria-hidden="true"].pointer-events-none.absolute.bottom-0.bg-gradient-to-t.from-surface.via-surface {
          background: none !important;
        }

        /* 26.928 将输入框外围拆成 footer 实色层和滚动占位中的渐变层。
           只清理装饰背景，保留 footer、占位及焦点模式的布局。 */
        [data-app-shell-main-surface] [data-thread-scroll-footer],
        [data-app-shell-main-surface] [aria-hidden="true"].pointer-events-none.absolute.inset-x-0[class~="-top-8"]:is(.bg-surface, .bg-gradient-to-t.from-surface) {
          background: none !important;
        }

        /* 新版将 footer 实色层移到子节点，滚动占位渐变改用 CSS Module。
           按各自宿主限定装饰层，兼容 _名称_哈希 与 名称-哈希 两种类名。 */
        [data-app-shell-main-surface] [data-thread-scroll-footer] > [aria-hidden="true"].pointer-events-none:is([class*="_background_"], [class^="background-"], [class*=" background-"]):is([class*="_surface_"], [class^="surface-"], [class*=" surface-"]),
        [data-app-shell-main-surface] [aria-hidden="true"].pointer-events-none.sticky.bottom-0 > [aria-hidden="true"].pointer-events-none:is([class*="_background_"], [class^="background-"], [class*=" background-"]):is([class*="_fade_"], [class^="fade-"], [class*=" fade-"]) {
          background: none !important;
        }

        /* 新版将 footer 标记下移到内容子节点，外层通过伪元素绘制渐变与实色底。
           用直属 footer 标记定位装饰宿主，保留伪元素尺寸、底部留白和滚动布局。 */
        [data-app-shell-main-surface] .pointer-events-none:has(> [data-thread-scroll-footer]),
        [data-app-shell-main-surface] .pointer-events-none:has(> [data-thread-scroll-footer])::before,
        [data-app-shell-main-surface] .pointer-events-none:has(> [data-thread-scroll-footer])::after {
          background: none !important;
        }

        /* dot 内嵌聊天有独立 messaging 底色；消息气泡与附件保持原有语义。 */
        [data-app-shell-main-surface] .messaging-root.messaging-embedded,
        [data-app-shell-main-surface] .messaging-root.messaging-embedded .thread-pane,
        [data-app-shell-main-surface] .messaging-root.messaging-embedded .reply-chain-composer,
        [data-app-shell-main-surface] .messaging-root.messaging-embedded .composer-disclaimer {
          background: transparent !important;
        }

        /* dot 输入区以 12px 实色底边留出间距，保留尺寸并透出壁纸。 */
        [data-app-shell-main-surface] .messaging-root.messaging-embedded .composer-wrap {
          border-bottom-color: transparent !important;
        }

        /* dot 输入框新增合成背景层，将实色底板与顶部渐变一起绘制。
           限定内嵌消息输入区的装饰层，保留输入框表面与滚动占位。 */
        [data-app-shell-main-surface] .messaging-root.messaging-embedded .composer-wrap [data-codex-composer-root] [aria-hidden="true"].pointer-events-none:is([class*="_background_"], [class^="background-"], [class*=" background-"]):is([class*="_combined_"], [class^="combined-"], [class*=" combined-"]) {
          background: none !important;
        }

        /* dot 顶部渐变通过 portal 挂到外壳；26.1007 改用 floatingHeader 类。
           按独有的定位锚点识别新旧装饰层。
           保留头像、通话按钮及其他预览工具栏自己的渐变。 */
        [aria-hidden="true"][style*="--orbit-messaging-header-"]:is([class*="_background_"], [class^="background-"], [class*=" background-"], [class*="_floatingHeader_"], [class^="floatingHeader-"], [class*=" floatingHeader-"]) {
          background: none !important;
        }

        /* 会话选中标签、来源摘要与完成后的文件卡片共用轻薄玻璃表面。
           首个固定标签没有 controller 标记，按标签本身定位选中层。
           保留边界、标签选中标记及按钮交互，不改菜单和 diff 增删底色。 */
        [data-tab-id] > [class*="_SelectedSurface_"],
        [data-summary-panel-variant],
        [data-app-shell-main-surface] div[class*="--turn-diff-row-padding-y:"] {
          background: var(--codexbox-skin-glass) !important;
          -webkit-backdrop-filter: blur(6px) !important;
          backdrop-filter: blur(6px) !important;
        }

        [data-app-shell-main-surface] [class~="group/turn-diff-file-row"] button[class~="bg-surface/70"]:not(:hover):not(:focus-visible) {
          background: transparent !important;
        }

        /* 摘要卡片的吸顶标题和顶部补色伪元素另有实色底，透出同一层玻璃。 */
        [data-summary-panel-variant] header.sticky.top-2,
        [data-summary-panel-variant] header.sticky.top-2::before {
          background: transparent !important;
        }

        /* 输入框的硬编码背景、16px 模糊和多层阴影都在 _ComposerLayoutRoot_*，
           Body 本身已透明。优先匹配稳定的 data 标记，同时兼容旧版类名。 */
        :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]),
        :is([class*="_ComposerLayoutBody_"], [data-composer-body]),
        :is([class*="_ComposerLayoutBody_"], [data-composer-body])::before,
        :is([class*="_ComposerLayoutBody_"], [data-composer-body])::after {
          background: transparent !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }

        :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]) {
          box-shadow: 0 0 0 0.5px var(--wb-border) !important;
        }

        :is(.electron-light, [data-theme="light"]) :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]) {
          background: rgba(248, 250, 249, 0.28) !important;
          -webkit-backdrop-filter: blur(10px) saturate(0.90) !important;
          backdrop-filter: blur(10px) saturate(0.90) !important;
          box-shadow: 0 0 0 0.5px var(--wb-border),
                      0 4px 18px rgba(36, 51, 46, 0.08) !important;
        }

        :is(.electron-dark, [data-theme="dark"]) :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]) {
          background: rgba(18, 20, 20, 0.16) !important;
          -webkit-backdrop-filter: blur(6px) saturate(0.90) !important;
          backdrop-filter: blur(6px) saturate(0.90) !important;
          box-shadow: 0 0 0 0.5px var(--wb-border),
                      0 3px 14px rgba(0, 0, 0, 0.10) !important;
        }

        /* 新对话首页会给 composer root 追加 gap-2，并把根圆角重置为 0；
           Body 还会额外叠四层阴影。统一回已有对话的圆角玻璃样式。 */
        :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]).gap-2 {
          border-radius: 25px !important;
          overflow: hidden !important;
        }

        :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]).gap-2 :is([class*="_ComposerLayoutBody_"], [data-composer-body]) {
          box-shadow: none !important;
        }

        /* 聊天侧栏为 aside，设置侧栏为 div；两者的补色伪元素都会向右越界。
           深浅模式统一移除，避免侧栏边界出现独立竖带。 */
        :is(.electron-light, [data-theme="light"]) .app-shell-left-panel::after,
        :is(.electron-dark, [data-theme="dark"]) .app-shell-left-panel::after {
          content: none !important;
          background: transparent !important;
        }

        /* 模式调节直接作用于壁纸层，避免独立蒙层与 Electron 标题栏分层合成。 */
        :is(.electron-light, [data-theme="light"]) body::before {
          filter: saturate(1.05);
        }

        :is(.electron-dark, [data-theme="dark"]) body::before {
          filter: brightness(0.55) saturate(0.90);
        }

        /* 浅色壁纸保留色彩，正文与输入区域分别承托深色文字。 */
        :is(.electron-light, [data-theme="light"]) {
          --wb-text-primary: #18232b !important;
          --wb-text-tertiary: #1c252e !important;
          --color-text-primary: #18232b !important;
          --color-text-secondary: #1c252e !important;
          --color-text-tertiary: #1c252e !important;
        }
        /* 标题栏、侧栏与主区共用连续的高透表面。 */
        :is(.electron-light, [data-theme="light"]) main:is([class*="_MainContentSurface_"], [data-app-shell-main-surface]),
        :is(.electron-light, [data-theme="light"]) header.h-toolbar,
        :is(.electron-light, [data-theme="light"]) header[class*="h-toolbar"],
        :is(.electron-light, [data-theme="light"]) .app-shell-left-panel {
          background: rgba(248, 250, 249, 0.10) !important;
          border-color: transparent !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }
        :is(.electron-light, [data-theme="light"]) header.h-toolbar,
        :is(.electron-light, [data-theme="light"]) header[class*="h-toolbar"],
        :is(.electron-light, [data-theme="light"]) .app-shell-left-panel {
          text-shadow: none !important;
        }
        :is(.electron-light, [data-theme="light"]) :is([class*="_ComposerLayoutRoot_"], [data-composer-surface-variant][data-composer-layout]) {
          background: rgba(248, 250, 249, 0.76) !important;
        }
        :is(.electron-light, [data-theme="light"]) [role="menu"],
        :is(.electron-light, [data-theme="light"]) [role="dialog"],
        :is(.electron-light, [data-theme="light"]) [role="listbox"],
        :is(.electron-light, [data-theme="light"]) pre {
          background: rgba(248, 250, 249, 0.96) !important;
          color: #18232b !important;
        }

        /* dot 资料窗口以无样式 dialog 包住 dynamic-isle；外层保持透明，
           避免浅色通用弹窗底色盖住内层摘要玻璃。普通弹窗仍使用原有表面。 */
        :is(.electron-light, [data-theme="light"], .electron-dark, [data-theme="dark"])
        [role="dialog"]:has([data-summary-panel-variant="dynamic-isle"]) {
          background: transparent !important;
          -webkit-backdrop-filter: none !important;
          backdrop-filter: none !important;
        }

        body::after {
          content: none !important;
        }

        /* 主区顶部装饰层在旧版使用 CSS Module，新版通过主题变量绘制渐变。 */
        [data-app-shell-main-surface] [aria-hidden="true"].pointer-events-none.top-0[class*="bg-[image:var(--app-shell-content-fade,"],
        :is([class*="_MainContentTopFade_"], [class^="MainContentTopFade-"], [class*=" MainContentTopFade-"]) {
          display: none !important;
          background: none !important;
        }

        """)

        // 壁纸：以 data URI 内联，避免再开一个本地 HTTP 服务扩大暴露面
        let directory = themeService.themeDirectory(id: themeID)
        let imageCandidates = ["image.png", "image.jpg", "image.jpeg", "image.webp"]
        if let imageURL = imageCandidates
            .map({ directory.appendingPathComponent($0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
            let imageData = try? Data(contentsOf: imageURL) {
            let mime = imageURL.pathExtension == "png" ? "image/png"
                : (imageURL.pathExtension == "webp" ? "image/webp" : "image/jpeg")
            let base64 = imageData.base64EncodedString()

            // Codex 的界面由两层不透明的 <main> 铺满：
            //   外层 main.bg-surface            —— 整窗
            //   内层 main[class*=_MainContentSurface_] —— 右侧对话区
            // 两者都是 rgb(24,24,24) 实色，壁纸垫在它们底下是看不见的，
            // 必须把它们降成半透明。内层的类名带构建哈希（如 _MainContentSurface_1k2yc_2），
            // 所以用子串选择器匹配，避免 Codex 升级后失效。
            // 只铺壁纸。表面的透明度交给上面那组 `--wb-*` 变量统一管理——
            // 早先这里还硬编码了 `rgba(24,24,24,0.55)` 和 `backdrop-filter`，
            // 在浅色主题下会与变量打架，并在窗口顶端留下一条发亮的窄带。
            rules.append("""
            html, body { background: transparent !important; }

            body::before {
              content: '';
              position: fixed;
              inset: 0;
              z-index: 0;
              pointer-events: none;
              background-image: url("data:\(mime);base64,\(base64)");
              background-size: cover;
              background-position: center;
            }
            """)
        }

        var variables: [String] = []
        if let background = CodexThemeService.normalizedHex(colors.background) {
            variables.append("--codexbar-bg: \(background);")
        }
        if let accent = CodexThemeService.normalizedHex(colors.accent) {
            variables.append("--codexbar-accent: \(accent);")
        }
        if let text = CodexThemeService.normalizedHex(colors.text) {
            variables.append("--codexbar-text: \(text);")
        }
        if variables.isEmpty == false {
            rules.append(":root {\n  " + variables.joined(separator: "\n  ") + "\n}")
        }

        return rules.joined(separator: "\n\n")
    }

    private static func installerJS(css: String) throws -> String {
        let encoded = Data(css.utf8).base64EncodedString()
        guard let url = Bundle.main.url(forResource: "skin-settings-webviews", withExtension: "js") else {
            throw CodexThemeError.downloadFailed("缺少设置页面的主题样式资源")
        }
        let settingsScript = try String(contentsOf: url, encoding: .utf8)
        return """
        (() => {
          window.__codexbarSkinAppearance?.restore();
          delete window.__codexbarSkinAppearance;
          const css = atob('\(encoded)');
          let el = document.getElementById('codexbar-skin');
          if (!el) {
            el = document.createElement('style');
            el.id = 'codexbar-skin';
            document.documentElement.appendChild(el);
          }
          el.textContent = css;
          \(settingsScript)
          return 'ok';
        })()
        """
    }

    // MARK: - 最小 CDP 客户端

    /// 原生截止时间不依赖页面 JS 定时器；导航、挂起或无响应都能释放调用者。
    func evaluate(
        javascript: String,
        webSocketURL: URL,
        awaitPromise: Bool,
        timeout: TimeInterval = 15
    ) async throws -> Any? {
        let task = self.session.webSocketTask(with: webSocketURL)
        // 壁纸以 data URI 内联，一张 3MB 的图转 base64 后约 4MB，
        // 而 maximumMessageSize 默认只有 1MiB，不放宽的话整条消息会被直接丢弃。
        task.maximumMessageSize = 64 * 1024 * 1024
        task.resume()
        let deadline = DispatchWorkItem { task.cancel(with: .goingAway, reason: nil) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            deadline.cancel()
            task.cancel(with: .normalClosure, reason: nil)
        }

        let payload: [String: Any] = [
            "id": 1,
            "method": "Runtime.evaluate",
            "params": [
                "expression": javascript,
                "awaitPromise": awaitPromise,
                "returnByValue": true,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        let response: [String: Any] = try await withTaskCancellationHandler {
            try await task.send(.string(text))
            while true {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      value["id"] as? Int == 1 else { continue }
                return value
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }

        if let error = response["error"] as? [String: Any] {
            throw CodexThemeError.downloadFailed(error["message"] as? String ?? "CDP 执行失败")
        }
        guard let result = response["result"] as? [String: Any],
              let inner = result["result"] as? [String: Any] else { return nil }
        if let exception = result["exceptionDetails"] as? [String: Any] {
            throw CodexThemeError.downloadFailed(
                exception["text"] as? String ?? "Codex 页面脚本执行失败"
            )
        }
        return inner["value"]
    }
}

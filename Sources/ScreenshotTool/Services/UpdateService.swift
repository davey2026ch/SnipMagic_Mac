import AppKit
import Foundation

// MARK: - 模型

/// Release 里的一个附件。
struct UpdateAsset {
    let name: String
    let url: URL
    let size: Int64
}

/// 云端可用的、比本机更新的版本。
struct UpdateRelease {
    let tag: String          // v2.4.0
    let version: String      // 2.4.0
    let notes: String        // Release 正文（原始 Markdown）
    let pageURL: URL?
    let asset: UpdateAsset   // 已按本机芯片挑好的安装包

    /// 弹窗里展示用的纯文本说明。
    var summary: String { UpdateService.plainText(fromMarkdown: notes) }
}

enum UpdateCheckOutcome {
    case upToDate(current: String)
    case available(UpdateRelease)
    case failure(String)
}

enum UpdateError: LocalizedError {
    case notRunningFromApp
    case busy
    case downloadFailed(String)
    case mountFailed(String)
    case payloadMissing
    case stageFailed(String)
    /// 应用所在位置不能就地替换（从 dmg 里直接运行、没有写权限、只读卷）。
    case unwritableLocation(String)
    /// 新包校验不通过（版本对不上、签名坏了、缺少可执行文件）。
    case verifyFailed(String)
    /// 外部命令（hdiutil / ditto / codesign）超时，已强制结束。
    case toolTimeout(String)
    case outOfSpace(String)

    var errorDescription: String? {
        switch self {
        case .notRunningFromApp:
            return "当前不是以 .app 形式运行，无法自动替换。请用下载好的 dmg 手动安装。"
        case .busy:
            return "已经有一个更新任务在进行中。"
        case .downloadFailed(let detail):
            return "下载安装包失败：\(detail)"
        case .mountFailed(let detail):
            return "安装包挂载失败：\(detail)"
        case .payloadMissing:
            return "安装包里没有找到应用程序。"
        case .stageFailed(let detail):
            return "复制新版本失败：\(detail)"
        case .unwritableLocation(let detail):
            return detail
        case .verifyFailed(let detail):
            return "新版本校验没通过：\(detail)"
        case .toolTimeout(let detail):
            return "\(detail)超时没有响应，已停止。请稍后重试，或手动下载安装包。"
        case .outOfSpace(let detail):
            return "磁盘空间不足：\(detail)"
        }
    }
}

/// 上一次自动安装留给下一次启动的结果报告。
/// 由替换脚本在缓存目录里写一个 `key=value` 文件；应用启动时读一次就删。
struct UpdateInstallReport {
    enum Outcome { case succeeded, failed }

    var outcome: Outcome
    var version: String
    /// 失败发生在哪一步（英文短码，来自脚本）：copy / replace / verify / launch / move-old。
    var step: String
    /// 脚本原文或工具输出（可能为空）。
    var message: String

    /// 给用户看的一句话原因。
    var humanReason: String {
        let stepText: String
        switch step {
        case "copy": stepText = "把新版本复制到应用所在位置时失败"
        case "move-old": stepText = "把旧版本改名挪开时失败（多半是没有写入权限）"
        case "replace": stepText = "用新版本替换旧版本时失败"
        case "verify": stepText = "新版本替换后校验不通过"
        case "launch": stepText = "新版本替换成功，但重新打开时失败"
        case "unwritable": stepText = "应用所在位置不可写入"
        default: stepText = "替换过程中出错"
        }
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? "\(stepText)。" : "\(stepText)：\(detail)"
    }
}

// MARK: - 服务

/// 从 Gitee Release 自动更新。
///
/// 三个约定，改代码前先看：
/// 1. **匿名读取，绝不内置令牌**。分发的 App 里带 access_token 等于把仓库写权限
///    发给每个下载者；`/releases` 是公开接口，匿名限频 60 次/小时/IP，
///    启动检测一次完全够用。
/// 2. **按本机真实芯片挑包，不按当前进程架构**。M 芯片上跑着 Rosetta 的 Intel 版时
///    `hw.optional.arm64` 仍为 1，应该给它 arm64 原生包（换过去是升级不是降级）；
///    Intel 机器拿 arm64 包则根本跑不起来。
/// 3. **先问再做**。检测到新版本只弹窗，用户点「立即更新」才开始下载安装，
///    全程不静默替换用户的 App。
///
/// 附件命名约定（与 build_app.sh 一致）：
///   `截图大师SnipMagic-v3.1.0.dmg`            → arm64
///   `截图大师SnipMagic-v3.1.0-x86_64.dmg`     → Intel
///   `截图大师SnipMagic-v3.1.0-universal.dmg`  → 通用，兜底
final class UpdateService: NSObject {
    static let shared = UpdateService()

    // MARK: - 常量

    private static let owner = "mrpu2020"
    private static let repo = "SnipMagic_Mac"
    private static let apiRoot = "https://gitee.com/api/v5/repos/mrpu2020/SnipMagic_Mac"
    /// 启动后延迟多久做首次静默检测，避开首帧渲染与权限弹窗。
    static let launchCheckDelay: TimeInterval = 3.0

    /// 下载与安装都跑在这个 session 上，进度回调统一切到主线程。
    private lazy var downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 安装包自己会落到 updates/ 目录（那是更新流程的一部分），
        // 但不许再额外往 URL 缓存里存一份。
        config.urlCache = nil
        let queue = OperationQueue.main
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    /// 版本清单查询用的会话：临时会话，不碰任何本地缓存。
    private static let checkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private var downloadCompletion: ((Result<URL, Error>) -> Void)?
    private var downloadProgress: ((Int64, Int64) -> Void)?
    private var downloadDestination: URL?
    /// 进度面板由 promptAndInstall 持有，下载/安装结束后关闭。
    private var progressWindow: UpdateProgressWindowController?

    // MARK: - 本机信息

    /// 当前版本。打包后即 Info.plist 的 CFBundleShortVersionString；
    /// 开发时（裸二进制）回落到代码里的 AppInfo.version。
    static var currentVersion: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return AppInfo.version
    }

    /// 本机真实芯片架构：arm64 / x86_64。
    /// 用 `hw.optional.arm64` 而不是 `uname -m` —— 后者反映的是**当前进程**的架构，
    /// Rosetta 下会报 x86_64，从而把 M 芯片误判成 Intel。
    static var currentArchitecture: String {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0, value == 1 {
            return "arm64"
        }
        return "x86_64"
    }

    /// 给用户看的芯片名。
    static func architectureDisplayName(for architecture: String) -> String {
        architecture == "arm64" ? "Apple 芯片（M 系列）" : "Intel 芯片"
    }

    static var architectureDisplayName: String {
        architectureDisplayName(for: currentArchitecture)
    }

    /// 是否以 .app 运行。开发时 `swift run` 跑的是裸二进制，自动替换没有意义。
    static var isRunningFromAppBundle: Bool {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return false }
        return FileManager.default.fileExists(
            atPath: bundle.appendingPathComponent("Contents/Info.plist").path
        )
    }

    // MARK: - 检查更新

    /// 查询云端最新版本，回调在主线程。
    func check(completion: @escaping (UpdateCheckOutcome) -> Void) {
        guard let url = URL(string: Self.apiRoot + "/releases?per_page=50&page=1") else {
            completion(.failure("接口地址拼装失败"))
            return
        }
        var request = URLRequest(url: url)
        request.setValue("SnipMagic/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData

        Self.checkSession.dataTask(with: request) { data, response, error in
            let outcome = Self.evaluate(data: data, response: response, error: error)
            DispatchQueue.main.async { completion(outcome) }
        }.resume()
    }

    /// 启动时静默检测：只有「发现新版本」才会打扰用户，其余情况一律保持安静。
    func checkOnLaunch() {
        guard Self.isRunningFromAppBundle else { return }
        // 已经比"失败过的版本"新了（用户自己装了新版）：清掉那条记忆。
        if let failed = Self.lastFailedVersion, Self.compareVersions(Self.currentVersion, failed) >= 0 {
            Self.clearFailedVersion()
        }
        check { [weak self] outcome in
            guard case .available(let release) = outcome else { return }
            // 同一个版本自动更新失败过：**不再每次启动都弹**（否则就成了"点了失败、重开又弹"的死循环），
            // 改由启动时的一次性说明告诉用户原因，想重试可到「设置 → 检查更新」手动来。
            guard Self.shouldPromptOnLaunch(version: release.version) else { return }
            self?.promptAndInstall(release)
        }
    }

    /// 启动时要不要为这个版本弹更新窗（失败过的版本不再自动弹）。
    static func shouldPromptOnLaunch(version: String) -> Bool {
        lastFailedVersion != version
    }

    /// 这次失败是不是"同一台机器上必然复现"的？是的话就别每次启动都再弹一遍。
    /// 网络断开、磁盘临时满、命令偶发超时属于瞬时问题，下次仍然值得再试。
    static func isDeterministicFailure(_ error: Error) -> Bool {
        guard let error = error as? UpdateError else { return false }
        switch error {
        case .unwritableLocation, .verifyFailed, .payloadMissing, .mountFailed, .notRunningFromApp:
            return true
        case .downloadFailed, .stageFailed, .toolTimeout, .outOfSpace, .busy:
            return false
        }
    }

    // MARK: - 网络响应解析（可单独测试）

    static func evaluate(data: Data?, response: URLResponse?, error: Error?) -> UpdateCheckOutcome {
        if let error = error as NSError? {
            if error.domain == NSURLErrorDomain,
               [NSURLErrorNotConnectedToInternet,
                NSURLErrorTimedOut,
                NSURLErrorCannotFindHost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorDataNotAllowed].contains(error.code) {
                return .failure("网络不可用")
            }
            return .failure(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            return .failure("服务器没有响应")
        }
        switch http.statusCode {
        case 200:
            break
        case 403, 429:
            return .failure("请求过于频繁，请稍后再试")
        case 404:
            return .failure("找不到发布仓库")
        default:
            return .failure("服务器返回 HTTP \(http.statusCode)")
        }
        guard let data = data,
              let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return .failure("返回内容无法解析")
        }
        return pickLatest(from: items)
    }

    /// 在所有 Release 里挑出「比本机新且版本号最大」的那个，再挑出适配本机芯片的 dmg。
    /// 不直接用 /releases/latest：它按创建时间取，补发旧版本补丁时会给错包。
    /// `current` / `architecture` 参数只为可测试，默认即本机实际值。
    static func pickLatest(
        from items: [[String: Any]],
        current: String = currentVersion,
        architecture: String = currentArchitecture
    ) -> UpdateCheckOutcome {
        var best: (version: String, tag: String, notes: String, page: URL?, assets: [UpdateAsset])?

        for item in items {
            if (item["prerelease"] as? Bool) == true { continue }
            guard let tag = item["tag_name"] as? String else { continue }
            let version = normalizedVersion(tag)
            guard !version.isEmpty, compareVersions(version, current) > 0 else { continue }
            if let best = best, compareVersions(version, best.version) <= 0 { continue }

            let assets = (item["assets"] as? [[String: Any]] ?? []).compactMap { raw -> UpdateAsset? in
                guard let name = raw["name"] as? String,
                      let link = raw["browser_download_url"] as? String,
                      let url = URL(string: link) else { return nil }
                let size = (raw["size"] as? NSNumber)?.int64Value ?? 0
                return UpdateAsset(name: name, url: url, size: size)
            }
            let page = (item["html_url"] as? String).flatMap { URL(string: $0) }
            best = (version, tag, (item["body"] as? String) ?? "", page, assets)
        }

        guard let best = best else { return .upToDate(current: current) }
        guard let asset = pickAsset(from: best.assets, version: best.version, for: architecture) else {
            let chip = architectureDisplayName(for: architecture)
            return .failure("v\(best.version) 已发布，但没有找到适配\(chip)的安装包")
        }
        return .available(UpdateRelease(
            tag: best.tag,
            version: best.version,
            notes: best.notes,
            pageURL: best.page,
            asset: asset
        ))
    }

    /// 从附件里挑出与当前芯片匹配的 dmg。
    ///
    /// Gitee 会自动附带 `v2.4.0.zip` / `v2.4.0.tar.gz` 源码包，必须排除；
    /// 命名不带架构标识的那个 dmg 按约定就是 arm64。
    static func pickAsset(
        from assets: [UpdateAsset],
        version: String,
        for architecture: String = currentArchitecture
    ) -> UpdateAsset? {
        let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        guard !dmgs.isEmpty else { return nil }

        // 多版本共存（同一份 release 里放了别的版本的包）时先按版本号收敛
        let sameVersion = dmgs.filter { $0.name.contains(version) }
        let pool = sameVersion.isEmpty ? dmgs : sameVersion

        func contains(_ words: [String], _ name: String) -> Bool {
            let lowered = name.lowercased()
            return words.contains { lowered.contains($0) }
        }
        let intelWords = ["x86_64", "x86-64", "amd64", "intel"]
        let armWords = ["arm64", "aarch64", "apple-silicon"]
        let universalWords = ["universal", "unified"]

        if architecture == "x86_64" {
            if let direct = pool.first(where: { contains(intelWords, $0.name) }) { return direct }
            if let universal = pool.first(where: { contains(universalWords, $0.name) }) { return universal }
        } else {
            if let direct = pool.first(where: { contains(armWords, $0.name) }) { return direct }
            // 无架构标识的 dmg = arm64（build_app.sh 的约定）
            if let plain = pool.first(where: {
                !contains(intelWords, $0.name) && !contains(universalWords, $0.name)
            }) { return plain }
            if let universal = pool.first(where: { contains(universalWords, $0.name) }) { return universal }
        }
        // 兜底：真没有可辨认的标识时，至少给出一个包，由用户自行判断
        return pool.first
    }

    // MARK: - 版本号工具

    /// "v2.4.0" → "2.4.0"（去掉 v 前缀与 -beta 之类的预发布后缀）。
    static func normalizedVersion(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("v") { text.removeFirst() }
        var digits = ""
        for character in text {
            guard character.isNumber || character == "." else { break }
            digits.append(character)
        }
        while digits.hasSuffix(".") { digits.removeLast() }
        return digits
    }

    /// 语义化版本比较：a 比 b 新返回 1，旧返回 -1，相同返回 0。
    static func compareVersions(_ a: String, _ b: String) -> Int {
        let lhs = a.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = b.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right ? 1 : -1 }
        }
        return 0
    }

    private static let linkPattern = try? NSRegularExpression(pattern: "\\[([^\\]]*)\\]\\(([^)]*)\\)")

    /// 把 Release 正文（Markdown）洗成弹窗里能看的纯文本。
    static func plainText(fromMarkdown text: String, limit: Int = 700) -> String {
        var lines: [String] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if let last = lines.last, !last.isEmpty { lines.append("") }
                continue
            }
            while line.hasPrefix("#") || line.hasPrefix(">") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                line = "· " + line.dropFirst(2)
            }
            line = line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
            if let pattern = linkPattern {
                line = pattern.stringByReplacingMatches(
                    in: line,
                    range: NSRange(line.startIndex..<line.endIndex, in: line),
                    withTemplate: "$1"
                )
            }
            if line.isEmpty { continue }
            lines.append(line)
        }
        var result = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count > limit {
            result = String(result.prefix(limit))
                .trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return result
    }

    // MARK: - 弹窗：先问，再做

    /// 弹出「发现新版本」提示。用户点「立即更新」才下载并安装。
    func promptAndInstall(_ release: UpdateRelease) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(release.version)"
        var body = """
        当前版本 v\(Self.currentVersion)（\(Self.currentArchitecture)）
        即将下载 \(release.asset.name)（适配\(Self.architectureDisplayName)）
        """
        let summary = release.summary
        if !summary.isEmpty {
            body += "\n\n\(summary)"
        }
        alert.informativeText = body
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "稍后")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // 先确认能不能就地替换，再下载：从 dmg 里运行 / 没写权限时，
        // 与其让用户等一次下载、退出、然后什么也没发生，不如现在就说清楚。
        do {
            try Self.preflight(target: Bundle.main.bundleURL)
        } catch {
            Self.recordFailedVersion(release.version)   // 这是确定性的，别每次启动再来一遍
            presentFailure(error, release: release, dmgURL: nil)
            return
        }
        beginDownloadAndInstall(release)
    }

    func beginDownloadAndInstall(_ release: UpdateRelease) {
        guard progressWindow == nil else { return }

        let panel = UpdateProgressWindowController(title: "正在更新到 v\(release.version)")
        progressWindow = panel
        panel.present()
        panel.update(status: "正在下载安装包…", detail: release.asset.name)
        panel.setIndeterminate(true)

        download(release.asset, progress: { [weak panel] done, total in
            guard let panel = panel else { return }
            if total > 0 {
                panel.setIndeterminate(false)
                panel.updateProgress(done: done, total: total)
                panel.update(
                    status: "正在下载安装包…",
                    detail: "\(Self.byteText(done)) / \(Self.byteText(total))"
                )
            } else {
                panel.update(status: "正在下载安装包…", detail: Self.byteText(done))
            }
        }, completion: { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let dmgURL):
                panel.update(status: "正在安装…", detail: "替换当前应用后会自动重启")
                panel.setIndeterminate(true)
                // 把真实的安装阶段显示出来（挂载 / 复制 / 校验），而不是一直停在"正在安装…"
                self.install(dmgURL: dmgURL, expectedVersion: release.version, onStage: { stage in
                    panel.update(status: stage, detail: "替换当前应用后会自动重启")
                }) { installResult in
                    switch installResult {
                    case .success:
                        panel.update(status: "更新完成，正在重启…", detail: "")
                        // 交棒给后台脚本：它等本进程退出后替换 .app 并重新打开
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            NSApp.terminate(nil)
                        }
                    case .failure(let error):
                        self.finishProgressWindow()
                        // 确定性的失败（位置不可写 / 包有问题 / 校验不过）：记住这个版本，
                        // 下次启动就不再自动弹更新，免得用户被同一个必然失败的升级反复骚扰。
                        if Self.isDeterministicFailure(error) {
                            Self.recordFailedVersion(release.version)
                        }
                        self.presentFailure(error, release: release, dmgURL: dmgURL)
                    }
                }
            case .failure(let error):
                self.finishProgressWindow()
                self.presentFailure(error, release: release, dmgURL: nil)
            }
        })
    }

    private func finishProgressWindow() {
        progressWindow?.close()
        progressWindow = nil
    }

    /// 更新失败后的兜底：能打开已下好的 dmg 就打开，其次跳发布页。
    private func presentFailure(_ error: Error, release: UpdateRelease, dmgURL: URL?) {
        let alert = NSAlert()
        alert.messageText = "更新失败"
        var text = error.localizedDescription
        if dmgURL != nil {
            text += "\n\n安装包已经下载好了，可以打开它手动拖进「应用程序」。"
        }
        alert.informativeText = text

        let canOpenDMG = dmgURL != nil
        if canOpenDMG { alert.addButton(withTitle: "打开安装包") }
        alert.addButton(withTitle: "打开发布页")
        alert.addButton(withTitle: "取消")

        let response = alert.runModal()
        // 按钮顺序随 canOpenDMG 变化，换算成从 0 开始的索引再判断
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if canOpenDMG, index == 0, let dmgURL = dmgURL {
            NSWorkspace.shared.open(dmgURL)
        } else if index == (canOpenDMG ? 1 : 0), let page = release.pageURL {
            NSWorkspace.shared.open(page)
        }
    }

    // MARK: - 下载

    func download(
        _ asset: UpdateAsset,
        progress: @escaping (Int64, Int64) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        guard downloadCompletion == nil else {
            completion(.failure(UpdateError.busy))
            return
        }
        let destination = Self.updateDirectory.appendingPathComponent(asset.name)
        downloadDestination = destination
        downloadProgress = progress
        downloadCompletion = completion

        var request = URLRequest(url: asset.url)
        request.setValue("SnipMagic/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        downloadSession.downloadTask(with: request).resume()
    }

    /// 下载目录：~/Library/Caches/截图大师SnipMagic/updates/
    static var updateDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("截图大师SnipMagic/updates", isDirectory: true)
    }

    // MARK: - 安装结果 / 失败记忆

    /// 替换脚本写的「这次到底装成了没有」；应用启动时读一次就删。
    static var installReportURL: URL { updateDirectory.appendingPathComponent("last-install.txt") }
    /// 替换过程日志（出问题时让用户发过来就能定位）。
    static var installLogURL: URL { updateDirectory.appendingPathComponent("update.log") }
    /// 记住「这个版本自动更新失败过」：同一个版本不再每次启动都弹，设置里可手动重试。
    private static var failedVersionURL: URL { updateDirectory.appendingPathComponent("last-failed-version.txt") }

    static var lastFailedVersion: String? {
        guard let raw = try? String(contentsOf: failedVersionURL, encoding: .utf8) else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func recordFailedVersion(_ version: String) {
        try? FileManager.default.createDirectory(at: updateDirectory, withIntermediateDirectories: true)
        try? version.write(to: failedVersionURL, atomically: true, encoding: .utf8)
    }

    static func clearFailedVersion() {
        try? FileManager.default.removeItem(at: failedVersionURL)
    }

    /// 读并删除上次安装留下的结果报告。没有报告 = 上次没走自动安装（或已经读过了）。
    static func consumeInstallReport() -> UpdateInstallReport? {
        guard let text = try? String(contentsOf: installReportURL, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: installReportURL)

        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces)
            fields[key] = String(line[line.index(after: separator)...])
        }
        return UpdateInstallReport(
            outcome: fields["result"] == "ok" ? .succeeded : .failed,
            version: fields["version"] ?? "",
            step: fields["step"] ?? "",
            message: fields["message"] ?? ""
        )
    }

    private func finishDownload(_ result: Result<URL, Error>) {
        guard let completion = downloadCompletion else { return }
        downloadCompletion = nil
        downloadProgress = nil
        downloadDestination = nil
        completion(result)
    }

    // MARK: - 安装（挂载 → 取出 .app → 交给后台脚本替换）

    /// 挂载 dmg、把里面的 .app 复制到缓存目录，然后启动替换脚本。
    /// 真正的替换在本进程退出后进行，因此调用方在成功后应立即退出 App。
    /// - Parameters:
    ///   - targetApp: 默认就是当前运行的 App 本身，参数化只为可测试。
    ///   - expectedVersion: 预期版本号；给了就在复制后核对包内版本，防止装错包。
    ///   - onStage: 安装阶段的人话进度。进度窗一直停在"正在安装…"会让人以为卡死。
    func install(
        dmgURL: URL,
        targetApp: URL? = nil,
        expectedVersion: String? = nil,
        onStage: ((String) -> Void)? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let target = targetApp ?? Bundle.main.bundleURL
        // 先确认"能不能就地替换"再动手：从 dmg 里运行、只读卷、没写权限时，
        // 以前会在用户点了更新、App 都退出了以后才发现装不上 —— 表现就是"升级后软件不见了"。
        do {
            try Self.preflight(target: target)
        } catch {
            completion(.failure(error))
            return
        }
        // 清掉上一次的结果文件，免得下次启动读到旧结论。
        try? FileManager.default.removeItem(at: Self.installReportURL)

        DispatchQueue.global(qos: .userInitiated).async {
            let staged: Result<URL, Error>
            do {
                staged = .success(try Self.stageApp(fromDMG: dmgURL, expectedVersion: expectedVersion, onStage: onStage))
            } catch {
                staged = .failure(error)
            }

            DispatchQueue.main.async {
                switch staged {
                case .success(let stagedApp):
                    onStage?("正在替换应用…")
                    do {
                        try Self.launchSwapScript(
                            targetApp: target, stagedApp: stagedApp, dmgURL: dmgURL,
                            version: expectedVersion ?? ""
                        )
                        completion(.success(()))
                    } catch {
                        completion(.failure(error))
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// 能不能就地替换？不能就提前说清楚。
    /// 最常见的一种：用户直接从 dmg（只读卷）里双击运行，替换永远不可能成功。
    static func preflight(target: URL) throws {
        let fileManager = FileManager.default
        guard target.pathExtension == "app" else { throw UpdateError.notRunningFromApp }
        // 先认路径再说存在性：从 dmg 里运行是最常见的"每次都升级失败"，
        // 这条建议跟应用是否还在原处无关。
        if target.path.hasPrefix("/Volumes/") {
            throw UpdateError.unwritableLocation(
                "现在这个「\(AppInfo.name)」是直接从安装包（磁盘映像）里运行的，它自身不能被替换。\n\n"
                + "请先把应用拖进「应用程序」文件夹，从那里打开后再更新。"
            )
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw UpdateError.notRunningFromApp
        }
        let parent = target.deletingLastPathComponent()
        if let values = try? parent.resourceValues(forKeys: [.volumeIsReadOnlyKey]), values.volumeIsReadOnly == true {
            throw UpdateError.unwritableLocation("应用所在的磁盘是只读的，换不了文件。请把它移到「应用程序」文件夹后再更新。")
        }
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw UpdateError.unwritableLocation(
                "当前账号没有权限改动「\(parent.lastPathComponent)」里的应用。\n\n"
                + "请把应用放到有写入权限的位置，或下载安装包手动替换。"
            )
        }
    }

    /// 同步执行命令行工具（带超时），返回退出码与合并后的输出。
    /// （internal 而非 private：离屏验证会直接调它测超时。）
    /// ⚠️ 一定要有超时：hdiutil / ditto 在个别机器上会一直不返回，
    /// 表现就是进度窗的圈一直转（用户只能强退，还以为升级把软件弄坏了）。
    static func runTool(_ path: String, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        // 边跑边读，避免子进程输出多时双方互相等死
        var collected = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            for _ in 0..<20 where process.isRunning { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 2)
            let name = (path as NSString).lastPathComponent
            return (-2, "\(name) 超过 \(Int(timeout)) 秒没有响应")
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)
        return (process.terminationStatus, String(data: collected, encoding: .utf8) ?? "")
    }

    /// 挂载 dmg 并把其中的 .app 复制到缓存目录（正在运行的 .app 不能就地替换）。
    /// 复制完核对版本号与代码签名，避免把坏包换到用户机器上。
    private static func stageApp(
        fromDMG dmgURL: URL,
        expectedVersion: String?,
        onStage: ((String) -> Void)?
    ) throws -> URL {
        let fileManager = FileManager.default
        onStage?("正在挂载安装包…")
        let mountPoint = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SnipMagic-mount-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: mountPoint) }

        let attach = runTool("/usr/bin/hdiutil", [
            "attach", "-nobrowse", "-noautoopen", "-noverify", "-readonly",
            "-mountpoint", mountPoint.path, dmgURL.path
        ], timeout: 60)
        guard attach.status == 0 else {
            throw UpdateError.mountFailed(Self.mountErrorText(attach.output))
        }
        // detach 必须早于上面那个 removeItem，defer 是后进先出，顺序刚好
        defer { _ = runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"], timeout: 30) }

        let entries = (try? fileManager.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: nil)) ?? []
        guard let sourceApp = entries.first(where: { $0.pathExtension == "app" }) else {
            throw UpdateError.payloadMissing
        }

        // 空间检查：要再放一份新版本，替换时还要留旧版本的备份
        if let needKB = Self.directorySizeKB(sourceApp), needKB > 0 {
            let available = (try? updateDirectory.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            ).volumeAvailableCapacityForImportantUsage) ?? nil
            if let available, available < Int64(needKB) * 1024 * 2 {
                throw UpdateError.outOfSpace("安装至少还需要 \(Self.byteText(Int64(needKB) * 1024 * 2))，请清理后重试。")
            }
        }

        let stagingRoot = updateDirectory.appendingPathComponent("staged-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let stagedApp = stagingRoot.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)

        do {
            onStage?("正在复制新版本…")
            // ditto 保留代码签名与扩展属性，cp -R 不保证
            let copy = runTool("/usr/bin/ditto", [sourceApp.path, stagedApp.path], timeout: 150)
            guard copy.status == 0 else {
                throw UpdateError.stageFailed(copy.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            onStage?("正在校验新版本…")
            try Self.verifyStagedApp(stagedApp, expectedVersion: expectedVersion)
            return stagedApp
        } catch {
            // 失败别在缓存目录里留半份应用
            try? fileManager.removeItem(at: stagingRoot)
            throw error
        }
    }

    /// hdiutil 的输出对用户没有意义，翻成人话（顺便滤掉弃用警告）。
    private static func mountErrorText(_ output: String) -> String {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("资源忙") || text.lowercased().contains("resource busy") {
            return "安装包已经挂在别处了。请先在访达里把它推出（或重启电脑）后再试。"
        }
        if text.contains("无法识别") || text.lowercased().contains("not recognized") {
            return "安装包文件不完整或已损坏，请重新下载。"
        }
        let reason = text.split(separator: "\n")
            .map(String.init)
            .filter { !$0.contains("deprecated") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(2)
            .joined(separator: " ")
        return reason.isEmpty ? "未知原因" : reason
    }

    /// 复制到暂存区的新包必须是完整的应用：有可执行文件、版本号对得上、代码签名没坏。
    private static func verifyStagedApp(_ app: URL, expectedVersion: String?) throws {
        let fileManager = FileManager.default
        guard let bundle = Bundle(path: app.path),
              let executable = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String,
              fileManager.isExecutableFile(
                atPath: app.appendingPathComponent("Contents/MacOS/\(executable)").path
              ) else {
            throw UpdateError.verifyFailed("安装包里的应用不完整（缺少可执行文件），可能没下载完整")
        }
        if let expectedVersion, !expectedVersion.isEmpty {
            let found = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
            guard found == expectedVersion else {
                throw UpdateError.verifyFailed(
                    "安装包里的版本是 \(found.isEmpty ? "未知" : found)，不是要更新的 \(expectedVersion)"
                )
            }
        }
        let verify = runTool("/usr/bin/codesign", ["--verify", "--strict", app.path], timeout: 30)
        guard verify.status == 0 else {
            throw UpdateError.verifyFailed("新版本的代码签名校验失败，安装包可能损坏，请重新下载")
        }
    }

    /// 目录大小（KB）；失败返回 nil（只是空间检查，拿不到就不拦）。
    private static func directorySizeKB(_ url: URL) -> Int? {
        let result = runTool("/usr/bin/du", ["-sk", url.path], timeout: 15)
        guard result.status == 0,
              let first = result.output.split(separator: "\t").first,
              let kb = Int(first.trimmingCharacters(in: .whitespaces)) else { return nil }
        return kb
    }

    /// 单引号包裹，供 shell 使用（路径里有中文和空格）。
    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 生成并启动替换脚本。脚本先等本进程退出（最多 15 秒，之后强制结束），
    /// 再把新版本复制到目标旁边、改名交换、校验版本、重新打开；
    /// **任何一步失败都回滚到旧版本并重新打开它**，同时把原因写到结果文件，
    /// 下次启动由应用告诉用户到底发生了什么（以前是静默失败，用户只看到"升级后没了/又让我升级"）。
    private static func launchSwapScript(
        targetApp: URL,
        stagedApp: URL,
        dmgURL: URL,
        version: String
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: updateDirectory, withIntermediateDirectories: true)

        let scriptURL = updateDirectory.appendingPathComponent("apply-update.sh")
        let backupPath = targetApp.path + ".update-backup"
        let stagingRoot = stagedApp.deletingLastPathComponent()
        let pid = ProcessInfo.processInfo.processIdentifier

        let script = """
        #!/bin/bash
        # 由「截图大师 SnipMagic」自动更新生成，不要手改。
        APP=\(shellQuoted(targetApp.path))
        NEW=\(shellQuoted(stagedApp.path))
        BACKUP=\(shellQuoted(backupPath))
        STAGE=\(shellQuoted(stagingRoot.path))
        DMG=\(shellQuoted(dmgURL.path))
        REPORT=\(shellQuoted(installReportURL.path))
        LOG=\(shellQuoted(installLogURL.path))
        WANT=\(shellQuoted(version))
        PID=\(pid)
        SIDE="${APP}.updating-$$"

        log() { printf '[%s] %s\\n' "$(date '+%F %T')" "$*" >> "$LOG"; }
        report() {  # report <ok|fail> <step> <message>
          {
            echo "result=$1"
            echo "step=$2"
            echo "message=$3"
            echo "version=$WANT"
          } > "$REPORT"
        }

        finish_fail() {  # finish_fail <step> <message>
          local step="$1" msg="$2"
          log "FAIL step=$step msg=$msg"
          if [ -d "$BACKUP" ]; then
            rm -rf "$APP"
            mv "$BACKUP" "$APP" && log "已回滚到旧版本"
          fi
          rm -rf "$SIDE"
          rm -rf "$STAGE"
          report fail "$step" "$msg"
          if [ -d "$APP" ]; then
            /usr/bin/open "$APP" >>"$LOG" 2>&1 || true
          else
            /usr/bin/open "$DMG" >>"$LOG" 2>&1 || true
          fi
          ( sleep 2; rm -f "$0" ) >/dev/null 2>&1 &
          exit 1
        }

        # 日志别无限长
        if [ -f "$LOG" ] && [ "$(stat -f%z "$LOG" 2>/dev/null || echo 0)" -gt 524288 ]; then : > "$LOG"; fi
        log "开始更新 PID=$PID WANT=$WANT APP=$APP"

        # 1) 等旧进程退出（15 秒），不行就 SIGTERM，再不行 SIGKILL —— 避免无限等待
        for _ in $(seq 1 60); do
          kill -0 "$PID" 2>/dev/null || break
          sleep 0.25
        done
        if kill -0 "$PID" 2>/dev/null; then
          log "旧进程 15 秒未退出，发 SIGTERM"
          kill -TERM "$PID" 2>/dev/null
          for _ in $(seq 1 40); do kill -0 "$PID" 2>/dev/null || break; sleep 0.25; done
          if kill -0 "$PID" 2>/dev/null; then
            log "仍未退出，发 SIGKILL"
            kill -KILL "$PID" 2>/dev/null
            sleep 1
          fi
        fi

        # 2) 先把新版本复制到目标旁边（同一磁盘），复制完整后才做改名交换
        rm -rf "$SIDE"
        if ! /usr/bin/ditto "$NEW" "$SIDE" >>"$LOG" 2>&1; then
          finish_fail copy "复制新版本失败（可能是磁盘空间不足）"
        fi

        # 3) 校验复制出来的版本号
        GOT=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SIDE/Contents/Info.plist" 2>/dev/null)
        if [ -n "$WANT" ] && [ "$GOT" != "$WANT" ]; then
          finish_fail verify "复制出来的版本号是 ${GOT:-未知}，不是 $WANT"
        fi

        # 4) 旧版本改名留备份，新版本改名就位（同卷 rename，几乎瞬间）
        if [ -e "$BACKUP" ]; then rm -rf "$BACKUP"; fi
        if ! mv "$APP" "$BACKUP" >>"$LOG" 2>&1; then
          chmod -R u+w "$APP" 2>/dev/null
          if ! mv "$APP" "$BACKUP" >>"$LOG" 2>&1; then
            finish_fail move-old "没有权限改动应用所在文件夹"
          fi
        fi
        if ! mv "$SIDE" "$APP" >>"$LOG" 2>&1; then
          finish_fail replace "新版本就位失败"
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$APP" >/dev/null 2>&1

        # 5) 成功：先写结果再打开（万一打不开，下次启动也能说清楚）
        report ok "" ""
        rm -rf "$BACKUP"
        rm -rf "$STAGE"
        rm -f "$DMG"
        log "替换成功，启动新版本"
        if ! /usr/bin/open "$APP" >>"$LOG" 2>&1; then
          log "open 失败"
          report fail launch "新版本已经装好，但系统没能自动打开它，请手动打开"
        fi
        # 脚本删自己必须延后：bash 还在按行读这个文件
        ( sleep 2; rm -f "$0" ) >/dev/null 2>&1 &
        exit 0
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        // nohup + & 让脚本脱离本进程：App 退出后它还要继续跑完替换
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "nohup /bin/bash \(shellQuoted(scriptURL.path)) >/dev/null 2>&1 &"]
        try launcher.run()
        launcher.waitUntilExit()
    }

    // MARK: - 小工具

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }
}

// MARK: - 下载进度

extension UpdateService: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        downloadProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // 必须在这个回调返回前把临时文件挪走，否则系统会删掉它
        guard let destination = downloadDestination else { return }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: location, to: destination)
            finishDownload(.success(destination))
        } catch {
            finishDownload(.failure(UpdateError.downloadFailed(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard downloadCompletion != nil else { return }
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finishDownload(.failure(UpdateError.downloadFailed("服务器返回 HTTP \(http.statusCode)")))
            return
        }
        guard let error = error else { return }   // 成功路径已由 didFinishDownloadingTo 处理
        finishDownload(.failure(UpdateError.downloadFailed(error.localizedDescription)))
    }
}

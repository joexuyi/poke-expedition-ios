import UIKit
import WebKit
import AVFoundation

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView?
    private var bridge: Bridge?
    private var server: LocalServer?
    private var markerLabel: UILabel?
    private var toastLabel: UILabel?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // 音频会话设为游戏类（契约 §9）
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)

        setupMarker()

        guard let wwwDir = Bundle.main.url(forResource: "www", withExtension: nil) else {
            showToast("缺少 www 资源（构建前需先运行 fetch_www.sh）")
            return
        }
        let bridge = Bridge(wwwDir: wwwDir)
        bridge.viewController = self
        self.bridge = bridge
        let server = LocalServer(updater: bridge.updater)
        server.bridge = bridge
        self.server = server
        server.start { [weak self] port in
            guard let self = self, port > 0 else { return }
            DispatchQueue.main.async { self.setupWebView(port: port) }
        }

        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @objc private func appDidEnterBackground() {
        // 顺序照安卓 onPause：先 __pokeLifecycle('pause')，后 __pokeAppPause(true)
        evaluate("window.__pokeLifecycle&&__pokeLifecycle('pause')")
        evaluate("window.__pokeAppPause&&window.__pokeAppPause(true)")
        bridge?.saveStore.autoBackupIfChanged()
    }

    @objc private func appWillEnterForeground() {
        evaluate("window.__pokeAppPause&&window.__pokeAppPause(false)")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        evaluate("window.__pokeLowMemory&&window.__pokeLowMemory(15)")
    }

    // MARK: - WebView

    private func setupWebView(port: Int) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Bridge.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(WKUserScript(source: Bridge.styleJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        config.userContentController = controller

        let webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.backgroundColor = .black
        webView.isOpaque = false
        webView.scrollView.bounces = false
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(webView)
        if let marker = markerLabel { view.bringSubviewToFront(marker) }
        self.webView = webView
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    func evaluate(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reloadPage() {
        updateMarker()
        webView?.reload()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        sendInsets()
        updateMarker()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        sendInsets()
    }

    /// __pokeNativeInsets + __applyNativeInsets（MainActivity.m() 的等价物，单位为 CSS px）
    private func sendInsets() {
        let i = view.safeAreaInsets
        let js = "window.__pokeNativeInsets={left:\(i.left),top:\(i.top),right:\(i.right),bottom:\(i.bottom)};"
            + "if(window.__applyNativeInsets)window.__applyNativeInsets(window.__pokeNativeInsets);"
        evaluate(js)
    }

    // MARK: - 版本标记（方便截图回报对版本）

    private func setupMarker() {
        let label = UILabel()
        label.text = "PokeExpedition iOS build 3 / bundle 188"
        label.font = .systemFont(ofSize: 10)
        label.textColor = UIColor.white.withAlphaComponent(0.55)
        label.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
        ])
        markerLabel = label
    }

    private func updateMarker() {
        let code = bridge?.updater.activeCode ?? BundleUpdater.builtinCode
        markerLabel?.text = "PokeExpedition iOS build 3 / bundle \(code)"
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toastLabel?.removeFromSuperview()
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 13)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        label.textAlignment = .center
        label.layer.cornerRadius = 8
        label.clipsToBounds = true
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
        ])
        toastLabel = label
        UIView.animate(withDuration: 0.3, delay: 2.2, options: []) {
            label.alpha = 0
        } completion: { _ in label.removeFromSuperview() }
    }

    // MARK: - 原生菜单（showMenu 的 iOS 等价：契约 §6）

    func presentMenu() {
        let sheet = UIAlertController(title: "Apex Arena", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "导出存档", style: .default) { [weak self] _ in self?.exportSave() })
        sheet.addAction(UIAlertAction(title: "导入存档…", style: .default) { [weak self] _ in self?.presentImportPicker() })
        sheet.addAction(UIAlertAction(title: "从自动备份恢复…", style: .default) { [weak self] _ in self?.presentBackupPicker() })
        sheet.addAction(UIAlertAction(title: "重新加载", style: .default) { [weak self] _ in self?.reloadPage() })
        sheet.addAction(UIAlertAction(title: "关于", style: .default) { [weak self] _ in self?.presentAbout() })
        sheet.addAction(UIAlertAction(title: "开始新游戏（删除当前存档）", style: .destructive) { [weak self] _ in
            self?.confirmNewGame()
        })
        sheet.addAction(UIAlertAction(title: "继续游戏", style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    private func anchor(_ alert: UIAlertController) {
        if let pop = alert.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
    }

    private func presentAbout() {
        let code = bridge?.updater.activeCode ?? BundleUpdater.builtinCode
        let alert = UIAlertController(
            title: "宝可梦远征",
            message: "游戏版本 3.1.0（bundle \(code)）\nPokeExpedition iOS build 3\nbundle id com.joexuyi.pokeexpedition",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    /// 删除两步确认（技能规矩）
    private func confirmNewGame() {
        let alert = UIAlertController(title: "开始新游戏",
                                      message: "当前存档会被删除（会先自动留一份手动备份）。确定要开始新游戏吗？",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定删除", style: .destructive) { [weak self] _ in
            _ = self?.bridge?.saveStore.newGame()
            self?.showToast("已开始新游戏")
            self?.reloadPage()
        })
        present(alert, animated: true)
    }

    // MARK: - 存档导出 / 导入 / 备份恢复（固定文件夹，不用系统选择器）

    static var savesFolder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("PokeExpeditionSaves", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func exportSave() {
        guard let text = bridge?.saveStore.exportText() else {
            showToast("暂无存档可导出")
            return
        }
        let name = "ApexArena-save-\(exportTimestamp()).json"
        let dest = ViewController.savesFolder.appendingPathComponent(name)
        do {
            try text.write(to: dest, atomically: true, encoding: .utf8)
            showToast("存档已导出：PokeExpeditionSaves/\(name)")
        } catch {
            showToast("导出失败：\(error.localizedDescription)")
        }
    }

    func presentImportPicker() {
        let fm = FileManager.default
        var files: [URL] = []
        let roots = [ViewController.savesFolder, FileDownloads.downloadsDir]
        for root in roots {
            let items = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            for item in items where item.hasSuffix(".json") {
                files.append(root.appendingPathComponent(item))
            }
        }
        guard !files.isEmpty else {
            showToast("PokeExpeditionSaves 文件夹里没有存档文件可导入")
            return
        }
        let sheet = UIAlertController(title: "导入存档", message: "选择要导入的存档文件", preferredStyle: .actionSheet)
        for url in files {
            sheet.addAction(UIAlertAction(title: url.lastPathComponent, style: .default) { [weak self] _ in
                self?.doImport(url)
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    private func doImport(_ url: URL) {
        guard let bridge = bridge else { return }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
        if size > 8 * 1024 * 1024 {
            showToast("这个文件太大（超过 8 MB），不是宝可梦远征的存档文件")
            return
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let result = bridge.saveStore.verifyImport(text) else {
            showToast("这不是有效的宝可梦远征存档文件")
            return
        }
        switch result.kind {
        case "bad":
            let alert = UIAlertController(
                title: "不能导入",
                message: "存档文件的校验码对不上：文件被修改过或者已经损坏，不能导入。\n\n请使用游戏里「导出存档」得到的原始文件。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            present(alert, animated: true)
        case "verified":
            confirmImport(result, warning: nil, state: "ok", reason: "导入存档")
        default: // unverified
            let warning: String
            if result.state == "tampered" {
                warning = "这个存档在原来的设备上被修改过，导入后会标记为「存档被修改过」。"
            } else {
                warning = "这个存档文件没有校验码（2.6.0 以前导出的旧文件），导入后会标记为「未验证的存档」。"
            }
            confirmImport(result, warning: warning,
                          state: result.state ?? "unverified",
                          reason: result.reason ?? "导入的存档未验证")
        }
    }

    private func confirmImport(_ result: SaveStore.ImportResult, warning: String?, state: String, reason: String) {
        var message = result.summary
        if let warning = warning { message += "\n\n" + warning }
        let alert = UIAlertController(title: "导入存档", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "导入", style: .default) { [weak self] _ in
            guard let self = self, let bridge = self.bridge else { return }
            if bridge.saveStore.forceRestore(result.snapshot, state: state, reason: reason) {
                self.showToast("存档已恢复")
                self.reloadPage()
            } else {
                self.showToast("存档无效")
            }
        })
        present(alert, animated: true)
    }

    func presentBackupPicker() {
        guard let bridge = bridge else { return }
        let files = bridge.saveStore.backupFiles()
        guard !files.isEmpty else {
            showToast("暂无备份")
            return
        }
        let sheet = UIAlertController(title: "从备份恢复", message: nil, preferredStyle: .actionSheet)
        for name in files {
            sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                guard let self = self else { return }
                if bridge.saveStore.restoreBackup(named: name) {
                    self.showToast("存档已恢复")
                    self.reloadPage()
                } else {
                    self.showToast("备份校验未通过，无法恢复")
                }
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    // MARK: - WKUIDelegate（JS 对话框与新窗口的最小等价实现）

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert, animated: true)
    }
}

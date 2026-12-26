import UIKit
import WebKit
import AVFoundation

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView?
    private var bridge: Bridge?
    private var server: LocalServer?
    private var toastLabel: UILabel?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // 音频会话设为游戏类（契约 §9）；回前台/打断结束时必须重新激活——
        // iOS 切后台后会把会话停在未激活状态，游戏显示「正在播放」却没声音（build 5 修复）。
        activateAudioSession()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterruptionEnded),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: AVAudioSession.routeChangeNotification, object: nil)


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
        recoverAudio()
    }

    @objc private func appDidBecomeActive() {
        recoverAudio()
    }

    @objc private func audioInterruptionEnded(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        recoverAudio()
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // LiveContainer 里 UIApplication 通知不一定送达客人应用，viewWillAppear 是另一条回前台路径
        if webView != nil { recoverAudio() }
    }

    // build 7 声音恢复：桌面实测证明游戏的 JS 调度链切后台后能自愈（AUDIO_SIM_TEST.md），
    // 真凶在 iOS 侧「ctx 报 running 但渲染已死」一类状态。故在 build 6 的解锁+resume 之外，
    // 回前台对每个上下文再做一次完整的 suspend→resume 周期，并把原生音频会话的输出
    // 路由写进版本标记（Swift 侧拼接），一次截图即可判读原生侧状态。
    // build 6 声音恢复：游戏自己的 shell.js 在切后台时把全部 AudioContext 锁住——
    // appHidden=true 期间它把每个上下文的 resume() 改成了空操作，只有它自己的
    // setAppHidden(false)（由 __pokeAppPause(false) 触发）或对实例调 __rawResume 能解锁。
    // build 5 调的是被它改过的 resume，所以无效。这次三管齐下：先激活系统音频会话，
    // 再调 __pokeAppPause(false) 走它自己的解锁，最后对登记表里的实例补调 __rawResume；
    // 同时把 hidden 状态与各上下文状态写进页面标题，轮询后显示到版本标记上供截图定位。
    private static let audioRecoverJS = """
    (function(){
      try {
        if (window.__pokeAppPause) window.__pokeAppPause(false);
        var out = [];
        var list = window.__pokeCtxs || [];
        for (var i = 0; i < list.length; i++) {
          var c = list[i];
          try {
            if (c && c.state && c.state !== 'closed') {
              if (typeof c.__rawResume === 'function') { var p = c.__rawResume.call(c); if (p && p.catch) p.catch(function(){}); }
              else if (typeof c.resume === 'function') { var q = c.resume(); if (q && q.catch) q.catch(function(){}); }
            }
            out.push(c ? String(c.state) : 'nil');
          } catch (e) { out.push('err'); }
        }
        setTimeout(function(){
          var cyc = [];
          for (var j = 0; j < list.length; j++) {
            var cc = list[j];
            if (!cc || !cc.state || cc.state === 'closed' || typeof cc.suspend !== 'function') { cyc.push('skip'); continue; }
            (function(c2){
              try {
                var sp = c2.suspend();
                var done = function(){
                  try {
                    if (typeof c2.__rawResume === 'function') { var rp = c2.__rawResume.call(c2); if (rp && rp.catch) rp.catch(function(){}); }
                    else if (typeof c2.resume === 'function') { var rq = c2.resume(); if (rq && rq.catch) rq.catch(function(){}); }
                  } catch (e) {}
                  cyc.push(String(c2.state));
                };
                if (sp && sp.then) sp.then(function(){ setTimeout(done, 250); }); else setTimeout(done, 250);
              } catch (e) { cyc.push('err'); }
            })(cc);
          }
        }, 350);
      } catch (e) {}
    })();
    """

    private func recoverAudio() {
        activateAudioSession()
        for delay in [0.0, 0.4, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.evaluate(Self.audioRecoverJS)
            }
        }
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
        controller.addUserScript(WKUserScript(source: Self.audioKeeperJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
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
        self.webView = webView
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    // 音频引擎登记表（build 5）：包住 AudioContext 构造器，把游戏创建的每个音频上下文
    // 登记下来，供回前台时由 __pokeAudioRecover 统一 resume。
    // build 11 声音看门狗：实机症状是「玩着玩着没声、过一会儿又突然有声」——恢复只靠
    // 生命周期事件触发，LiveContainer 里通知还经常送不到客人应用，前台运行中上下文
    // 被打断/渲染僵死后要等下一次事件才恢复。改为常驻巡查（2 秒一轮，仅页面可见时）：
    // 非 running 的上下文走游戏自己的原始 resume 解锁；running 但 currentTime
    // 几乎不走的判定渲染僵死，做一次 suspend→resume 周期（每上下文 15 秒内最多一次）。
    // OfflineAudioContext 不参与（它靠 startRendering 工作，currentTime 不走是正常）。
    private static let audioKeeperJS = """
    (function(){
      try {
        var reg = window.__pokeCtxs = window.__pokeCtxs || [];
        function wrap(name){
          var Orig = window[name];
          if (!Orig || Orig.__pokeWrapped) return;
          function Wrapped(){
            var args = Array.prototype.slice.call(arguments);
            var c;
            try { c = Reflect.construct(Orig, args, Orig); }
            catch (e) {
              var F = Function.prototype.bind.apply(Orig, [null].concat(args));
              c = new F();
            }
            if (name === 'OfflineAudioContext') { try { c.__pokeOffline = true; } catch (e2) {} }
            reg.push(c);
            return c;
          }
          Wrapped.prototype = Orig.prototype;
          Wrapped.__pokeWrapped = true;
          try { Object.defineProperty(window, name, { value: Wrapped, writable: true, configurable: true }); }
          catch (e) { window[name] = Wrapped; }
        }
        wrap('AudioContext'); wrap('webkitAudioContext'); wrap('OfflineAudioContext');
        function rawResume(c){
          try {
            if (typeof c.__rawResume === 'function') { var p = c.__rawResume.call(c); if (p && p.catch) p.catch(function(){}); }
            else if (typeof c.resume === 'function') { var q = c.resume(); if (q && q.catch) q.catch(function(){}); }
          } catch (e) {}
        }
        window.__pokeAudioRecover = function(){
          for (var i = 0; i < reg.length; i++) {
            var c = reg[i];
            try {
              if (c && typeof c.resume === 'function' && c.state && c.state !== 'running' && c.state !== 'closed') {
                var p = c.resume(); if (p && p.catch) p.catch(function(){});
              }
            } catch (e) {}
          }
        };
        var lastTime = new WeakMap();
        var lastCycle = new WeakMap();
        setInterval(function(){
          try {
            if (document.hidden) return;
            var now = Date.now();
            for (var i = 0; i < reg.length; i++) {
              var c = reg[i];
              if (!c || c.__pokeOffline || !c.state || c.state === 'closed') continue;
              if (c.state !== 'running') {
                if (window.__pokeAppPause) { try { window.__pokeAppPause(false); } catch (e) {} }
                rawResume(c);
                try { lastTime.set(c, c.currentTime); } catch (e) {}
                continue;
              }
              var prev = lastTime.get(c);
              try { lastTime.set(c, c.currentTime); } catch (e) {}
              if (prev === undefined) continue;
              var advanced = c.currentTime - prev;
              if (advanced >= 0 && advanced < 0.5) {
                var lc = lastCycle.get(c) || 0;
                if (now - lc > 15000) {
                  lastCycle.set(c, now);
                  (function(c2){
                    try {
                      var sp = c2.suspend();
                      var done = function(){ rawResume(c2); };
                      if (sp && sp.then) sp.then(function(){ setTimeout(done, 250); }); else setTimeout(done, 250);
                    } catch (e) {}
                  })(c);
                }
              }
            }
          } catch (e) {}
        }, 2000);
      } catch (e) {}
    })();
    """

    func evaluate(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reloadPage() {
        webView?.reload()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        sendInsets()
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
            message: "游戏版本 3.1.0（bundle \(code)）\nPokeExpedition iOS build 11（私服版）\nbundle id com.joexuyi.pokeexpedition",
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

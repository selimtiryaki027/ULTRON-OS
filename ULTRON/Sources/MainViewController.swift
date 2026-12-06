import UIKit
import WebKit

/// ULTRON ana ekranı: uygulamanın içindeki web arayüzünü (WKWebView) gösterir.
///  - Arayüz http://localhost:PORT adresinden yerel olarak sunulur (LocalServer).
///  - Gemini API anahtarını ve eşleştirme kodunu web arayüzü sorar.
///  - "PC" düğmesi: aynı Wi-Fi'deki ULTRON bilgisayarını tarar (LanScanner) ve 6 haneli kodla eşleşir.
final class MainViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {

    private let bg = UIColor(red: 6.0 / 255.0, green: 0.0, blue: 1.0 / 255.0, alpha: 1.0)
    private var web: WKWebView!
    private var server: LocalServer!
    private var webRoot: URL!
    private var scanning = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = bg

        webRoot = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("web")
        server = LocalServer(root: webRoot)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // app.js, "UltronAPK" işaretini görünce uygulama (APK/iOS) modunu açar
        config.applicationNameForUserAgent = "UltronAPK/1.0 (iOS)"
        config.userContentController.add(self, name: "ultron")
        config.userContentController.addUserScript(makeBridgeScript())

        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isOpaque = false
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        view.addSubview(web)

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appBecameActive),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        startWeb()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        web.frame = view.bounds.inset(by: view.safeAreaInsets)
    }

    // MARK: - Yerel sunucu + sayfa

    private func makeBridgeScript() -> WKUserScript {
        let file = webRoot.appendingPathComponent("ios_bridge.js")
        let source = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    private func startWeb() {
        if let port = server.start(), let url = URL(string: "http://localhost:\(port)/") {
            web.load(URLRequest(url: url))
        } else {
            showFatal("Yerel sunucu başlatılamadı. Uygulamayı kapatıp yeniden aç.")
        }
    }

    private func showFatal(_ text: String) {
        let html = "<html><body style='background:#060001;color:#f1d9d9;font-family:-apple-system;padding:32px;line-height:1.5'>\(text)</body></html>"
        web.loadHTMLString(html, baseURL: nil)
    }

    /// Arka plandan dönünce iOS yerel sunucuyu kapatmış olabilir; yalnızca bozuksa yeniden başlat.
    @objc private func appBecameActive() {
        server.checkHealth { [weak self] ok in
            if !ok {
                DispatchQueue.main.async { self?.startWeb() }
            }
        }
    }

    // MARK: - JS → Swift

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "ultron",
              message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == "localhost",
              let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else { return }

        switch cmd {
        case "scanLan":
            startScan()
        case "pair":
            guard let host = body["host"] as? String,
                  let port = body["port"] as? Int,
                  let code = body["code"] as? String else { return }
            startPair(host: host, port: port, code: code)
        default:
            break
        }
    }

    private func startScan() {
        if scanning { return }
        scanning = true
        Task.detached { [weak self] in
            let prefixes = LanScanner.prefixes()
            if prefixes.isEmpty {
                self?.push("__ultronScan", ["type": "error", "text": "Wi-Fi / yerel ağ bağlantısı bulunamadı."])
            } else {
                await LanScanner.scan(
                    prefixes: prefixes,
                    port: 8765,
                    onProgress: { done, total in
                        self?.push("__ultronScan", ["type": "progress", "done": done, "total": total])
                    },
                    onFound: { found in
                        self?.push("__ultronScan", found)
                    })
                self?.push("__ultronScan", ["type": "done"])
            }
            DispatchQueue.main.async { self?.scanning = false }
        }
    }

    private func startPair(host: String, port: Int, code: String) {
        Task.detached { [weak self] in
            let result = await LanScanner.pair(host: host, port: port, code: code)
            self?.push("__ultronPair", result)
        }
    }

    // MARK: - Swift → JS   (window.<fn>(<json>))

    private func push(_ fn: String, _ obj: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let js = "window.\(fn)&&window.\(fn)(\(json))"
        DispatchQueue.main.async { [weak self] in
            self?.web.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    // MARK: - Gezinti: yalnızca kendi sayfamız; dış bağlantılar Safari'de açılır

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "about" || url.host == "localhost" {
            decisionHandler(.allow)
            return
        }
        if scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            let scheme = (url.scheme ?? "").lowercased()
            if scheme == "http" || scheme == "https" { UIApplication.shared.open(url) }
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    // MARK: - Mikrofon / kamera izni: yalnızca uygulamanın kendi sayfası için

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host == "localhost" ? .grant : .deny)
    }
}

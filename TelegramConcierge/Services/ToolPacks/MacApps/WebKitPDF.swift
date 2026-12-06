import Foundation
#if os(macOS)
import AppKit
import CoreGraphics
import WebKit
import Network

// MARK: - WebKit fallback for HTML→PDF (plan v7.3 §27)

enum WebKitIsolation {
    /// Block everything, then let only local schemes through (one rule per
    /// scheme: WebKit rejects `|` in `url-filter`).
    static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}},\
    {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}},\
    {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},\
    {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}]
    """

    /// Prints backgrounds like Chrome and keeps the text of substituted
    /// glyphs extractable (report §25).
    static let css = #"* { print-color-adjust: exact !important; -webkit-print-color-adjust: exact !important; font-variant-ligatures: none !important; font-feature-settings: "calt" 0, "liga" 0, "clig" 0, "dlig" 0, "case" 0 !important }"#

    /// Briglia's own script (runs with page JavaScript off): adds the CSS.
    static var injectionScript: String {
        let quoted = css.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "var s=document.createElement('style');s.textContent=\"\(quoted)\";(document.head||document.documentElement).appendChild(s);"
    }

    /// Rule list, JavaScript off, non-persistent store, injected CSS, the
    /// file-only navigation policy, and the print settings.
    static var isolationConfigId: String {
        HTMLPDFConfigId.of(.object([
            "engine": .string("webkit"), "format": .int(1), "rules": .string(rules), "pageJavaScript": .bool(false),
            "dataStore": .string("nonPersistent"), "css": .string(css), "navigation": .string("file-and-about-only"),
            "print": .string("runModal; margins 0; no scaling; horizontal fit"),
        ]))
    }

    /// WebKit's own switches for link prefetch, turned on in the matrix's
    /// positive controls (§29.2).
    static let prefetchFeatures: Set<String> = ["LinkPrefetchEnabled", "SpeculationRulesPrefetchEnabled"]

    /// The WebKit actually loaded by this process (a Safari or security
    /// update changes it).
    static var build: String? {
        Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] as? String
    }

    static func admitted(build: String?) -> Bool {
        guard let build else { return false }
        return HTMLPDFProvenList.contains(.webkit, version: build, configId: isolationConfigId)
    }

    /// What the agent is told whenever WebKit printed (§27.5).
    static let limitations = [
        "CSS @page size is ignored: the paper is the requested A4 or Letter",
        "no @page margin boxes, so no page-number headers or footers",
        "the layout is about 6.5 % larger than Chrome's (more pages)",
        "page JavaScript does not run: content drawn by scripts must be static HTML or SVG",
        "ligatures and contextual alternates are switched off (slightly different typography)",
        "the injected print CSS can be overridden by the page's own !important rules; run the source-content audit",
    ]
}

/// Controls only: asks WebKit to load the page's icon (WebKit loads no
/// favicon without such a delegate, §29.1).
final class WebKitIconDelegate: NSObject {
    var installed = false
    @objc(webView:shouldLoadIconWithParameters:completionHandler:)
    func webView(_ w: WKWebView, shouldLoadIconWithParameters p: AnyObject, completionHandler: @escaping (((Data) -> Void)?) -> Void) {
        completionHandler({ _ in })
    }
}

/// `briglia __webkit-pdf --in <html> --out <pdf> --paper a4|letter --run-dir <dir>`
/// Dispatched first in `main` (no assistant start-up). Needs a GUI login
/// session: paged printing needs `NSApplication` and an off-screen window.
/// Prints one JSON line on stdout. Exit 0 = PDF written.
enum WebKitPDFHelper {
    /// `production` is the only variant a render ever uses. The others exist
    /// for the local isolation matrix's positive controls (§27.3, §29):
    /// `control` = rule list off, page JavaScript on, every navigation
    /// allowed, WebKit's prefetch feature switches on and an icon-loading
    /// delegate set; `control-nojs` = the same with page JavaScript off.
    /// `rules-js` = production with page JavaScript on (recorded by the matrix).
    enum Variant: String { case production, control, controlNoJS = "control-nojs", rulesJS = "rules-js" }

    struct Args {
        var input: URL; var output: URL; var paper: String; var runDir: URL
        var variant: Variant = .production
        /// `host:port` of an HTTP CONNECT proxy for the data store (matrix only).
        var proxy: (host: String, port: UInt16)? = nil
        /// Seconds to wait after the load before printing (matrix only).
        var settle: Double = 0
    }

    static func parse(_ a: [String]) -> Args? {
        var d: [String: String] = [:]
        var i = 0
        while i + 1 < a.count, a[i].hasPrefix("--") { d[String(a[i].dropFirst(2))] = a[i + 1]; i += 2 }
        guard i == a.count, let inp = d["in"], let out = d["out"], let run = d["run-dir"],
              inp.hasPrefix("/"), out.hasPrefix("/"), run.hasPrefix("/") else { return nil }
        let paper = d["paper"] ?? "a4"
        guard paper == "a4" || paper == "letter" else { return nil }
        var a = Args(input: URL(fileURLWithPath: inp), output: URL(fileURLWithPath: out), paper: paper,
                     runDir: URL(fileURLWithPath: run, isDirectory: true))
        if let v = d["variant"] { guard let variant = Variant(rawValue: v) else { return nil }; a.variant = variant }
        if let p = d["proxy"] {
            guard let colon = p.lastIndex(of: ":"), let port = UInt16(p[p.index(after: colon)...]) else { return nil }
            a.proxy = (String(p[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port)
        }
        if let w = d["settle"] { guard let v = Double(w), v >= 0, v <= 20 else { return nil }; a.settle = v }
        return a
    }

    static func emit(_ fields: [String: Any], exit code: Int32) -> Never {
        var f = fields
        f["engine"] = "webkit"
        if let b = WebKitIsolation.build { f["engine_version"] = b }
        if let data = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys, .withoutEscapingSlashes]) {
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
        Foundation.exit(code)
    }

    /// Apple: NULL outside a Quartz GUI session or when WindowServer is
    /// disabled. Checked before any AppKit or window initialisation.
    static func hasGUISession() -> Bool {
        if PackSeams.env("BRIGLIA_PACK_TEST_NO_GUI") == "1" { return false }
        return CGSessionCopyCurrentDictionary() != nil
    }

    static func main(_ argv: [String]) -> Never {
        guard let args = parse(argv) else { emit(["ok": false, "cause": "usage"], exit: 2) }
        guard hasGUISession() else {
            emit(["ok": false, "cause": "no_gui_session", "error": "render_unavailable",
                  "detail": "printing HTML to PDF needs a logged-in Mac session"], exit: 3)
        }
        let hang = PackSeams.env("BRIGLIA_PACK_TEST_WEBKIT_HANG")
        if hang == "outer" { while true { sleep(60) } }
        guard RuntimeFS.kind(args.input.path) == .regular else { emit(["ok": false, "cause": "input_missing"], exit: 2) }
        guard RuntimeFS.kind(args.output.path) == .absent else { emit(["ok": false, "cause": "output_exists"], exit: 2) }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let job = WebKitPDFJob(args)
        if hang != "inner" { DispatchQueue.main.async { job.start() } }
        // The helper's own watchdog, inside the parent's 60 s group deadline;
        // both end as `timeout` (§27.2).
        let watchdog = PackSeams.env("BRIGLIA_PACK_TEST_WEBKIT_WATCHDOG").flatMap(Double.init) ?? 55
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdog) { emit(["ok": false, "cause": "timeout"], exit: 9) }
        NSApp.run()
        emit(["ok": false, "cause": "run_loop_ended"], exit: 9)
    }
}

final class WebKitPDFJob: NSObject, WKNavigationDelegate {
    let args: WebKitPDFHelper.Args
    var webView: WKWebView?
    var window: NSWindow?
    private var printed = false

    init(_ args: WebKitPDFHelper.Args) { self.args = args }

    static func configuration(_ args: WebKitPDFHelper.Args) -> WKWebViewConfiguration {
        let cfg = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        if let p = args.proxy, let port = NWEndpoint.Port(rawValue: p.port) {
            store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(p.host), port: port))]
        }
        cfg.websiteDataStore = store
        cfg.defaultWebpagePreferences.allowsContentJavaScript = args.variant == .control || args.variant == .rulesJS
        cfg.userContentController.addUserScript(WKUserScript(source: WebKitIsolation.injectionScript,
                                                             injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        return cfg
    }

    /// Controls only: turn WebKit's prefetch feature switches on and read
    /// them back (§29.2 records the observed state).
    var featureState: [String: Bool] = [:]
    let iconDelegate = WebKitIconDelegate()

    func enableControlFeatures(_ cfg: WKWebViewConfiguration) {
        typealias SetFn = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        typealias GetFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let prefs = cfg.preferences
        let set = NSSelectorFromString("_setEnabled:forFeature:")
        let get = NSSelectorFromString("_isEnabledForFeature:")
        guard prefs.responds(to: set), prefs.responds(to: get),
              let features = WKPreferences.value(forKey: "_features") as? [NSObject] else { return }
        let setter = unsafeBitCast(prefs.method(for: set), to: SetFn.self)
        let getter = unsafeBitCast(prefs.method(for: get), to: GetFn.self)
        for f in features {
            guard let key = f.value(forKey: "key") as? String, WebKitIsolation.prefetchFeatures.contains(key) else { continue }
            setter(prefs, set, true, f)
            featureState[key] = getter(prefs, get, f)
        }
    }

    func start() {
        let cfg = Self.configuration(args)
        let isControl = args.variant == .control || args.variant == .controlNoJS
        if isControl { enableControlFeatures(cfg) }
        let open = { [self] in
            let frame = NSRect(x: 0, y: 0, width: 794, height: 1123)
            let wv = WKWebView(frame: frame, configuration: cfg)
            wv.navigationDelegate = self
            if isControl {
                let sel = NSSelectorFromString("_setIconLoadingDelegate:")
                if wv.responds(to: sel) { wv.perform(sel, with: iconDelegate); iconDelegate.installed = true }
            }
            let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = wv            // never ordered front
            self.webView = wv
            self.window = win
            wv.loadFileURL(args.input, allowingReadAccessTo: args.input.deletingLastPathComponent())
        }
        guard !isControl else { open(); return }
        let store = WKContentRuleListStore(url: args.runDir.appendingPathComponent("rules", isDirectory: true))
        guard let store else { WebKitPDFHelper.emit(["ok": false, "cause": "rules_store_unavailable"], exit: 6) }
        store.compileContentRuleList(forIdentifier: "briglia-block-all", encodedContentRuleList: WebKitIsolation.rules) { list, err in
            guard let list else {
                WebKitPDFHelper.emit(["ok": false, "cause": "rules_compile_failed", "detail": "\(String(describing: err))"], exit: 6)
            }
            cfg.userContentController.add(list)
            open()
        }
    }

    /// Only the local document and `about:` may be navigated to (controls:
    /// everything, so the iframe case can fire).
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let u = action.request.url
        let isControl = args.variant == .control || args.variant == .controlNoJS
        decisionHandler(isControl || u?.isFileURL == true || u?.scheme == "about" ? .allow : .cancel)
    }

    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) {
        WebKitPDFHelper.emit(["ok": false, "cause": "load_failed", "detail": e.localizedDescription], exit: 4)
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) {
        WebKitPDFHelper.emit(["ok": false, "cause": "load_failed", "detail": e.localizedDescription], exit: 4)
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        guard !printed, window != nil else { return }
        printed = true
        if args.settle > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + args.settle) { self.startPrint(w) }
        } else { startPrint(w) }
    }

    func startPrint(_ w: WKWebView) {
        guard let win = window else { return }
        let info = NSPrintInfo(dictionary: [.jobSavingURL: args.output])
        info.jobDisposition = .save
        info.paperSize = args.paper == "letter" ? NSSize(width: 612, height: 792) : NSSize(width: 595.28, height: 841.89)
        info.topMargin = 0; info.bottomMargin = 0; info.leftMargin = 0; info.rightMargin = 0
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        let op = w.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = w.bounds
        // Asynchronous: the synchronous run() hung in M0.
        op.runModal(for: win, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: nil)
    }

    @objc func printed(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        guard success else { WebKitPDFHelper.emit(["ok": false, "cause": "print_failed"], exit: 5) }
        guard let pages = HeadlessShellPDF.validPDF(args.output) else {
            WebKitPDFHelper.emit(["ok": false, "cause": "no_valid_pdf"], exit: 5)
        }
        var out: [String: Any] = ["ok": true, "pages": pages, "isolationConfigId": WebKitIsolation.isolationConfigId,
                                  "variant": args.variant.rawValue]
        if args.variant == .control || args.variant == .controlNoJS {
            out["features"] = featureState
            out["iconDelegate"] = iconDelegate.installed
        }
        WebKitPDFHelper.emit(out, exit: 0)
    }
}
#endif

import Foundation
#if os(macOS)
import CoreGraphics
import Darwin
import PDFKit

// MARK: - HTML→PDF engine choice, Chrome self-test, WebKit helper (§26.4, §27)

extension MacAppsHarness {
    func runHTMLPDF() {
        runDecision()
        runChromeFlags()
        runProvenAndCache()
        runFakeChrome()
        runChromeState()
        runRenderRequest()
        runWebKitHelper()
    }

    // MARK: Decision table

    func runDecision() {
        run("decision") {
            let c = MacAppCandidate(path: "/A/Google Chrome.app", bundle: "/A/Google Chrome.app", version: "158.0.8127.108",
                                    executable: "/A/x", source: "applications", cdhash: "aa", requirement: "r")
            func d(_ s: HTMLPDFFacts.ChromeState, _ wk: Bool) -> HTMLPDFDecision {
                HTMLPDFRender.decide(HTMLPDFFacts(chrome: s, webkitBuild: "22625.1", webkitAdmitted: wk))
            }
            check("MB1", "Chrome is used whenever it is admitted, even if WebKit is admitted too", d(.admitted(c), true) == .chrome(c) && d(.admitted(c), false) == .chrome(c))
            check("MB2", "an unlisted Chrome version falls back to an admitted WebKit, naming the version",
                  d(.notProven(version: "158.0.8127.110"), true) == .webkit(reason: "Chrome 158.0.8127.110 not yet checked by Briglia"))
            check("MB3", "a failed Chrome self-test and a missing Chrome fall back to WebKit with their reason",
                  d(.selfTestFailed(version: "158.0.8127.108", why: "x"), true) == .webkit(reason: "Chrome 158.0.8127.108 self-test failed: x")
                  && d(.notInstalled, true) == .webkit(reason: "Chrome not installed yet"))
            if case .refuse(let r) = d(.notProven(version: "158.0.1.1"), false) {
                check("MB4", "with WebKit unadmitted nothing prints: refusal names both engines", r.contains("158.0.1.1") && r.contains("WebKit 22625.1"), r)
            } else { check("MB4", "with WebKit unadmitted nothing prints", false) }
        }
    }

    // MARK: Chrome flags and configuration id

    func runChromeFlags() {
        run("chrome flags") {
            let args = ChromeHTMLPDF.arguments(input: URL(fileURLWithPath: "/in.html"), output: URL(fileURLWithPath: "/o.pdf"),
                                               profile: URL(fileURLWithPath: "/p"))
            check("MB10", "every render passes --use-mock-keychain, a throw-away profile, headless=new, and never --no-sandbox",
                  args.contains("--use-mock-keychain") && args.contains("--user-data-dir=/p") && args.contains("--headless=new")
                  && !args.contains { $0.contains("no-sandbox") } && args.last == "file:///in.html")
            check("MB11", "the network-off flags are present in production and absent only in the control",
                  ChromeHTMLPDF.isolationFlags.allSatisfy(args.contains)
                  && !ChromeHTMLPDF.isolationFlags.contains { ChromeHTMLPDF.arguments(input: URL(fileURLWithPath: "/i"), output: URL(fileURLWithPath: "/o"),
                                                                                       profile: URL(fileURLWithPath: "/p"), isolated: false).contains($0) }
                  && args.contains("--webrtc-ip-handling-policy=disable_non_proxied_udp"))
            var changed = ChromeHTMLPDF.isolationFlags; changed.removeLast()
            check("MB12", "the isolationConfigId is stable and changes when any flag changes",
                  ChromeHTMLPDF.isolationConfigId == ChromeHTMLPDF.configId(base: ChromeHTMLPDF.baseFlags, isolation: ChromeHTMLPDF.isolationFlags)
                  && ChromeHTMLPDF.isolationConfigId != ChromeHTMLPDF.configId(base: ChromeHTMLPDF.baseFlags, isolation: changed)
                  && ChromeHTMLPDF.isolationConfigId.count == 64)
            check("MB13", "the WebKit configuration id covers the injected CSS and the rule list; the CSS turns off calt/liga and prints backgrounds",
                  WebKitIsolation.injectionScript.contains("calt") && WebKitIsolation.css.contains("print-color-adjust: exact")
                  && WebKitIsolation.rules.contains(#""url-filter":".*""#) && WebKitIsolation.isolationConfigId.count == 64
                  && WebKitIsolation.isolationConfigId != ChromeHTMLPDF.isolationConfigId)
        }
    }

    // MARK: Proven list and self-test cache

    func runProvenAndCache() {
        run("proven list") {
            check("MB20", "the compiled proven list is empty: plan acceptance admits no build", HTMLPDFProvenList.compiled.isEmpty)
            let id = ChromeHTMLPDF.isolationConfigId
            try writeSeam(proven: [HTMLPDFProven(engine: .chrome, version: "158.0.8127.108", isolationConfigId: id)])
            check("MB21", "exact version and configuration only: a same-major patch release or another configuration is not admitted",
                  HTMLPDFProvenList.contains(.chrome, version: "158.0.8127.108", configId: id)
                  && !HTMLPDFProvenList.contains(.chrome, version: "158.0.8127.110", configId: id)
                  && !HTMLPDFProvenList.contains(.chrome, version: "158.0.8127.108", configId: String(repeating: "0", count: 64))
                  && !HTMLPDFProvenList.contains(.webkit, version: "158.0.8127.108", configId: id))
            try writeSeam(proven: [HTMLPDFProven(engine: .webkit, version: WebKitIsolation.build ?? "?", isolationConfigId: WebKitIsolation.isolationConfigId)])
            check("MB22", "WebKit is admitted only for the loaded build with this configuration",
                  WebKitIsolation.admitted(build: WebKitIsolation.build) && !WebKitIsolation.admitted(build: "1.0") && !WebKitIsolation.admitted(build: nil))
        }
        run("selftest cache") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let rec = ChromeSelfTestRecord(version: "158.0.8127.108", executable: "/A/chrome", cdhash: "h1", isolationConfigId: "c1", passedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                           productionTcp: 0, productionUdp: 0, controlTcp: 8, controlUdp: 1)
            try PackFS.writeJSON(rec, MacAppRecords.chromeSelfTest)
            check("MB23", "the self-test cache answers only for the same version, executable path, code and configuration",
                  MacAppRecords.passingSelfTest(version: "158.0.8127.108", executable: "/A/chrome", cdhash: "h1", configId: "c1") == rec
                  && MacAppRecords.passingSelfTest(version: "158.0.8127.110", executable: "/A/chrome", cdhash: "h1", configId: "c1") == nil
                  && MacAppRecords.passingSelfTest(version: "158.0.8127.108", executable: "/B/chrome", cdhash: "h1", configId: "c1") == nil
                  && MacAppRecords.passingSelfTest(version: "158.0.8127.108", executable: "/A/chrome", cdhash: "h2", configId: "c1") == nil
                  && MacAppRecords.passingSelfTest(version: "158.0.8127.108", executable: "/A/chrome", cdhash: "h1", configId: "c2") == nil)
            check("MB24", "launch records: a first launch is recognised once, per executable and version",
                  !MacAppRecords.hasLaunched("/A/chrome", "1") && { MacAppRecords.recordLaunch("/A/chrome", "1"); return true }()
                  && MacAppRecords.hasLaunched("/A/chrome", "1") && !MacAppRecords.hasLaunched("/A/chrome", "2"))
        }
    }

    func writeSeam(proven: [HTMLPDFProven]) throws {
        let url = group.appendingPathComponent("seam.json")
        var file = (try? JSONDecoder().decode(MacAppSeamFile.self, from: Data(contentsOf: url)))
            ?? MacAppSeamFile(roots: [sysApps.path, userApps.path], launchServices: false)
        file.proven = proven
        try JSONEncoder().encode(file).write(to: url)
        setenv(MacAppSeams.key, url.path, 1)
    }
}
#endif

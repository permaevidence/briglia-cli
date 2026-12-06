import Foundation
#if os(macOS)
import CoreGraphics
import Darwin
import PDFKit

// MARK: - HTML→PDF: the WebKit fallback (§27, §31)

extension MacAppsHarness {
    /// Since v7.8 the official Chrome no longer prints (§31.1 item 3); the
    /// pinned headless shell is tested by `__htmlpdf-selftest`. Here: the
    /// WebKit fallback's own admission and the request through WebKit.
    func runHTMLPDF() {
        runWebKitAdmission()
        runRenderRequest()
        runWebKitHelper()
    }

    func runWebKitAdmission() {
        run("webkit admission") {
            check("MB13", "the WebKit configuration id covers the injected CSS and the rule list; the CSS turns off calt/liga and prints backgrounds",
                  WebKitIsolation.injectionScript.contains("calt") && WebKitIsolation.css.contains("print-color-adjust: exact")
                  && WebKitIsolation.rules.contains(#""url-filter":".*""#) && WebKitIsolation.isolationConfigId.count == 64
                  && WebKitIsolation.isolationConfigId != HeadlessShellPDF.isolationConfigId)
            check("MB20", "the compiled proven list is empty (no CI job since v7.8): only the local matrix admits WebKit", HTMLPDFProvenList.compiled.isEmpty)
            try writeSeam(proven: [HTMLPDFProven(engine: .webkit, version: WebKitIsolation.build ?? "?", isolationConfigId: WebKitIsolation.isolationConfigId)])
            check("MB22", "WebKit is admitted only for the loaded build with this configuration",
                  WebKitIsolation.admitted(build: WebKitIsolation.build) && !WebKitIsolation.admitted(build: "1.0") && !WebKitIsolation.admitted(build: nil))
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

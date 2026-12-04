import Foundation
#if os(macOS)
import CoreGraphics
import Darwin
import PDFKit

extension MacAppsHarness {
    // MARK: The whole request (`__html-pdf`)

    func runRenderRequest() {
        run("render request") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let page = group.appendingPathComponent("p.html")
            try Data("<p>hi</p>".utf8).write(to: page)
            let refuse = HTMLPDFFacts(chrome: .notProven(version: "158.0.1.1"), webkitBuild: "1", webkitAdmitted: false)
            let out = group.appendingPathComponent("r.pdf")
            let r = HTMLPDFRender.render(input: page, output: out, paper: "a4", facts: refuse)
            check("MD1", "nothing admitted: render_isolation_unavailable, no file, and the reason is recorded for /status",
                  !r.ok && r.error == "render_isolation_unavailable" && RuntimeFS.kind(out.path) == .absent
                  && (try? PackFS.readJSON(HTMLPDFResult.self, MacAppRecords.lastRender))?.error == "render_isolation_unavailable", "\(r)")
            let dir = fakeDir("fake")
            let c = try FakeChrome.make(in: dir)
            let ok = HTMLPDFRender.render(input: page, output: out, paper: "a4",
                                          facts: HTMLPDFFacts(chrome: .admitted(c), webkitBuild: "1", webkitAdmitted: true))
            check("MD2", "an admitted Chrome prints; the result names the engine and version; the PDF is at the requested path",
                  ok.ok && ok.engine == "chrome" && ok.engineVersion == c.version && ok.pages == 2 && ok.limitations == nil
                  && RuntimeFS.kind(out.path) == .regular, "\(ok)")
            let again = HTMLPDFRender.render(input: page, output: out, paper: "a4",
                                             facts: HTMLPDFFacts(chrome: .admitted(c), webkitBuild: "1", webkitAdmitted: true))
            check("MD3", "an existing output is refused before anything runs", again.error == "bad_request" && again.cause == "output_exists")
            let missing = HTMLPDFRender.render(input: group.appendingPathComponent("none.html"), output: group.appendingPathComponent("x.pdf"),
                                               paper: "a4", facts: refuse)
            check("MD4", "a missing input and an unknown paper are bad requests",
                  missing.cause == "input_missing"
                  && HTMLPDFRender.render(input: page, output: group.appendingPathComponent("y.pdf"), paper: "a3", facts: refuse).cause == "paper")
            let real = group.appendingPathComponent("output-real", isDirectory: true)
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            let linked = group.appendingPathComponent("output-link")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
            let viaLink = HTMLPDFRender.render(input: page, output: linked.appendingPathComponent("v.pdf"), paper: "a4",
                                               facts: HTMLPDFFacts(chrome: .admitted(c), webkitBuild: "1", webkitAdmitted: true))
            check("MD6", "a destination folder reached through a link is accepted; the PDF lands in the real folder",
                  viaLink.ok && RuntimeFS.kind(real.appendingPathComponent("v.pdf").path) == .regular, "\(viaLink)")
            let staged = group.appendingPathComponent("staged.pdf")
            try FakeChrome.writePDF(staged, pages: 1)
            let taken = real.appendingPathComponent("taken.pdf")
            try Data("mine".utf8).write(to: taken)
            let clash = HTMLPDFRender.publish(staged, to: taken)
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: real.path))?.filter { $0.hasSuffix(".partial") } ?? ["?"]
            check("MD7", "a file that appears at the destination meanwhile is never replaced (output_exists), and no partial is left",
                  clash?.cause == "output_exists" && (try? Data(contentsOf: taken)) == Data("mine".utf8) && leftovers.isEmpty, "\(String(describing: clash))")
            setenv("BRIGLIA_PACK_TEST_NO_GUI", "1", 1)
            defer { unsetenv("BRIGLIA_PACK_TEST_NO_GUI") }
            let nogui = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("g.pdf"), paper: "a4",
                                             facts: HTMLPDFFacts(chrome: .notInstalled, webkitBuild: WebKitIsolation.build, webkitAdmitted: true))
            check("MD5", "without a GUI session the WebKit helper refuses: render_unavailable / no_gui_session, with the fallback reason",
                  !nogui.ok && nogui.error == "render_unavailable" && nogui.cause == "no_gui_session" && nogui.engine == "webkit"
                  && nogui.reason == "Chrome not installed yet", "\(nogui)")
        }
    }

    // MARK: The WebKit helper itself (needs a GUI login session)

    func runWebKitHelper() {
        run("webkit helper") {
            guard CGSessionCopyCurrentDictionary() != nil else {
                check("ME0", "WebKit print checks skipped: no GUI session in this run (the refusal is MD5)", true); return
            }
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let canary = try LoopbackCanary()
            defer { canary.stop() }
            let h = "http://127.0.0.1:\(canary.tcpPort)"
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="\(h)/s.css">
            <style>@import url("\(h)/i.css"); .box{width:40mm;height:20mm;background:#c00} .pb{break-after:page}</style></head>
            <body><p class="pb">Sentinel ALPHA-7731 -&gt; [CAPS] office</p><div class="box"></div><img src="\(h)/x.png">
            <p id="js">STATIC</p><script>document.getElementById("js").textContent="JSRAN"; fetch("\(h)/f");</script></body></html>
            """
            let page = group.appendingPathComponent("w.html")
            try Data(html.utf8).write(to: page)
            let homeBefore = MacAppsFixture.treeDigest(URL(fileURLWithPath: NSHomeDirectory()))
            let facts = HTMLPDFFacts(chrome: .notProven(version: "158.0.8127.110"), webkitBuild: WebKitIsolation.build, webkitAdmitted: true)
            let out = group.appendingPathComponent("w.pdf")
            let r = HTMLPDFRender.render(input: page, output: out, paper: "a4", facts: facts)
            let doc = PDFDocument(url: out)
            let text = doc?.string ?? ""
            check("ME1", "WebKit prints a paged PDF; the result says webkit, its build, the reason and the limitations",
                  r.ok && r.engine == "webkit" && r.engineVersion == WebKitIsolation.build && r.reason == "Chrome 158.0.8127.110 not yet checked by Briglia"
                  && r.limitations == WebKitIsolation.limitations && r.pages == 2, "\(r)")
            check("ME2", "the injected CSS keeps hyphens, arrows and brackets extractable", text.contains("ALPHA-7731") && text.contains("[CAPS]"), text)
            check("ME3", "page JavaScript does not run", text.contains("STATIC") && !text.contains("JSRAN"), text)
            let size = doc?.page(at: 0)?.bounds(for: .mediaBox).size
            check("ME4", "A4 is the requested paper", size.map { abs($0.width - 595.28) < 1 && abs($0.height - 841.89) < 1 } == true, "\(String(describing: size))")
            Thread.sleep(forTimeInterval: 1)
            check("ME5", "no request left the page (stylesheet, @import, image, fetch)", canary.counts.tcpAccepts == 0 && canary.counts.udpPackets == 0,
                  "\(canary.counts)")
            check("ME6", "nothing was written into the home folder", MacAppsFixture.treeDigest(URL(fileURLWithPath: NSHomeDirectory())) == homeBefore)
            let letter = group.appendingPathComponent("l.pdf")
            _ = HTMLPDFRender.render(input: page, output: letter, paper: "letter", facts: facts)
            let ls = PDFDocument(url: letter)?.page(at: 0)?.bounds(for: .mediaBox).size
            check("ME7", "Letter is honoured when asked", ls.map { abs($0.width - 612) < 1 && abs($0.height - 792) < 1 } == true, "\(String(describing: ls))")
            setenv("BRIGLIA_PACK_TEST_WEBKIT_HANG", "outer", 1)
            let t0 = Date()
            let hung = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("h.pdf"), paper: "a4", facts: facts, webkitDeadline: 3)
            check("ME8", "a helper hung before its own watchdog is killed at the group deadline: timeout (deadline)",
                  hung.error == "timeout" && hung.cause == "deadline" && hung.engine == "webkit" && Date().timeIntervalSince(t0) < 12, "\(hung)")
            setenv("BRIGLIA_PACK_TEST_WEBKIT_HANG", "inner", 1)
            setenv("BRIGLIA_PACK_TEST_WEBKIT_WATCHDOG", "2", 1)
            defer { unsetenv("BRIGLIA_PACK_TEST_WEBKIT_HANG"); unsetenv("BRIGLIA_PACK_TEST_WEBKIT_WATCHDOG") }
            let inner = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("i.pdf"), paper: "a4", facts: facts, webkitDeadline: 20)
            check("ME9", "the helper's own watchdog is also a timeout (not render_failed)",
                  inner.error == "timeout" && inner.cause == "timeout" && inner.engine == "webkit", "\(inner)")
        }
    }
}
#endif

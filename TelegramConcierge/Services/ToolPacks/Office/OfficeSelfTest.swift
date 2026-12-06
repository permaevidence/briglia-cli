import Foundation

// MARK: - The first-use self-test (plan §32.5; replaces §7.4's install-time row)
//
// Before the first conversion with an engine identity and font
// configuration: Briglia's DOCX, XLSX and PPTX fixtures each convert to a
// one-page PDF, and with Briglia's fonts in use the Inter fixture must embed
// a font named Inter. Only a pass is recorded; a failure answers
// `engine_selftest_failed` and the next conversion tries again.

enum OfficeSelfTest {
    struct Case { var name: String; var data: Data; var needsInter: Bool }

    static func cases(withFonts: Bool) -> [Case] {
        var out: [Case] = []
        for (n, b64) in [("selftest.docx", OfficeSelfTestFixtures.docx), ("selftest.xlsx", OfficeSelfTestFixtures.xlsx),
                         ("selftest.pptx", OfficeSelfTestFixtures.pptx)] {
            out.append(Case(name: n, data: Data(base64Encoded: b64) ?? Data(), needsInter: false))
        }
        out.append(Case(name: "selftest-inter.fodt", data: Data(OfficeSelfTestFixtures.interFodt.utf8), needsInter: withFonts))
        return out
    }

    /// Briglia's fonts are in use: the Linux pack's closure always has them;
    /// the macOS app only when the fonts generation is linked in.
    static func usesBrigliaFonts(_ e: OfficeEngine) -> Bool { e.source == "pack" || e.fontsDir != nil }

    static func run(_ engine: OfficeEngine, cancel: OfficeCancel) -> OfficeFailure? {
        let work: OfficeRunFolder
        do { work = try OfficeRunFolder.create() } catch { return OfficeFailure(error: "engine_selftest_failed", cause: "run_folder", detail: "\(error)") }
        defer { work.remove() }
        for (i, c) in cases(withFonts: usesBrigliaFonts(engine)).enumerated() {
            let input = work.inDir.appendingPathComponent(c.name)
            let output = work.out.appendingPathComponent("\(i)-\(c.name).pdf")
            guard !c.data.isEmpty, FileManager.default.createFile(atPath: input.path, contents: c.data) else {
                return OfficeFailure(error: "engine_selftest_failed", cause: "fixture", detail: "the fixture \(c.name) could not be written")
            }
            let r = OfficeConvert.runOne(engine, source: input, output: output, format: "pdf", cancel: cancel)
            if r.error == "cancelled" { return OfficeFailure(error: "cancelled", detail: "the conversion was cancelled") }
            if let problem = verdict(r, output: output, needsInter: c.needsInter) {
                return OfficeFailure(error: "engine_selftest_failed", cause: c.name, detail: problem,
                                     userAction: engine.source == "pack" ? nil : "Check that LibreOffice opens normally on this Mac.",
                                     next: engine.source == "pack" ? ["briglia-toolchain fix \(OfficePack.id)"] : [])
            }
        }
        return nil
    }

    /// nil when a fixture's conversion passes (pure apart from reading `output`).
    static func verdict(_ r: OfficeConvertResult, output: URL, needsInter: Bool) -> String? {
        guard r.ok else { return "\(r.error ?? "conversion_failed"): \(r.detail ?? "")" }
        guard r.pages == 1 else { return "expected one page, got \(r.pages.map(String.init) ?? "none")" }
        if needsInter {
            guard let d = FileManager.default.contents(atPath: output.path), OfficePDF.embedsFont(d, family: "Inter") else {
                return "the PDF does not embed Briglia's Inter font"
            }
        }
        return nil
    }
}

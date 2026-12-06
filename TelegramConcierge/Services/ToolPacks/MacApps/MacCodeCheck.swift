import Foundation
#if os(macOS)
import Security

/// In-process code-signature checks with the Security framework (plan §26.2,
/// §26.3). Never a `/usr/bin` shim, never `stapler`; `/usr/bin/codesign` and
/// `/usr/sbin/spctl` are for diagnostics only.
enum MacCodeCheck {
    struct Outcome: Equatable {
        var ok: Bool
        var status: OSStatus
        var message: String
        /// The code directory hash (hex) of the validated code: for an app,
        /// the main executable of this Mac's architecture. Its Info.plist
        /// hash is inside the code directory, so the cdhash also fixes the
        /// version.
        var cdhash: String? = nil
        /// From the SAME validated code object: the Info.plist bound to the
        /// signature and the main executable it seals (never a separate
        /// read of the files, which may have changed meanwhile).
        var bundleId: String? = nil
        var version: String? = nil
        var mainExecutable: String? = nil
        /// The signing identifier (a disk image's, e.g.
        /// `GoogleChrome-158.0.8127.108-GGRO`, is recorded at install).
        var identifier: String? = nil
    }

    enum Depth {
        /// Detection: nested code and every architecture, NOT strict.
        case deep
        /// Install verification (§26.3): deep plus strict validation.
        case strict
    }

    static func flags(_ depth: Depth) -> SecCSFlags {
        var f: UInt32 = kSecCSCheckNestedCode | kSecCSCheckAllArchitectures
        if depth == .strict { f |= kSecCSStrictValidate }
        return SecCSFlags(rawValue: f)
    }

    /// Validates the code at `path` (an app bundle or a disk image) against
    /// `requirement`. Every failure, including one the Security framework
    /// cannot explain, is a failure.
    static func validate(_ path: String, requirement: String, depth: Depth) -> Outcome {
        var code: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        var status = SecStaticCodeCreateWithPath(url, [], &code)
        guard status == errSecSuccess, let code else { return failure(status, "cannot read the signature") }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return failure(status, "the compiled requirement does not parse") }
        var errors: Unmanaged<CFError>?
        status = SecStaticCodeCheckValidityWithErrors(code, flags(depth), req, &errors)
        guard status == errSecSuccess else {
            let detail = errors?.takeRetainedValue().localizedDescription
            return failure(status, detail ?? "signature check failed")
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess, let dict = info as? [String: Any],
              let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else {
            return failure(errSecCSInternalError, "no signing information")
        }
        let plist = dict[kSecCodeInfoPList as String] as? [String: Any]
        return Outcome(ok: true, status: status, message: "valid", cdhash: data.map { String(format: "%02x", $0) }.joined(),
                       bundleId: plist?["CFBundleIdentifier"] as? String,
                       version: plist?["CFBundleShortVersionString"] as? String,
                       mainExecutable: (dict[kSecCodeInfoMainExecutable as String] as? URL)?.path,
                       identifier: dict[kSecCodeInfoIdentifier as String] as? String)
    }

    static func uniqueHash(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let dict = info as? [String: Any], let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// The RUNNING process `pid` (held suspended right after exec): it must
    /// satisfy `requirement`, and its code must be exactly `cdhash`.
    /// Dynamic validation also fails when the file on disk no longer matches
    /// what is running, so the hash read afterwards is the running code's.
    /// This binds an admission to the code actually executed: an app
    /// replaced or updated after detection fails here (§26.4).
    static func validateRunning(pid: pid_t, requirement: String, cdhash: String) -> Outcome {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var status = SecCodeCopyGuestWithAttributes(nil, attrs, [], &code)
        guard status == errSecSuccess, let code else { return failure(status, "cannot read the running code") }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return failure(status, "the compiled requirement does not parse") }
        var errors: Unmanaged<CFError>?
        status = SecCodeCheckValidityWithErrors(code, [], req, &errors)
        guard status == errSecSuccess else {
            return failure(status, errors?.takeRetainedValue().localizedDescription ?? "the running code fails the requirement")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode, let running = uniqueHash(staticCode) else {
            return failure(errSecCSInternalError, "no code directory hash for the running code")
        }
        guard running == cdhash else {
            return Outcome(ok: false, status: errSecCSReqFailed,
                           message: "the running code (\(running.prefix(12))…) is not the verified one (\(cdhash.prefix(12))…)", cdhash: running)
        }
        return Outcome(ok: true, status: errSecSuccess, message: "valid", cdhash: running)
    }

    // MARK: bytecode an app's own Python wrote into its bundle (plan §32.13)

    /// LibreOffice's embedded Python rewrites the bytecode it ships (its
    /// headers name other source times) and adds bytecode for extensions
    /// whenever the app is used with a writable bundle, which breaks the
    /// resource seal of a genuine app. The only deviation tolerated: files
    /// named `<dir>/__pycache__/<name>.pyc`, added or altered. A missing
    /// sealed file, or any other added or altered file, still fails.
    static func isBytecode(_ relPath: String) -> Bool {
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[parts.count - 2] == "__pycache__", let last = parts.last,
              last.hasSuffix(".pyc"), last.count > 4, !parts.contains(".."), !parts.contains("") else { return false }
        return true
    }

    /// nil when a component's resource problems are bytecode only.
    /// `isPlainFile` says whether a component-relative path is a regular
    /// file reached without any symbolic link (Codex implementation review
    /// r1, P1: a link named like bytecode could stand for something else,
    /// and a changed source file must never be classified by a link's
    /// target).
    static func deviationProblem(added: [String], altered: [String], missing: [String],
                                 isPlainFile: (String) -> Bool = { _ in true }) -> String? {
        if let m = missing.first { return "a sealed file is missing: \(m)" }
        if let a = added.first(where: { !isBytecode($0) }) { return "a file was added: \(a)" }
        if let a = altered.first(where: { !isBytecode($0) }) { return "a sealed file was modified: \(a)" }
        if let a = (added + altered).first(where: { !isPlainFile($0) }) { return "a changed bytecode entry is not a plain file: \(a)" }
        if added.isEmpty && altered.isEmpty { return "the resource seal fails without a listed file" }
        return nil
    }

    /// `rel` (inside `base`) is a regular file and no part of the way to it
    /// is a symbolic link.
    static func plainFile(base: String, rel: String) -> Bool {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(""), !parts.contains(".."), !parts.contains(".") else { return false }
        var path = base
        for (i, part) in parts.enumerated() {
            path += "/" + part
            let kind = RuntimeFS.kind(path)
            if i == parts.count - 1 { return kind == .regular }
            if kind != .directory { return false }
        }
        return false
    }

    /// A path the Security framework reported, relative to `component`
    /// when it lies inside it. Only the component's own location is
    /// normalised (`/tmp` and `/private/tmp` both match); the reported
    /// path itself is never resolved, so a link inside the bundle keeps
    /// its own name. One outside the component stays absolute (never
    /// bytecode).
    static func relative(_ reported: String, to component: String) -> String {
        let std = URL(fileURLWithPath: component).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: component).resolvingSymlinksInPath().path
        var bases: [String] = []
        for b in [std, resolved] {
            bases.append(b)
            if b.hasPrefix("/private/") { bases.append(String(b.dropFirst("/private".count))) } else { bases.append("/private" + b) }
        }
        let p = URL(fileURLWithPath: reported).standardizedFileURL.path
        for b in bases where p.hasPrefix(b + "/") { return String(p.dropFirst(b.count + 1)) }
        return p
    }

    /// The app's code (main executable and every nested code object) must
    /// validate against `requirement` without resources; then every bundle
    /// inside it is checked on its own and may deviate from its resource
    /// seal only by bytecode. Returns the code-only outcome plus the number
    /// of tolerated files, or a failure naming the first real deviation.
    static func validateToleratingBytecode(_ path: String, requirement: String) -> (Outcome, tolerated: Int) {
        var codeOnly = Outcome(ok: false, status: errSecCSInternalError, message: "")
        do {
            var code: SecStaticCode?
            var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
            guard status == errSecSuccess, let code else { return (failure(status, "cannot read the signature"), 0) }
            var req: SecRequirement?
            status = SecRequirementCreateWithString(requirement as CFString, [], &req)
            guard status == errSecSuccess, let req else { return (failure(status, "the compiled requirement does not parse"), 0) }
            var errors: Unmanaged<CFError>?
            let f = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
            status = SecStaticCodeCheckValidityWithErrors(code, f, req, &errors)
            guard status == errSecSuccess else {
                return (failure(status, errors?.takeRetainedValue().localizedDescription ?? "the app's code does not validate"), 0)
            }
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess, let dict = info as? [String: Any],
                  let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else {
                return (failure(errSecCSInternalError, "no signing information"), 0)
            }
            let plist = dict[kSecCodeInfoPList as String] as? [String: Any]
            codeOnly = Outcome(ok: true, status: errSecSuccess, message: "valid apart from bytecode", cdhash: data.map { String(format: "%02x", $0) }.joined(),
                               bundleId: plist?["CFBundleIdentifier"] as? String, version: plist?["CFBundleShortVersionString"] as? String,
                               mainExecutable: (dict[kSecCodeInfoMainExecutable as String] as? URL)?.path,
                               identifier: dict[kSecCodeInfoIdentifier as String] as? String)
        }
        var tolerated = 0
        for component in [path] + nestedBundles(path) {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: component) as CFURL, [], &code) == errSecSuccess, let code else {
                return (failure(errSecCSInternalError, "cannot read \(component)"), 0)
            }
            var errors: Unmanaged<CFError>?
            let status = SecStaticCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil, &errors)
            if status == errSecSuccess { continue }
            let error = errors?.takeRetainedValue()
            guard status == errSecCSBadResource, let error else {
                return (failure(status, "\(component): \(error?.localizedDescription ?? "signature check failed")"), 0)
            }
            let user = (CFErrorCopyUserInfo(error) as? [String: Any]) ?? [:]
            func paths(_ key: CFString) -> [String] {
                ((user[key as String] as? [Any]) ?? []).map { v -> String in
                    relative(((v as? URL)?.path) ?? "\(v)", to: component)
                }
            }
            let added = paths(kSecCFErrorResourceAdded), altered = paths(kSecCFErrorResourceAltered), missing = paths(kSecCFErrorResourceMissing)
            if let why = deviationProblem(added: added, altered: altered, missing: missing,
                                          isPlainFile: { plainFile(base: component, rel: $0) }) {
                return (Outcome(ok: false, status: status, message: why), 0)
            }
            tolerated += added.count + altered.count
        }
        return (codeOnly, tolerated)
    }

    /// Every bundle (framework, app, app extension, plug-in, XPC service)
    /// below `path`, so each one's own resource seal is examined.
    static func nestedBundles(_ path: String) -> [String] {
        var out: [String] = []
        let exts: Set<String> = ["framework", "app", "appex", "bundle", "xpc", "plugin"]
        guard let e = FileManager.default.enumerator(atPath: path + "/Contents") else { return [] }
        while let rel = e.nextObject() as? String {
            let full = path + "/Contents/" + rel
            guard exts.contains((rel as NSString).pathExtension), RuntimeFS.kind(full) == .directory else { continue }
            out.append(full)
        }
        return out.sorted()
    }

    static func failure(_ status: OSStatus, _ what: String) -> Outcome {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return Outcome(ok: false, status: status == errSecSuccess ? errSecCSInternalError : status,
                       message: what == text ? text : "\(what) (\(text))")
    }
}

// MARK: - Gatekeeper execute assessment (plan §35.1, fresh-Mac gate F1)
//
// The `notarized` code requirement consults only the local ticket cache, and
// LibreOffice ships without a stapled ticket. A Gatekeeper execute
// assessment (the call `spctl --assess --type execute` makes, evaluated by
// syspolicyd, no UI) fetches the ticket online and caches it; the
// requirement is then checked again and stays the only proof. The functions
// are exported by Security.framework but absent from the SDK headers, so
// they are resolved at run time; a missing symbol means "no assessment".
enum MacGatekeeper {
    struct Assessment: Equatable {
        enum End: String { case answered, failed, unavailable, timedOut, cancelled }
        var end: End
        var verdict: Bool?
        var source: String?
        var override: String?
        var errorDomain: String?
        var errorCode: Int?
        var seconds: Double
        /// For the report's details.
        var details: [String: String] {
            var d = ["assessment": end.rawValue, "assessment_seconds": String(format: "%.1f", seconds)]
            if let verdict { d["assessment_verdict"] = verdict ? "accept" : "reject" }
            if let source { d["assessment_source"] = source }
            if let override { d["assessment_override"] = override }
            if let errorDomain { d["assessment_error"] = "\(errorDomain) \(errorCode ?? 0)" }
            return d
        }
        /// A source that names notarization ("Notarized Developer ID").
        var notarizedSource: Bool { source?.contains("Notarized") == true }
    }

    typealias CreateFn = @convention(c) (CFURL, UInt32, CFDictionary?, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?
    typealias ResultFn = @convention(c) (CFTypeRef, UInt32, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFDictionary>?

    final class Box: @unchecked Sendable { var value: Assessment? }

    /// One assessment of `path`, at most `timeout` seconds; `cancelled` is
    /// polled while waiting (the worker thread is then abandoned).
    static func assess(_ path: String, timeout: TimeInterval = 90, cancelled: @escaping () -> Bool,
                       worker: (@Sendable (String, Date) -> Assessment)? = nil) -> Assessment {
        let started = Date()
        if worker == nil, let fake = PackSeams.env("BRIGLIA_PACK_TEST_ASSESS") { return seam(fake, started: started, timeout: timeout, cancelled: cancelled) }
        // Fixture runs never reach syspolicyd unless a check asks for it.
        if worker == nil, PackSeams.env("BRIGLIA_PACK_TEST_MACAPPS") != nil { return seam("unavailable", started: started, timeout: timeout, cancelled: cancelled) }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let work = worker ?? { p, s in run(p, started: s) }
        Thread.detachNewThread {
            box.value = work(path, started)
            done.signal()
        }
        while true {
            if done.wait(timeout: .now() + 0.2) == .success { return box.value ?? Assessment(end: .failed, seconds: Date().timeIntervalSince(started)) }
            if cancelled() { return Assessment(end: .cancelled, seconds: Date().timeIntervalSince(started)) }
            if Date().timeIntervalSince(started) >= timeout { return Assessment(end: .timedOut, seconds: Date().timeIntervalSince(started)) }
        }
    }

    static func run(_ path: String, started: Date) -> Assessment {
        guard let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let c = dlsym(h, "SecAssessmentCreate"), let r = dlsym(h, "SecAssessmentCopyResult"),
              let opKey = dlsym(h, "kSecAssessmentContextKeyOperation"), let opExec = dlsym(h, "kSecAssessmentOperationTypeExecute") else {
            return Assessment(end: .unavailable, seconds: Date().timeIntervalSince(started))
        }
        let create = unsafeBitCast(c, to: CreateFn.self), copy = unsafeBitCast(r, to: ResultFn.self)
        let key = opKey.assumingMemoryBound(to: CFString.self).pointee, exec = opExec.assumingMemoryBound(to: CFString.self).pointee
        let ctx = [key: exec] as CFDictionary
        var err: Unmanaged<CFError>?
        guard let a = create(URL(fileURLWithPath: path) as CFURL, 0, ctx, &err) else {
            let e = err?.takeRetainedValue()
            return Assessment(end: .failed, errorDomain: e.map { CFErrorGetDomain($0) as String }, errorCode: e.map { CFErrorGetCode($0) },
                              seconds: Date().timeIntervalSince(started))
        }
        let assessment = a.takeRetainedValue()
        var err2: Unmanaged<CFError>?
        guard let res = copy(assessment, 0, &err2)?.takeRetainedValue() as? [String: Any] else {
            let e = err2?.takeRetainedValue()
            return Assessment(end: .failed, errorDomain: e.map { CFErrorGetDomain($0) as String }, errorCode: e.map { CFErrorGetCode($0) },
                              seconds: Date().timeIntervalSince(started))
        }
        let authority = res["assessment:authority"] as? [String: Any]
        return Assessment(end: .answered, verdict: (res["assessment:verdict"] as? NSNumber)?.boolValue,
                          source: authority?["assessment:authority:source"] as? String,
                          override: authority?["assessment:authority:override"].map { "\($0)" },
                          seconds: Date().timeIntervalSince(started))
    }

    /// Development builds: `accept`, `accept-developer-id`, `reject`,
    /// `unavailable`, `hang[:ms]` (fixtures are ad-hoc signed; no syspolicyd).
    static func seam(_ v: String, started: Date, timeout: TimeInterval, cancelled: () -> Bool) -> Assessment {
        switch v {
        case "accept": return Assessment(end: .answered, verdict: true, source: "Notarized Developer ID", seconds: 0)
        case "accept-developer-id": return Assessment(end: .answered, verdict: true, source: "Developer ID", seconds: 0)
        case "reject": return Assessment(end: .answered, verdict: false, source: "no usable signature", seconds: 0)
        case _ where v.hasPrefix("hang"):
            let limit = Double(v.split(separator: ":").last ?? "").map { $0 / 1000 } ?? timeout
            while Date().timeIntervalSince(started) < limit {
                if cancelled() { return Assessment(end: .cancelled, seconds: Date().timeIntervalSince(started)) }
                usleep(100_000)
            }
            return Assessment(end: .timedOut, seconds: Date().timeIntervalSince(started))
        default: return Assessment(end: .unavailable, seconds: 0)
        }
    }
}
#endif

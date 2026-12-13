import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M2: the python pack (plan §4.2, §6.5, §6.7, §9 item 3)
//
// A fake interpreter archive (`python/bin/python3.14` is a shell script that
// logs how pip and compileall were run and answers the self-test) and fake
// wheels, served over loopback: the real supervisor, downloader, recipe,
// launcher and `__pack-run` run against them. No network, no real Python.

extension PacksHarness {
    /// The fake interpreter. pip mode checks every lock hash against the
    /// staged wheels like `--require-hashes` would, and records its argv,
    /// environment, lock and wheel folder inside the payload.
    static let fakePython = """
    #!/bin/sh
    here=$(cd "$(dirname "$0")/.." && pwd)
    case "$1 $2 $3" in
      "-I -m pip")
        shift 3
        if [ "$1" = "install" ]; then
          printf '%s\\n' "$@" > "$here/pip-argv.txt"
          env | grep -E '^(PIP_|PYTHONNOUSERSITE=|HOME=)' | sort > "$here/pip-env.txt"
          lock=""; links=""; prev=""
          for a in "$@"; do
            [ "$prev" = "-r" ] && lock="$a"
            [ "$prev" = "--find-links" ] && links="$a"
            prev="$a"
          done
          cp "$lock" "$here/pip-lock.txt"
          ls "$links" > "$here/pip-wheels.txt"
          if grep -q '^fail-me==' "$lock"; then echo "ERROR: fail_me-1.0-py3-none-any.whl is not a supported wheel on this platform." >&2; exit 1; fi
          while read -r line; do
            case "$line" in "#"*|"") continue;; esac
            h=${line##*sha256:}
            found=0
            for w in "$links"/*.whl; do
              s=$( (sha256sum "$w" 2>/dev/null || shasum -a 256 "$w") | cut -d' ' -f1)
              [ "$s" = "$h" ] && found=1
            done
            [ $found = 1 ] || { echo "ERROR: THESE PACKAGES DO NOT MATCH THE HASHES" >&2; exit 1; }
          done < "$lock"
          mkdir -p "$here/lib/python3.14/site-packages"
          for w in "$links"/*.whl; do : > "$here/lib/python3.14/site-packages/$(basename "$w").installed"; done
          exit 0
        fi
        echo "No broken requirements found."
        exit 0 ;;
      "-m pip check")
        # The base of a venv run: dep-2 marks a pack generation whose `dep` breaks `app` (M2b round 3).
        base=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
        # zcheckerr: pip check exits 1 but names no problem (M2b round 13; exit 1 since round 16).
        ls -d "$here"/lib/python3.14/site-packages/zcheckerr-*.dist-info >/dev/null 2>&1 && { echo "cannot run" >&2; exit 1; }
        # zcheckkill: a check killed after reporting one problem (M2b round 14).
        ls -d "$here"/lib/python3.14/site-packages/zcheckkill-*.dist-info >/dev/null 2>&1 && { echo "oldapp 1.0 requires gone-dep, which is not installed."; kill -9 $$; }
        if [ -e "$base/dep-2" ] && ls -d "$here"/lib/python3.14/site-packages/app-*.dist-info >/dev/null 2>&1; then
          echo "app 1.0 has requirement dep<2, but you have dep 2.0."; exit 1
        fi
        echo "No broken requirements found."
        exit 0 ;;
      "-m pip uninstall")
        shift 3
        # Like pip: without --isolated, PIP_REQUIREMENT adds the names of that file (M2b round 16b).
        iso=""; for a in "$@"; do [ "$a" = "--isolated" ] && iso=1; done
        if [ -z "$iso" ] && [ -n "${PIP_REQUIREMENT-}" ]; then
          for q in $(grep -v '^#' "$PIP_REQUIREMENT" | sed 's/[=<>].*//; s/^editable://'); do rm -rf "$here/lib/python3.14/site-packages/$q"-*.dist-info; done
        fi
        # Like pip 26.3: --isolated still reads PIP_CONFIG_FILE (else the user's pip.conf); a `requirement = FILE` there adds its names.
        conf="${PIP_CONFIG_FILE-}"; [ -z "$conf" ] && conf="$HOME/.config/pip/pip.conf"     # pip's user file when unset
        if [ "$conf" != "/dev/null" ] && [ -f "$conf" ]; then
          cf=$(sed -n 's/^requirement *= *//p' "$conf" | head -n 1)
          if [ -n "$cf" ] && [ -f "$cf" ]; then
            for q in $(grep -v '^#' "$cf" | sed 's/[=<>].*//; s/^editable://'); do rm -rf "$here/lib/python3.14/site-packages/$q"-*.dist-info; done
          fi
        fi
        for a in "$@"; do case "$a" in -*) ;; *) rm -rf "$here/lib/python3.14/site-packages/$a"-*.dist-info
          # zlockun leaves the packages unlistable after its removal (M2b round 13).
          [ "$a" = "zlockun" ] && chmod 311 "$here/lib/python3.14/site-packages";; esac; done
        echo "pip-uninstalled $*"
        exit 0 ;;
      "-m pip install")
        shift 3
        sp="$here/lib/python3.14/site-packages"
        printf '%s\n' "$@" > "$here/last-pip-args.txt"
        reqs=""; prev=""
        for a in "$@"; do
          if [ "$prev" = "-r" ]; then reqs="$reqs $(grep -v '^#' "$a" | tr '\n' ' ')"
          elif [ "$prev" != "--progress-bar" ]; then case "$a" in -*) ;; *) reqs="$reqs $a";; esac; fi
          prev="$a"
        done
        # Like pip: PIP_REQUIREMENT adds the requirements of that file (M2b round 14).
        [ -n "${PIP_REQUIREMENT-}" ] && reqs="$reqs $(grep -v '^#' "$PIP_REQUIREMENT" | tr '\n' ' ')"
        echo "pip-ran prefix=$here timeout=${PIP_DEFAULT_TIMEOUT-} check=${PIP_DISABLE_PIP_VERSION_CHECK-}"
        # TV99: a recorded Git source. Even a broken PATH must never
        # let this fixture invoke anything outside its private root.
        case "$reqs" in *git+file:///fixture/repo@abc123*)
          case "$(command -v git)" in "$XDG_DATA_HOME"/*) ;; *) exit 98;; esac
          git --version
          rc=$?
          echo "$rc" >> "$XDG_DATA_HOME/git-lookup"
          [ "$rc" -eq 0 ] || exit "$rc" ;;
        esac
        for r in $reqs; do case "$r" in nowheel*|*==0.0) echo "ERROR: No matching distribution found for $r" >&2; exit 1;; esac; done
        at=""; last=""
        for r in $reqs; do
          # editable:NAME installs NAME 1.0 as an editable copy (M2b round 16).
          case "$r" in editable:*)
            en=${r#editable:}; rm -rf "$sp/$en"-*.dist-info; mkdir -p "$sp/$en-1.0.dist-info"
            printf 'Metadata-Version: 2.1\nName: %s\nVersion: 1.0\n\n' "$en" > "$sp/$en-1.0.dist-info/METADATA"
            printf '{"url":"file:///w/%s","dir_info":{"editable":true}}' "$en" > "$sp/$en-1.0.dist-info/direct_url.json"
            echo pip > "$sp/$en-1.0.dist-info/INSTALLER"
            printf '%s-1.0.dist-info/INSTALLER,,\n' "$en" > "$sp/$en-1.0.dist-info/RECORD"
            continue;;
          esac
          # `name @ url` (M2b round 8): the url goes into the project's direct_url.json.
          if [ "$r" = "@" ]; then at=1; continue; fi
          if [ -n "$at" ]; then
            at=""; base=${r%%#*}; frag=""; [ "$base" != "$r" ] && frag=${r#*#}
            dv="$sp/$last-1.0.dist-info"
            # A url naming "-v2" builds version 2.0 (a local project that moved on, M2b round 12).
            case "$base" in *-v2*) mv "$dv" "$sp/$last-2.0.dist-info"; dv="$sp/$last-2.0.dist-info"; printf 'Metadata-Version: 2.1\nName: %s\nVersion: 2.0\n\n' "$last" > "$dv/METADATA"; printf '%s-2.0.dist-info/INSTALLER,,\n' "$last" > "$dv/RECORD";; esac
            if [ "$r" = "git+file:///fixture/repo@abc123" ]; then
              echo '{"url":"file:///fixture/repo","vcs_info":{"vcs":"git","commit_id":"abc123"}}' > "$sp/$last-1.0.dist-info/direct_url.json"
            elif [ -n "$frag" ]; then
              alg=${frag%%=*}; hex=${frag#*=}
              case "$base" in *otherbuild*) hex=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb;; esac
              printf '{"url":"%s","archive_info":{"hashes":{"%s":"%s"}}}' "$base" "$alg" "$hex" > "$dv/direct_url.json"
            else
              printf '{"url":"%s"}' "$base" > "$dv/direct_url.json"
            fi
            # A url naming "-v2fail" installs 2.0 and then fails (an interrupted retry, M2b round 13).
            case "$base" in *-v2fail*) exit 1;; esac
            continue
          fi
          n=${r%%==*}; v=${r#*==}; [ "$v" = "$r" ] && v=1.0; last=$n
          # zbumper's install replaces foo (a dependency moving on, M2b R5).
          [ "$n" = "zbumper" ] && rm -rf "$sp"/foo-*.dist-info && mkdir -p "$sp/foo-9.9.dist-info" && printf 'Name: foo\nVersion: 9.9\n\n' > "$sp/foo-9.9.dist-info/METADATA" && echo pip > "$sp/foo-9.9.dist-info/INSTALLER" && printf 'foo-9.9.dist-info/INSTALLER,,\n' > "$sp/foo-9.9.dist-info/RECORD"
          rm -rf "$sp/$n"-*.dist-info          # like pip: the installed version goes first
          mkdir -p "$sp/$n-$v.dist-info"
          printf 'Metadata-Version: 2.1\nName: %s\nVersion: %s\n\n' "$n" "$v" > "$sp/$n-$v.dist-info/METADATA"
          echo pip > "$sp/$n-$v.dist-info/INSTALLER"
          printf '%s-%s.dist-info/INSTALLER,,\n' "$n" "$v" > "$sp/$n-$v.dist-info/RECORD"
          # zlocksp leaves the new environment's packages unlistable (M2b round 12).
          [ "$n" = "zlocksp" ] && chmod 311 "$sp"
        done
        exit 0 ;;
      "-I -m compileall")
        [ -f "$here/compile-fails" ] && { echo "compile error" >&2; exit 1; }
        mkdir -p "$here/lib/python3.14/__pycache__"
        : > "$here/lib/python3.14/__pycache__/os.cpython-314.pyc"
        exit 0 ;;
      "-I -S -c")
        # The package listing (M2b round 12): what importlib.metadata reports, for the fixtures.
        env="$5"; out="$6"; lib="$env/lib"; sp=""; n=0
        if [ -e "$lib" ]; then
          ls "$lib" > /dev/null || exit 3
          for d in "$lib"/python3.*; do
            [ -e "$d" ] || continue
            [ -x "$d" ] || { echo "PermissionError: $d" >&2; exit 3; }
            if [ -d "$d/site-packages" ]; then sp="$d/site-packages"; n=$((n+1)); fi
          done
        fi
        [ $n -ne 1 ] && { echo "expected one site-packages, found $n" >&2; exit 4; }
        {
          printf '{"dists": ['
          first=1
          if [ -n "$sp" ]; then
            ls "$sp" > /dev/null || exit 3
            for di in "$sp"/*.dist-info; do
              [ -e "$di" ] || continue
              [ -d "$di" ] || { echo "not a project folder: $di" >&2; exit 5; }
              [ -e "$di/RECORD" ] || { echo "an incomplete installation (no RECORD) at $di" >&2; exit 7; }
              { [ -e "$di/INSTALLER" ] && grep -q "^$(basename "$di")/INSTALLER," "$di/RECORD"; } || { echo "an incomplete installation (not finished by its installer) at $di" >&2; exit 7; }
              if [ -e "$di/METADATA" ] && [ ! -r "$di/METADATA" ]; then echo "PermissionError: $di/METADATA" >&2; exit 3; fi
              name=$(sed -n '/^$/q; s/^Name: //p' "$di/METADATA" 2>/dev/null | head -n 1)
              ver=$(sed -n '/^$/q; s/^Version: //p' "$di/METADATA" 2>/dev/null | head -n 1)
              if [ -z "$name" ] || [ -z "$ver" ]; then echo "no name or version in the metadata of $di" >&2; exit 6; fi
              du=null
              if [ -e "$di/direct_url.json" ]; then du=$(cat "$di/direct_url.json") || exit 3; fi
              [ $first = 1 ] || printf ', '
              first=0
              printf '{"name": "%s", "version": "%s", "path": "%s", "direct_url": %s}' "$name" "$ver" "$di" "$du"
            done
          fi
          printf '], "site_packages": "%s"}' "$sp"
        } > "$out" || exit 3
        exit 0 ;;
      "-I -c"*)
        echo "briglia-python 3.14.10"; echo briglia-stdlib-ok; echo briglia-probe-ok
        exit 0 ;;
    esac
    echo "fakepy $*"
    echo "prefix=$here"
    echo "PYTHONNOUSERSITE=${PYTHONNOUSERSITE-}"
    echo "MPLBACKEND=${MPLBACKEND-}"
    echo "SSL_CERT_FILE=${SSL_CERT_FILE-}"
    if [ "$1" = "-m" ] && [ "$2" = "venv" ]; then
      for a in "$@"; do [ "$a" = "--bogus" ] && { echo "venv: unrecognized arguments: --bogus" >&2; exit 2; }; done
      [ -n "${FAKEPY_VENV_LOG-}" ] && echo "venv $*" >> "$FAKEPY_VENV_LOG"
      for d in "$@"; do :; done
      for a in "$@"; do [ "$a" = "--clear" ] && rm -rf "$d"; done
      # Like CPython: pyvenv.cfg is rewritten, an existing interpreter link is kept.
      # Run from a venv (the user's environment, M2b), home is the BASE
      # interpreter's folder, as sys._base_executable gives CPython.
      base=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
      mkdir -p "$d/bin" "$d/lib/python3.14/site-packages" && printf 'home = %s\n' "$base/bin" > "$d/pyvenv.cfg"
      for a in "$@"; do [ "$a" = "--system-site-packages" ] && echo "include-system-site-packages = true" >> "$d/pyvenv.cfg"; done
      [ -e "$d/bin/python" ] || [ -L "$d/bin/python" ] || ln -s "$base/bin/python3.14" "$d/bin/python"
    fi
    exit 0

    """

    struct PyFixture { var pin: PackPin; var wheels: [String: Data]; var interp: Data }

    /// A python pin: the fake interpreter archive plus `wheels` (name →
    /// body), with a lock binding them. `lockEdit` changes the compiled lock
    /// text after its hash was taken (a tampered lock); `extraLock` adds lock
    /// lines (a lock that names a wheel the pin does not carry).
    func pythonPin(server: PacksHTTPServer, wheels: [String: Data]? = nil, extraInterp: [PacksTar.Member] = [],
                   lockEdit: ((String) -> String)? = nil, extraLock: [String] = [], wheelNameOverride: String? = nil) throws -> PyFixture {
        let ws = wheels ?? ["alpha-1.0-py3-none-any.whl": Data("alpha wheel".utf8), "beta_pkg-2.0-py3-none-any.whl": Data("beta wheel".utf8)]
        let tgz = try PacksTar.tgz([.dir("python"), .dir("python/bin"), .dir("python/lib"), .dir("python/lib/python3.14"),
                                    .dir("python/lib/python3.14/site-packages"),
                                    .file("python/bin/python3.14", Self.fakePython, mode: 0o755),
                                    .file("python/lib/python3.14/os.py", "# os\n")] + extraInterp)
        var arts = [PacksServed(path: "/cpython.tar.gz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "python/", to: "python")])]
        var rows: [String] = []
        for name in ws.keys.sorted() {
            arts.append(PacksServed(path: "/" + (wheelNameOverride ?? name), data: ws[name]!, kind: "wheel", extract: []))
            let id = PackPythonRecipe.wheelIdentity(name)!
            rows.append("\(id.name)==\(id.version) --hash=sha256:\(RuntimeFS.sha256(ws[name]!))")
        }
        var pin = servedPin(PythonPack.id, arts, server: server, installed: 1 << 20, peak: 16 << 20)
        pin.version = "3.14.10"
        pin.selfTest = PackSelfTestSpec(timeoutSeconds: 30, steps: [
            .init(argv: ["python/bin/python3.14", "-I", "-c", "import sys"], stdoutContains: ["briglia-python 3.14.10"]),
            .init(argv: ["python/bin/python3.14", "-I", "-m", "pip", "--isolated", "check"], stdoutContains: ["No broken requirements found."])])
        let text = (["# briglia-python-pack-lock v1", "# test lock"] + rows + extraLock).joined(separator: "\n") + "\n"
        let key = PacksFixture.platform.rawValue
        pin.platforms[key]?.lockText = lockEdit.map { $0(text) } ?? text
        pin.platforms[key]?.lockSha256 = RuntimeFS.sha256(Data(text.utf8))
        pin.platforms[key]?.commands = [PackCommand(name: PythonPack.command, member: "python/bin/python3.14",
                                                    env: ["PYTHONNOUSERSITE": "1", "MPLBACKEND": "Agg"],
                                                    envDefault: ["SSL_CERT_FILE": "{gen:python}/python/lib/python3.14/site-packages/certifi/cacert.pem"])]
        return PyFixture(pin: pin, wheels: ws, interp: tgz)
    }

    func genDir(_ id: String, _ r: PackInstallResult) -> URL? {
        guard let n = r.generation else { return nil }
        return PackStorePaths.genDir(ref(id), n)
    }

    func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    /// A verified venv of earlier releases in `<dataRoot>/runtime/python`,
    /// whose interpreter is a script printing `legacy-python <args>`.
    func makeLegacyVenv(dataRoot: URL) throws {
        let saved = RuntimePaths.dataRootOverride
        RuntimePaths.dataRootOverride = dataRoot
        defer { RuntimePaths.dataRootOverride = saved }
        let base = group.appendingPathComponent("legacy-base/python3")
        try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"legacy-python $*\"\n".utf8).write(to: base)
        chmod(base.path, 0o755)
        let dir = RuntimePaths.versions(.python).appendingPathComponent("t1", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("env/bin"), withIntermediateDirectories: true)
        let cfg = dir.appendingPathComponent("env/pyvenv.cfg")
        try Data("home = \(base.deletingLastPathComponent().path)\n".utf8).write(to: cfg)
        let py = dir.appendingPathComponent("env/bin/python")
        try FileManager.default.createSymbolicLink(atPath: py.path, withDestinationPath: base.path)
        let resolved = base.resolvingSymlinksInPath().path
        let id = PythonRuntime.fileIdentity(resolved) ?? ""
        let rec = RuntimeRecord(triple: "test", version: "lock1", archiveSHA256: "x", binarySHA256: RuntimeFS.sha256(file: cfg) ?? "",
                                directory: "v/t1", installedAt: Date(),
                                extra: ["pythonLink": base.path, "base": base.path, "baseResolved": resolved, "interpreterResolved": resolved,
                                        "baseIdentity": id, "interpreterIdentity": id])
        try RuntimeFS.writeJSON(RuntimeReceipt(records: [rec], verified: "v/t1"), RuntimePaths.receipt(.python))
        try FileManager.default.createSymbolicLink(atPath: RuntimePaths.current(.python).path, withDestinationPath: "v/t1")
    }

    func withDataRoot<T>(_ root: URL, _ body: () throws -> T) rethrows -> T {
        let saved = RuntimePaths.dataRootOverride
        RuntimePaths.dataRootOverride = root
        defer { RuntimePaths.dataRootOverride = saved }
        return try body()
    }

    func runM2() {
        runM2Units()
        runM2Install()
        runM2Failures()
        runM2Launcher()
        runM2Legacy()
        runM2Setup()
        runM2b()
    }

    // MARK: pure parts

    func runM2Units() {
        run("m2 python units") {
            let cases: [([String], [String]?)] = [
                (["-m", "venv", "x"], ["x"]), (["-mvenv", "x"], ["x"]), (["-I", "-m", "venv", "--clear", "a", "b"], ["a", "b"]),
                (["-X", "dev", "-m", "venv", "x"], ["x"]), (["-Xdev", "-W", "ignore", "-m", "venv", "--prompt", "p", "x"], ["x"]),
                (["-c", "import venv"], nil), (["script.py", "-m", "venv", "x"], nil), (["-m", "pip", "install", "x"], nil),
                (["-c", "pass", "-m", "venv", "x"], nil), (["-cpass", "-m", "venv", "x"], nil),
                (["-Im", "venv", "y"], ["y"]), (["-m", "venv", "--prompt=p", "--without-pip", "z"], ["z"]), ([], nil), (["-m"], nil),
            ]
            let bad = cases.filter { PythonPack.venvTargets($0.0) != $0.1 }.map { "\($0.0) → \(String(describing: PythonPack.venvTargets($0.0)))" }
            check("TP1", "venv: `-m venv` is recognised through interpreter options and attached forms; anything else is not", bad.isEmpty, "\(bad)")
            check("TP2", "wheel names: plain wheel file names only",
                  PackPythonRecipe.isPlainWheelName("pandas-3.1.2-cp314-cp314-macosx_11_0_arm64.whl")
                  && PackPythonRecipe.isPlainWheelName("a-1-2-py3-none-any.whl")
                  && !PackPythonRecipe.isPlainWheelName("../x-1-py3-none-any.whl") && !PackPythonRecipe.isPlainWheelName("x.whl")
                  && !PackPythonRecipe.isPlainWheelName(".a-1-py3-none-any.whl") && !PackPythonRecipe.isPlainWheelName("a-1-py3-none-any.zip"))
            let lock = "# briglia-python-pack-lock v1\n# c\nfoo_bar==1.0 --hash=sha256:\(String(repeating: "a", count: 64))\n"
            check("TP3", "lock: rows parse with normalised names; a missing magic, a malformed hash or a duplicate name is refused",
                  PackPythonRecipe.parseLock(lock) == [.init(name: "foo-bar", version: "1.0", sha256: String(repeating: "a", count: 64))]
                  && PackPythonRecipe.parseLock(String(lock.dropFirst(2))) == nil
                  && PackPythonRecipe.parseLock(lock.replacingOccurrences(of: "aaaa", with: "zzzz")) == nil
                  && PackPythonRecipe.parseLock(lock + "Foo.Bar==2 --hash=sha256:\(String(repeating: "b", count: 64))\n") == nil)
            // The compiled python pin on every platform: lock bound to the wheels, the wrapper's environment.
            var bad2: [String] = []
            for p in PackPlatform.allCases {
                guard let pp = PackPinTable.generated.table.pin(PythonPack.id)?.platform(p) else { bad2.append("\(p.rawValue) missing"); continue }
                if let why = PackPythonRecipe.lockProblem(pp) { bad2.append("\(p.rawValue): \(why)") }
                guard let c = pp.commands.first(where: { $0.name == PythonPack.command }) else { bad2.append("\(p.rawValue) no command"); continue }
                if c.member != PackPythonRecipe.interpreter || c.env["PYTHONNOUSERSITE"] != "1" || c.env["MPLBACKEND"] != "Agg"
                    || c.envDefault["SSL_CERT_FILE"]?.hasPrefix("{gen:python}/") != true { bad2.append("\(p.rawValue) command \(c)") }
                if pp.artifacts.first?.kind != "tar.gz" || pp.artifacts.dropFirst().contains(where: { $0.kind != "wheel" }) { bad2.append("\(p.rawValue) artifacts") }
            }
            check("TP4", "compiled pins: the python pin's lock matches its hash and its wheels on every platform; the wrapper sets PYTHONNOUSERSITE, MPLBACKEND and a default SSL_CERT_FILE",
                  bad2.isEmpty, "\(bad2)")
            var a = PackPinTable(pins: [PacksFixture.pin("x", "1")], platform: PacksFixture.platform)
            let d1 = a.digest
            a.pins[0].platforms[PacksFixture.platform.rawValue]?.commands = [PackCommand(name: "x", member: "bin/x")]
            let d2 = a.digest
            a.pins[0].platforms[PacksFixture.platform.rawValue]?.commands = [PackCommand(name: "x", member: "bin/x", envDefault: ["A": "1"])]
            check("TP5", "the table digest covers a command's only-when-unset environment", d1 != d2 && a.digest != d2)
        }
    }

    // MARK: the install recipe

    func runM2Install() {
        run("m2 python install") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP10", "install: the interpreter archive and every wheel are fetched and verified, pip runs, the generation is published",
                      r.outcome == .installed, outcome(r))
                guard let g = genDir(PythonPack.id, r) else { return }
                let py = g.appendingPathComponent("python")
                let argv = read(py.appendingPathComponent("pip-argv.txt")).split(separator: "\n").map(String.init)
                let flags = ["install", "--isolated", "--no-cache-dir", "--no-index", "--require-hashes", "--no-deps", "--only-binary=:all:"]
                let links = argv.firstIndex(of: "--find-links").map { argv[$0 + 1] } ?? ""
                let lockArg = argv.firstIndex(of: "-r").map { argv[$0 + 1] } ?? ""
                check("TP11", "install: pip runs offline with --no-index --find-links <scratch>/wheels --require-hashes --no-deps --only-binary=:all: --isolated -r <scratch lock>",
                      flags.allSatisfy(argv.contains) && links.hasSuffix("/wheels") && lockArg.hasSuffix("/requirements.lock")
                      && links.contains("/tmp/") && lockArg.contains("/tmp/"), "\(argv)")
                let env = read(py.appendingPathComponent("pip-env.txt"))
                check("TP12", "install: pip's environment is isolated (PIP_CONFIG_FILE=/dev/null, PIP_NO_INPUT=1, PYTHONNOUSERSITE=1)",
                      env.contains("PIP_CONFIG_FILE=/dev/null") && env.contains("PIP_NO_INPUT=1") && env.contains("PYTHONNOUSERSITE=1"), env)
                let pp = fx.pin.platform(PacksFixture.platform)!
                check("TP13", "install: pip got exactly the compiled lock, and exactly the pinned wheels under their own names",
                      read(py.appendingPathComponent("pip-lock.txt")) == pp.lockText!
                      && read(py.appendingPathComponent("pip-wheels.txt")).split(separator: "\n").map(String.init) == fx.wheels.keys.sorted())
                let em = read(py.appendingPathComponent("lib/python3.14/EXTERNALLY-MANAGED"))
                check("TP14", "install: the pack carries an EXTERNALLY-MANAGED marker that points pip users to Briglia's pip (their environment, M2b)",
                      em.hasPrefix("[externally-managed]\nError=") && em.contains("pip install <package>") && !em.contains("-m venv"))
                let marker = PackStore.marker(PackGenRef(pin: ref(PythonPack.id), generation: r.generation!))
                let names = Set(marker?.members.map(\.path) ?? [])
                check("TP15", "install: members are recorded at install, including pip's and the byte-code files, and the payload is read-only",
                      names.contains("python/lib/python3.14/site-packages/alpha-1.0-py3-none-any.whl.installed")
                      && names.contains("python/lib/python3.14/__pycache__/os.cpython-314.pyc")
                      && names.contains("python/lib/python3.14/EXTERNALLY-MANAGED")
                      && !PacksFixture.hasWriteBit(g), "\(names.count) members")
                check("TP16", "install: nothing of the attempt is left (scratch with the wheels, reservation, record)",
                      attemptLeftovers(PythonPack.id).isEmpty, "\(attemptLeftovers(PythonPack.id))")
                let fix = PackInstaller.install(PythonPack.id, table: table, repair: true, binary: selfPath, environment: try installEnv())
                check("TP17", "fix: the recorded members verify (a clean pack is not rebuilt)", fix.outcome == .alreadyComplete, outcome(fix))
                // Readiness checks the launcher's files only (the recorded list
                // is checked with hashes by `fix`): a lost package file keeps the
                // pack ready, `fix` finds it and builds g2; a lost interpreter
                // makes it damaged at once.
                let lost = py.appendingPathComponent("lib/python3.14/site-packages/alpha-1.0-py3-none-any.whl.installed")
                chmod(lost.deletingLastPathComponent().path, 0o755)
                unlink(lost.path)
                let stillReady = PackStore.isReady(PythonPack.id, table: table).isReady
                let fix2 = PackInstaller.install(PythonPack.id, table: table, repair: true, binary: selfPath, environment: try installEnv())
                check("TP47", "readiness: the launcher's files only; `fix` finds a lost package file and installs a new generation",
                      stillReady && fix2.outcome == .installed && fix2.generation == 2, outcome(fix2))
                if let g2 = genDir(PythonPack.id, fix2) {
                    let interp = g2.appendingPathComponent("python/bin/python3.14")
                    chmod(interp.deletingLastPathComponent().path, 0o755)
                    unlink(interp.path)
                    if case .damaged = PackStore.isReady(PythonPack.id, table: table) {
                        check("TP48", "readiness: a missing interpreter is damaged at once", true)
                    } else { check("TP48", "readiness: a missing interpreter is damaged at once", false, "\(PackStore.isReady(PythonPack.id, table: table))") }
                }
            }
        }
        run("m2 python lock binding") {
            try withServer { s in
                // A tampered resource-bundle lock is never read for the pack.
                let tampered = group.appendingPathComponent("bundle.lock")
                try Data("# not the lock\nevil==6.6.6 --hash=sha256:\(String(repeating: "e", count: 64))\n".utf8).write(to: tampered)
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let r = try install(PythonPack.id, env: ["BRIGLIA_PYTHON_TEST_LOCK": tampered.path])
                let g = genDir(PythonPack.id, r)
                check("TP18", "lock: a tampered resource-bundle lock is ignored; pip gets the compiled one",
                      r.outcome == .installed && g.map { read($0.appendingPathComponent("python/pip-lock.txt")) } == fx.pin.platform(PacksFixture.platform)!.lockText,
                      outcome(r))
            }
        }
        run("m2 python lock checks") {
            try withServer { s in
                let fx = try pythonPin(server: s, lockEdit: { $0 + "# edited after hashing\n" })
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP19", "lock: a compiled lock that does not match its fingerprint refuses the install before any download",
                      r.outcome == .failed && r.report?.details["reason"]?.contains("fingerprint") == true && s.hits("/cpython.tar.gz") == 0, outcome(r))
            }
            try withServer { s in
                let fx = try pythonPin(server: s, extraLock: ["gamma==3.0 --hash=sha256:\(String(repeating: "c", count: 64))"])
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP20", "lock: a lock naming a wheel the pin does not carry refuses the install before any download",
                      r.outcome == .failed && r.report?.details["reason"]?.contains("disagree") == true && s.hits("/cpython.tar.gz") == 0, outcome(r))
            }
            try withServer { s in
                var fx = try pythonPin(server: s)
                let key = PacksFixture.platform.rawValue
                if let i = fx.pin.platforms[key]?.artifacts.firstIndex(where: { $0.kind == "wheel" }) {
                    fx.pin.platforms[key]?.artifacts[i].name = "../alpha-1.0-py3-none-any.whl"
                }
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP21", "wheels: a wheel whose name is not a plain file name is refused as such, before any download",
                      r.outcome == .failed && r.report?.details["reason"]?.contains("not a plain wheel file name") == true
                      && s.hits("/cpython.tar.gz") == 0, outcome(r))
            }
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let gate = group.appendingPathComponent("lock-gate").path
                let (p, out) = try startInstallChild(PythonPack.id, env: ["BRIGLIA_PACK_TEST_PAUSE": "python-lock-written:\(gate)"])
                let reached = waitFor(30) { FileManager.default.fileExists(atPath: gate + ".reached") }
                // Change the scratch copy while the supervisor is paused after writing it.
                var edited = false
                for name in PackFS.names(in: PackStorePaths.tmpDir) {
                    let f = PackStorePaths.tmpDir.appendingPathComponent(name).appendingPathComponent("requirements.lock")
                    if let h = FileHandle(forWritingAtPath: f.path) { h.seekToEndOfFile(); h.write(Data("evil==1 --hash=sha256:\(String(repeating: "d", count: 64))\n".utf8)); try? h.close(); edited = true }
                }
                FileManager.default.createFile(atPath: gate, contents: Data())
                let res = childResult(p, out)
                check("TP22", "lock: the scratch copy is re-hashed after it is written; a changed copy never reaches pip",
                      reached && edited && res.contains("failed store_error") && !res.contains("installed")
                      && PackStore.highestSelectable(ref(PythonPack.id)) == nil, "\(reached) \(edited) \(res)")
            }
        }
    }

    // MARK: failures

    func runM2Failures() {
        run("m2 python failures") {
            try withServer { s in
                let fx = try pythonPin(server: s, wheels: ["fail_me-1.0-py3-none-any.whl": Data("nope".utf8)])
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP30", "pip refusing a wheel for this system is package_install_failed with a plain user action; nothing is published",
                      r.outcome == .failed && r.report?.cause == .package_install_failed && r.report?.userAction?.contains("older") == true
                      && PackStore.highestSelectable(ref(PythonPack.id)) == nil && attemptLeftovers(PythonPack.id).isEmpty, outcome(r))
            }
            try withServer { s in
                let fx = try pythonPin(server: s, extraInterp: [.file("python/compile-fails", "x")])
                use([fx.pin])
                let r = try install(PythonPack.id)
                check("TP31", "a failing byte-code step fails the install; nothing is published",
                      r.outcome == .failed && r.report?.cause == .package_install_failed && r.report?.details["step"] == "compileall"
                      && PackStore.highestSelectable(ref(PythonPack.id)) == nil, outcome(r))
            }
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                // The served wheel bytes differ from the pinned ones (both attempts).
                s.set("/alpha-1.0-py3-none-any.whl", .init(body: Data("tampered wheel".utf8)))
                let r = try install(PythonPack.id)
                check("TP32", "a wheel that does not match its fingerprint is refused by Briglia's downloader before pip sees it",
                      r.outcome == .failed && (r.report?.cause == .hash_mismatch_repeated || r.report?.cause == .hash_mismatch || r.report?.cause == .network_blocked)
                      && PackStore.highestSelectable(ref(PythonPack.id)) == nil, outcome(r))
            }
        }
    }

    // MARK: the wrapper

    func runM2Launcher() {
        runShort("m2 python launcher") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let r = try install(PythonPack.id)
                guard r.outcome == .installed, let g = genDir(PythonPack.id, r) else { setupFailed("m2-launcher", outcome(r)); return }
                let l = try launcher(PythonPack.id, PythonPack.command)
                let a = try runTool(l, ["-V"], env: ["SSL_CERT_FILE": ""])
                let cert = g.path + "/python/lib/python3.14/site-packages/certifi/cacert.pem"
                check("TP40", "wrapper: PYTHONNOUSERSITE=1, MPLBACKEND=Agg, and SSL_CERT_FILE defaults to the pack's certifi bundle when unset",
                      a.status == 0 && a.out.contains("fakepy -V") && a.out.contains("PYTHONNOUSERSITE=1") && a.out.contains("MPLBACKEND=Agg")
                      && a.out.contains("SSL_CERT_FILE=\(cert)"), a.out + a.err)
                let b = try runTool(l, ["-V"], env: ["SSL_CERT_FILE": "/etc/mine.pem", "MPLBACKEND": "TkAgg", "PYTHONNOUSERSITE": "0"])
                check("TP41", "wrapper: a caller's SSL_CERT_FILE is kept; MPLBACKEND and PYTHONNOUSERSITE are always the pack's",
                      b.out.contains("SSL_CERT_FILE=/etc/mine.pem") && b.out.contains("MPLBACKEND=Agg") && b.out.contains("PYTHONNOUSERSITE=1"), b.out)
                let venv = group.appendingPathComponent("work/v1").path
                let c = try runTool(l, ["-m", "venv", venv])
                let recs = PackStore.derivedRecords()
                check("TP42", "venv: `briglia-python -m venv DIR` records DIR with the generation it is based on",
                      c.status == 0 && recs.contains { $0.path == venv && $0.base == PackGenRef(pin: ref(PythonPack.id), generation: r.generation!) },
                      "\(recs) \(c.err)")
                let cls = PackStore.classify(table: PackPinTable(pins: [], platform: PacksFixture.platform))
                check("TP43", "venv: the recorded base is kept even when no Briglia selects it (never offered as old)",
                      cls.first { $0.pack == PythonPack.id }?.cls == .kept, "\(cls.map { "\($0.pack) \($0.cls)" })")
                // Round 1, R2: a failed `-m venv` for an existing venv keeps its real base protected.
                let fixTable = table
                let lost = g.appendingPathComponent("python/pip-argv.txt")
                chmod(lost.deletingLastPathComponent().path, 0o755); unlink(lost.path)
                let rebuilt = PackInstaller.install(PythonPack.id, table: fixTable, repair: true, binary: selfPath, environment: try installEnv())
                let g1 = PackGenRef(pin: ref(PythonPack.id), generation: r.generation!)
                // M2b: briglia-python runs the user's environment, which stays on
                // its base until a rebuild; these checks are about venvs made from
                // the repaired generation, so the environment starts afresh on it.
                PacksFixture.forceRemove(group.appendingPathComponent("briglia/runtime/python-user"))
                let bad = try runTool(l, ["-m", "venv", "--bogus", venv])
                let keptAfterBad = PackStore.classify(table: table).first { $0.info.generation == g1.generation && $0.pack == PythonPack.id }
                let rec = PackStore.derivedRecords().first { $0.path == venv }
                check("TP42b", "venv: a failed `-m venv` on an existing venv keeps its old base (its pyvenv.cfg) protected, the record keeping both bases",
                      rebuilt.outcome == .installed && bad.status != 0 && keptAfterBad?.cls == .kept && rec?.previous.contains(g1) == true,
                      "\(outcome(rebuilt)) \(bad.status) \(String(describing: keptAfterBad?.cls)) \(String(describing: rec))")
                let again = try runTool(l, ["-m", "venv", "--without-pip", venv])
                let keptAfterAgain = PackStore.classify(table: table).first { $0.info.generation == g1.generation && $0.pack == PythonPack.id }
                check("TP42d", "venv: a recreation without --clear (pyvenv.cfg on the new base, the interpreter link still on the old) keeps the old base",
                      again.status == 0 && keptAfterAgain?.cls == .kept, "\(again.status) \(String(describing: keptAfterAgain?.cls))")
                // Round 3: evidence that cannot be read (the bin folder not listable) keeps everything.
                let venvBin = venv + "/bin"
                chmod(venvBin, 0o111)
                let keptUnreadable = PackStore.classify(table: table).first { $0.info.generation == g1.generation && $0.pack == PythonPack.id }
                chmod(venvBin, 0o755)
                check("TP42e", "venv: an interpreter folder that cannot be listed is unknown evidence; the old base stays kept",
                      keptUnreadable?.cls == .kept, "\(String(describing: keptUnreadable?.cls))")
                let good = try runTool(l, ["-m", "venv", "--clear", venv])
                let afterGood = PackStore.classify(table: table).first { $0.info.generation == g1.generation && $0.pack == PythonPack.id }
                check("TP42c", "venv: once the venv really is on the new base (pyvenv.cfg), the old base is no longer kept for it",
                      good.status == 0 && afterGood?.cls == .old, "\(good.status) \(String(describing: afterGood?.cls)) \(afterGood?.reasons ?? [])")
                // A record is written before the venv exists: a failed or never-made venv leaves a record the classification ignores.
                let ghost = group.appendingPathComponent("work/ghost").path
                try PackStore.recordDerivedEnvironment(path: ghost, base: PackGenRef(pin: ref(PythonPack.id), generation: r.generation!))
                check("TP44", "venv: a record whose folder never appeared protects nothing", !PackStore.derivedRecords().contains { $0.path == ghost })
                // python3 on a Mac without the developer tools is the pack itself.
                let ctx = launcherContext(missingTools: true)
                let front = PackLaunchers.desiredFront(ctx)
                let none = PackLaunchers.desiredFront(launcherContext(missingTools: false))
                // M2b: python3 is the pack's launcher (the user's environment) with or without the tools.
                let want = PackLaunchers.packLauncher(binary: selfPath, pack: PythonPack.id, command: "python3", profile: "default", pins: table.digest)
                check("TP45", "python3: the python pack's launcher (the user's environment) on a Mac with or without Apple's developer tools",
                      front["python3"] == want && none["python3"] == want)
                // The wrapper of earlier releases is replaced; a user's own file never is.
                let bin = group.appendingPathComponent("bin2", isDirectory: true)
                try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                try Data(PythonRuntime.wrapperScript(brigliaPath: "/opt/briglia").utf8).write(to: bin.appendingPathComponent(PythonPack.command))
                let text = PackLaunchers.packLauncher(binary: selfPath, pack: PythonPack.id, command: PythonPack.command, profile: "default", pins: table.digest)
                let w1 = PackLaunchers.write(text, name: PythonPack.command, in: bin)
                try Data("#!/bin/sh\necho mine\n".utf8).write(to: bin.appendingPathComponent("python3"))
                let w2 = PackLaunchers.write(text, name: "python3", in: bin)
                check("TP46", "launchers: the briglia-python wrapper of earlier releases is replaced by the pack launcher; a user's file is left alone",
                      w1 == .written && { if case .refused = w2 { return true }; return false }(), "\(w1) \(w2)")
            }
        }
    }

    // MARK: migration from the venv of earlier releases

    func runM2Legacy() {
        runShort("m2 python legacy bridge") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let child = group.appendingPathComponent("briglia", isDirectory: true)     // the child's default profile data root
                try makeLegacyVenv(dataRoot: child)
                let l = try launcher(PythonPack.id, PythonPack.command)
                let a = try runTool(l, ["hello"])
                let leases = withDataRoot(child) { PackFS.namesAnywhere(PythonRuntime.leaseDir) }
                check("TP50", "bridge: until the pack is complete, briglia-python runs the venv of earlier releases (with a lease)",
                      a.status == 0 && a.out.contains("legacy-python hello") && !leases.isEmpty, a.out + a.err)
                // Retirement needs a complete pack.
                check("TP51", "migration: nothing is retired while the pack is not ready",
                      withDataRoot(child) { PythonPack.retireLegacyIfPackReady(table) } == .packNotReady
                      && withDataRoot(child) { PythonPack.legacyRetiredAt() } == nil)
                let r = try install(PythonPack.id)
                let first = withDataRoot(child) { PythonPack.retireLegacyIfPackReady(table) }
                let markedByFirst = withDataRoot(child) { RuntimeFS.kind(PythonPack.setupLayerMarker.path) != .absent }
                let again = withDataRoot(child) { PythonPack.retireLegacyIfPackReady(table) }
                let at = withDataRoot(child) { PythonPack.legacyRetiredAt() }
                check("TP52", "migration: the complete pack retires the venv once (a timestamp in its receipt), deleting nothing",
                      r.outcome == .installed && first == .retired && again == .alreadyRetired && at != nil
                      && withDataRoot(child) { RuntimeFS.kind(RuntimePaths.versions(.python).path) == .directory }, "\(first) \(again)")
                check("TP52b", "migration: retirement records the setup intent, so removing the venv later never stops setup-layer convergence",
                      markedByFirst && withDataRoot(child) { RuntimeFS.kind(PythonPack.setupLayerMarker.path) != .absent })
                if case .refuse = withDataRoot(child, { PythonRuntime.execDecision() }) {
                    check("TP52c", "migration: the leased venv decision refuses a retired venv", true)
                } else { check("TP52c", "migration: the leased venv decision refuses a retired venv", false) }
                let wrap = try runTool(selfPath, ["__python-exec", "hello"])
                check("TP52d", "migration: the briglia-python wrapper of earlier releases (`__python-exec`) runs the pack once it is ready",
                      wrap.out.contains("fakepy hello") && !wrap.out.contains("legacy-python"), wrap.out + wrap.err)
                let b = try runTool(l, ["hello"])
                check("TP53", "bridge: after retirement briglia-python runs the pack, never the old venv",
                      b.out.contains("fakepy hello") && !b.out.contains("legacy-python"), b.out + b.err)
                // Status and removal (in this process, the same data root as the child's).
                withDataRoot(child) {
                    let st = PackStore.status(table: table)
                    let lines = PackStatusText.toolchainLines(table: table, pack: PythonPack.id)
                    check("TP54", "status: the retired venv is an old python version with its size, and removal is offered",
                          (st.extraOld[PythonPack.id] ?? 0) > 0 && st.removalOffers(table: table).contains { $0.pack == PythonPack.id }
                          && lines.contains { $0.contains("retired") && $0.contains("remove python --old") }, "\(lines)")
                }
                // A live lease refuses the removal.
                try withDataRoot(child) {
                    let me = PackProcessRef.current
                    try FileManager.default.createDirectory(at: PythonRuntime.leaseDir, withIntermediateDirectories: true)
                    try JSONEncoder().encode(PythonRuntime.Lease(pid: me.pid, startTime: me.start ?? 0, directory: "v/t1"))
                        .write(to: PythonRuntime.leaseDir.appendingPathComponent("\(me.pid)-\(me.start ?? 0).json"))
                }
                var lines: [String] = []
                let busy = withDataRoot(child) { PackToolchainCLI.remove(PythonPack.id, old: true, table: table, emit: { lines.append($0) }) }
                check("TP55", "remove --old: refused (busy_in_use) while a running briglia-python leases the old venv",
                      busy != 0 && lines.contains { $0.contains("busy_in_use") } && withDataRoot(child) { PythonPack.legacyPresent() }, "\(lines)")
                withDataRoot(child) { for n in PackFS.namesAnywhere(PythonRuntime.leaseDir) { unlink(PythonRuntime.leaseDir.appendingPathComponent(n).path) } }
                // Round 1, R3: a removal interrupted part-way resumes on the next explicit removal.
                let crashed = try runChild(["--op", "legacy-remove"], env: ["BRIGLIA_PACK_TEST_CRASH": "legacy-removal-part"])
                let afterCrash = withDataRoot(child) { (PythonPack.legacyPresent(), PythonPack.legacyRetiredAt() != nil,
                                                        PythonPack.legacyStatusLines(table).contains { $0.contains("retired") }) }
                check("TP55b", "remove --old: a removal killed part-way keeps the retired receipt (removal intent); status still lists it as old",
                      crashed.killed && afterCrash.0 && afterCrash.1 && afterCrash.2, "\(crashed.status) \(crashed.killed) \(afterCrash)")
                lines = []
                let ok = withDataRoot(child) { PackToolchainCLI.remove(PythonPack.id, old: true, table: table, emit: { lines.append($0) }) }
                let leftover = withDataRoot(child) { PackFS.namesAnywhere(RuntimePaths.dir(.python)) }
                check("TP56", "remove --old: deletes the retired venv (its lock file stays), keeps the selected pack",
                      ok == 0 && lines.contains { $0.contains("earlier releases") } && leftover == [RuntimePaths.componentLock(.python).lastPathComponent]
                      && PackStore.highestSelectable(ref(PythonPack.id)) != nil, "\(lines) \(leftover)")
            }
        }
        runShort("m2 python retire needs the marker") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let child = group.appendingPathComponent("briglia", isDirectory: true)
                try makeLegacyVenv(dataRoot: child)
                _ = try install(PythonPack.id)
                chmod(child.path, 0o555)
                let out = withDataRoot(child) { PythonPack.retireLegacyIfPackReady(table) }
                chmod(child.path, 0o755)
                let retired = withDataRoot(child) { PythonPack.legacyRetiredAt() }
                check("TP52e", "migration: when the setup-intent marker cannot be written durably, the venv is not retired",
                      { if case .failed = out { return true }; return false }() && retired == nil, "\(out)")
            }
        }
        runShort("m2 python legacy not retired") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let child = group.appendingPathComponent("briglia", isDirectory: true)
                try makeLegacyVenv(dataRoot: child)
                var lines: [String] = []
                _ = withDataRoot(child) { PackToolchainCLI.remove(PythonPack.id, old: true, table: table, emit: { lines.append($0) }) }
                check("TP57", "remove --old: a venv that still serves briglia-python (pack not complete) is left alone",
                      withDataRoot(child) { PythonPack.legacyPresent() && PythonPack.legacyBridgeAllowed() } && lines.contains { $0.contains("left") }, "\(lines)")
                // Retired by hand: the bridge is closed even though the pack is missing.
                try withDataRoot(child) {
                    var rcp = try RuntimeFS.readJSON(RuntimeReceipt.self, RuntimePaths.receipt(.python))!
                    rcp.retired = "2026-12-05T00:00:00Z"
                    try RuntimeFS.writeJSON(rcp, RuntimePaths.receipt(.python))
                }
                let l = try launcher(PythonPack.id, PythonPack.command)
                let a = try runTool(l, ["hello"])
                check("TP58", "bridge: a retired venv never serves again (the launcher reports instead)",
                      a.status != 0 && !a.out.contains("legacy-python"), a.out + a.err)
                check("TP58b", "bridge: a retired venv is no longer offered as the bridge (the decision the launcher and status share)",
                      withDataRoot(child) { !PythonPack.legacyBridgeAllowed() && PythonPack.legacyPresent() })
            }
        }
    }

    // MARK: setup and start-up

    func runM2Setup() {
        run("m2 python setup") {
            unsetenv("BRIGLIA_PACK_TEST_PINS")
            #if os(macOS)
            let noHomebrew = PythonRuntime.homebrewPythonFormulaNeededBlocking() == nil && !PythonRuntime.canInstallPythonInteractively()
            #else
            let noHomebrew = true          // Homebrew Python exists on macOS only
            #endif
            check("TP60", "setup: with the python pack, no Homebrew Python, no python3.X-venv package, no interactive host-Python install",
                  PythonPack.applies() && noHomebrew && PythonRuntime.venvPackageNeededBlocking() == nil)
            let status = ToolchainService.DesktopStatus(doctorRan: false, missing: [], libreOffice: true, mandatoryMissing: [])
            let jobs = QuickSetupEnvironment.defaultToolchainJobs(status)
            check("TP61", "setup: when no Python can run the tools check, the first tools job installs Briglia's Python (no Homebrew needed)",
                  jobs.first?.command.suffix(2) == ["python-env", "install"], "\(jobs.map(\.label))")
            let sem = DispatchSemaphore(value: 0)
            var auto: PythonRuntime.Status?
            Task { auto = await PythonRuntime.converge(trigger: .auto); sem.signal() }
            sem.wait()
            check("TP62", "start-up: the venv of earlier releases is never built or rebuilt where the python pack exists", auto == .notSetUp, "\(String(describing: auto))")
            // Background convergence: development builds only with the switch, and only for profiles that set tools up.
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let owner = try testOwner()
                let off = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: [:])
                let notWanted = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: ["BRIGLIA_RUNTIME_STARTUP_PACKS": "1"])
                PythonPack.markSetupLayerWanted()
                // Wanted but not enabled: a development build without the switch still requests nothing.
                let offWanted = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: [:])
                let started = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: ["BRIGLIA_RUNTIME_STARTUP_PACKS": "1"])
                let done = owner.waitForJob(PythonPack.id, timeout: 60)
                check("TP63", "start-up: setup-layer packs install in the background only when enabled and wanted",
                      off.isEmpty && notWanted.isEmpty && offWanted.isEmpty && started == [PythonPack.id] && done?.outcome == .installed,
                      "\(off) \(notWanted) \(offWanted) \(started) \(done.map(outcome) ?? "-")")
                let again = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: ["BRIGLIA_RUNTIME_STARTUP_PACKS": "1"])
                check("TP64", "start-up: a complete setup layer requests nothing", again.isEmpty, "\(again)")
            }
            try withServer { s in
                let fx = try pythonPin(server: s, wheels: ["fail_me-1.0-py3-none-any.whl": Data("x".utf8)])
                use([fx.pin])
                let owner = try testOwner()
                _ = owner.request(PythonPack.id, pins: table.digest, origin: .explicit)
                _ = owner.waitForJob(PythonPack.id, timeout: 60)
                let before = owner.jobsStarted
                let a = owner.request(PythonPack.id, pins: table.digest, origin: .background)
                check("TP65", "a background request after a failed attempt answers that failure and starts nothing (no hammering)",
                      a.state == .failed && owner.jobsStarted == before, "\(a.state) \(owner.jobsStarted) \(before)")
            }
        }
        run("m2 python setup launcher") {
            // Setup reports ready only with this binary's executable launcher (round 2).
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let t = table
                func setup() -> PythonRuntime.Status? {
                    let sem = DispatchSemaphore(value: 0)
                    let box = PacksStatusBox()
                    Task { box.value = await PythonPack.installForSetup(progress: { _ in }, table: t, install: { _, _ in 0 }); sem.signal() }
                    sem.wait()
                    return box.value
                }
                let bin = RuntimePaths.binDir.appendingPathComponent(PythonPack.command)
                let first = setup()
                check("TP66", "setup: ready only after this binary's briglia-python launcher is in place and executable",
                      { if case .ready = first { return true }; return false }() && access(bin.path, X_OK) == 0
                      && PythonPack.launcherProblem(PackLaunchers.liveContext(table: t)) == nil, "\(String(describing: first))")
                chmod(bin.path, 0o600)
                let second = setup()
                check("TP67", "setup: an identical launcher that lost its execute bit is rewritten executable",
                      { if case .ready = second { return true }; return false }() && access(bin.path, X_OK) == 0, "\(String(describing: second))")
                // A stale launcher (another binary) in a folder setup cannot write.
                let stale = PackLaunchers.packLauncher(binary: "/nonexistent/briglia", pack: PythonPack.id, command: PythonPack.command, profile: "default", pins: t.digest)
                try Data(stale.utf8).write(to: bin)
                chmod(bin.path, 0o700)
                chmod(RuntimePaths.binDir.path, 0o555)
                let third = setup()
                chmod(RuntimePaths.binDir.path, 0o755)
                check("TP68", "setup: a stale launcher that cannot be replaced fails setup with the reason",
                      { if case .failed(let w) = third { return w.contains("launcher") }; return false }(), "\(String(describing: third))")
            }
        }
    }
}

final class PacksStatusBox: @unchecked Sendable { var value: PythonRuntime.Status? }

"""Keep development host identifiers inside the CLI version gate."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent
HOST = ROOT / "TelegramConcierge/Services/Host/HostUpdates.swift"
LABEL = re.compile(r"com\.permaevidence\.briglia\.mac\.(lab|test|tester|vm)\.host")
GATE = re.compile(
    r'^    static var signingRequirement: String \{\n'
    r'        if adaCLIVersion\.hasSuffix\("-dev"\) \{\n'
    r'            return #"\(([^{}\n]+)\)"#\n'
    r'        \}\n', re.M)


def guarded(source):
    gates = list(GATE.finditer(source))
    return (len(gates) == 1
            and sorted(LABEL.findall(gates[0][1])) == ["lab", "test", "vm"]
            and not LABEL.search(GATE.sub("", source)))


def report():
    source = HOST.read_text(encoding="utf-8")
    if not guarded(source):
        print("HOST-IDENTITY expected lab, test and vm only inside the -dev branch of HostPeer.signingRequirement")
        return 1
    for folder in ("TelegramConcierge", "BrigliaLink/Sources"):
        for path in (ROOT / folder).rglob("*.swift"):
            if path != HOST and LABEL.search(path.read_text(encoding="utf-8")):
                print(f"HOST-IDENTITY development host identifier outside the gate in {path.relative_to(ROOT)}")
                return 1

    # Plant a real policy error in memory. Move the VM alternative into
    # the release requirement, preserving the total number of labels.
    vm = 'identifier "com.permaevidence.briglia.mac.vm.host"'
    release = 'return #"anchor apple generic'
    if source.count(" or " + vm) != 1 or source.count(release) != 1:
        print("HOST-IDENTITY expected one VM alternative and one release requirement")
        return 1
    moved = source.replace(" or " + vm, "").replace(release, 'return #"' + vm + ' or anchor apple generic')
    if guarded(moved):
        print("HOST-IDENTITY missed VM alternative moved to release")
        return 1
    return 0

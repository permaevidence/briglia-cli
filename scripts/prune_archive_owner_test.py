#!/usr/bin/env python3
"""Private-owner snapshot transactions in a disposable build; no live state."""
import os
import sys
from pathlib import Path
import shutil
import subprocess
import tempfile
import chat_wire_baseline as wire
import cm_split_paths as cmp

# Pinned-tree builds on Linux compile with 2 jobs on runners with 12 GiB or more
# (4 parallel frontends of the large ConversationManager were OOM-killed, exit
# 137, on the 16 GB runner) and with 1 job below that (2 thrashed the 7.6 GiB
# private runner into "lost communication"); see scripts/ci_build_jobs.py.
from ci_build_jobs import linux_jobs  # noqa: E402  (memory-aware -j; see that module)
LINUX_JOBS = linux_jobs()

ROOT = wire.ROOT
root = Path(tempfile.mkdtemp(prefix='briglia-snapshot-owner-build-'))
tree = root / 'candidate'
wire.command(['git', 'worktree', 'add', '--detach', str(tree), 'HEAD'])
try:
    patch = subprocess.check_output(['git', 'diff', 'HEAD', '--binary'], cwd=ROOT)
    if patch: wire.command(['git', 'apply', '--binary', '-'], cwd=tree, input=patch)
    for raw in subprocess.check_output(['git', 'ls-files', '--others', '--exclude-standard', '-z', '--', 'TelegramConcierge'], cwd=ROOT).split(b'\0'):
        if raw:
            name = os.fsdecode(raw); (tree / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, tree / name, follow_symlinks=False)
    fixture = ROOT / 'scripts/fixtures/prune-archives'
    shutil.copyfile(fixture / 'Driver.swift', tree / 'TelegramConcierge/CLI/SnapshotOwnerSelftest.swift')
    # Seams are appended to the main ConversationManager file on both layouts.
    for path, seam in [(cmp.main_path(tree), 'ManagerSeam.swift'), (tree / 'TelegramConcierge/Services/ConversationArchiveService.swift', 'ArchiveSeam.swift')]:
        path.write_text(path.read_text() + (fixture / seam).read_text())
    storage = tree / 'TelegramConcierge/Utilities/PrivateStorage.swift'
    # Seam only replaceContents (the atomic replace); its phased post-rename
    # path repeats the directory barrier, so the post-rename fault follows both.
    full = storage.read_text()
    lo = full.index('    private static func replaceContents(')
    hi = full.index('\n    }\n', lo) + len('\n    }\n')
    text = full[lo:hi]; anchor = '        guard rename(tmp.path, target) == 0 else {'
    assert text.count(anchor) == 1
    text = text.replace(anchor, '        do { try SnapshotOwnerInputs.storageFault(target) } catch { unlink(tmp.path); throw error }\n' + anchor)
    flush = '        try fsyncDirectory(dir.path)\n'
    assert text.count(flush) == 2
    text = text.replace(flush, flush + '        try SnapshotOwnerInputs.postRenameFault(target)\n')
    storage.write_text(full[:lo] + text + full[hi:])
    main = tree / 'TelegramConcierge/CLI/AdaMain.swift'
    source = main.read_text(); assert source.count('PruneArchiveSelftest.self,') == 1
    main.write_text(source.replace('PruneArchiveSelftest.self,', 'PruneArchiveSelftest.self, SnapshotOwnerSelftest.self,'))
    for path in (tree / 'TelegramConcierge').rglob('*.swift'):
        if 'selftest' in path.name.lower(): continue
        s = path.read_text().replace('UserDefaults.standard', 'SnapshotOwnerInputs.defaults').replace('UserDefaults = .standard', 'UserDefaults = SnapshotOwnerInputs.defaults')
        path.write_text(s)
    build = Path('/tmp/briglia-snapshot-owner-scratch')
    wire.command(['swift', 'build', *LINUX_JOBS, '--scratch-path', str(build)], cwd=tree)
    binary = Path(subprocess.check_output(['swift', 'build', '--scratch-path', str(build), '--show-bin-path'], cwd=tree, text=True).strip()) / 'briglia'
    output = root / 'exports'
    wire.command([str(binary), '__snapshot-owner-selftest', '--output', str(output)], cwd=tree, timeout=180)
    count = (output / 'count.txt').read_text().strip()
    for scope in ['full', 'lite']:
        wire.command([str(binary), '__snapshot-owner-selftest', '--import-archive', str(output / (scope + '.mind')), '--expected-count', count], cwd=tree, timeout=180)
finally:
    print('Snapshot owner evidence:', root, flush=True)
    # Keep the isolated source/binary for failure diagnosis. No live credentials.

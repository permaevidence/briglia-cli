#!/usr/bin/env python3
"""Exercise Responses through real owners in an isolated, instrumented build.

Only UserDefaults storage and private test entrypoints are instrumented. The
request/render/parser/manager/subagent implementations come from the candidate.
No live credential is read by this runner. --keep-tree retains the binary for a
separately authorized, bounded live run with credentials supplied over stdin.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import chat_wire_baseline as wire
import cm_split_paths as cmp

ROOT = wire.ROOT


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scratch-root', type=Path)
    parser.add_argument('--keep-tree', action='store_true')
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix='briglia-responses-lifecycle-'))
    tree = root / 'candidate'
    wire.command(['git', 'worktree', 'add', '--detach', str(tree), 'HEAD'])
    try:
        diff = subprocess.check_output(['git', 'diff', 'HEAD', '--binary'], cwd=ROOT)
        if diff:
            wire.command(['git', 'apply', '--binary', '-'], cwd=tree, input=diff)
        untracked = subprocess.check_output(['git', 'ls-files', '--others', '--exclude-standard', '-z', '--', 'TelegramConcierge'], cwd=ROOT)
        for raw in untracked.split(b'\0'):
            if raw:
                name = os.fsdecode(raw)
                (tree / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / name, tree / name, follow_symlinks=False)
        # P3's standard session_id header contains an underscore. Extend only
        # this disposable parser; the frozen P0 capture/parser files stay intact.
        capture_parser = tree / 'TelegramConcierge/CLI/CaptureRequestParser.swift'
        capture_text = capture_parser.read_text()
        header_anchor = '(48...57).contains($0) || $0 == 45'
        assert capture_text.count(header_anchor) == 1
        capture_parser.write_text(capture_text.replace(header_anchor, header_anchor + ' || $0 == 95'))
        fixture = ROOT / 'scripts/fixtures/responses'
        shutil.copyfile(fixture / 'Driver.swift', tree / 'TelegramConcierge/CLI/ResponsesLifecycleSelftest.swift')
        # ConversationManager anchors (one file, or the 0.2.59 split family): each
        # declaration may be in its base or promoted spelling, exactly once overall.
        cmp.replace_variant_once(tree, '    private func persistResponsesSalvage(_ interactions: [ToolInteraction]) throws {',
                                 '\n        try P2Life.beforeSalvage(turnSalvageFileURL)')
        cmp.replace_variant_once(tree, '    private func saveConversation() -> Bool {',
                                 '\n        P2Life.beforeConversationSave(conversationFileURL, messages: messages)')
        cmp.replace_variant_once(tree, '    private func sendText(_ text: String, to address: ChannelAddress? = nil) async throws {',
                                 '\n        if P2Life.captureDelivery { P2Life.deliveries.append(text); return }')
        manager = cmp.main_path(tree)
        manager.write_text(manager.read_text() + (fixture / 'ManagerSeam.swift').read_text())
        archive = tree / 'TelegramConcierge/Services/ConversationArchiveService.swift'
        archive.write_text(archive.read_text() + (fixture / 'ArchiveSeam.swift').read_text())
        main = tree / 'TelegramConcierge/CLI/AdaMain.swift'
        text = main.read_text()
        anchor = 'ResponsesSelftest.self,'
        if text.count(anchor) != 1:
            raise RuntimeError('test registration anchor moved')
        main.write_text(text.replace(anchor, anchor + ' ResponsesLifecycleSelftest.self,'))
        for source in (tree / 'TelegramConcierge').rglob('*.swift'):
            if 'selftest' in source.name.lower(): continue
            text = source.read_text().replace('UserDefaults.standard', 'P2Life.defaults')
            text = text.replace('UserDefaults = .standard', 'UserDefaults = P2Life.defaults')
            source.write_text(text)
        # Live mode adds only mechanical test budgets and a read-only tool
        # allowlist. Offline lifecycle exercises the full unchanged send path.
        adapter = tree / 'TelegramConcierge/Services/ResponsesAdapter.swift'
        text = adapter.read_text()
        anchor = '        var request = try request(input: input, tools: tools, maxOutputTokens: maxOutputTokens)'
        assert text.count(anchor) == 1
        text = text.replace(anchor, '        let maxOutputTokens = P2Life.liveMode ? 1024 : maxOutputTokens\n' + anchor)
        anchor = '                let bytes = try await transport.send('
        assert text.count(anchor) == 1
        text = text.replace(anchor, '                try P2Life.claimLiveRequest()\n' + anchor)
        # Route the one transport call to the fixture server. Asserted, so a
        # reshaped call site fails here instead of silently reaching the
        # real network (the send gained connect/idle clocks in the 6-minute
        # stall change).
        anchor = 'transport.send(request, overallTimeout: request.timeoutInterval,'
        assert text.count(anchor) == 1
        text = text.replace(anchor, 'transport.send(P2Life.route(request), overallTimeout: request.timeoutInterval,')
        anchor = '        if let error = context.configurationError { throw ResponsesFailure.malformed(error) }'
        assert text.count(anchor) == 1
        text = text.replace(anchor, '        P2Life.recordContext(context)\n' + anchor)
        # Disposable-only auth POST injection drives the real 401 retry owner.
        # Asserted: since the shared ChatGPT login (several assistants) the
        # adapter builds ONE login per request; an unasserted replace silently
        # stopped injecting and the refresh went to the real auth endpoint.
        anchor = 'var subscriptionLogin = SubscriptionLogin()'
        assert text.count(anchor) == 1
        assert 'SubscriptionLogin()' not in text.replace(anchor, '')
        text = text.replace(anchor, 'var subscriptionLogin = SubscriptionLogin(post: P2Life.authPost)')
        adapter.write_text(text)
        renderer = tree / 'TelegramConcierge/Services/OpenRouterService+Responses.swift'
        text = renderer.read_text()
        anchor = 'tools: conversation.tools, receipt: receipt'
        assert text.count(anchor) == 1
        renderer.write_text(text.replace(anchor, 'tools: P2Life.liveMode ? conversation.tools?.filter { $0.function.name == "read_file" } : conversation.tools, receipt: receipt'))
        scratch = args.scratch_root or root / 'build'
        # Large batches of legacy diagnostics can stall macOS SwiftPM's output
        # regex. Production/CI builds still report warnings; this disposable
        # instrumented build suppresses warnings only, never compiler errors.
        # Bounded parallelism bounds peak compiler memory: with 4 parallel jobs
        # this build was OOM-killed (exit 137) on the 16 GB Linux runner. Linux
        # takes the memory-aware choice of scripts/ci_build_jobs.py (1 or 2);
        # macOS keeps its fixed -j 2.
        wire.command(['swift', 'build', *(wire.LINUX_JOBS or ['-j', '2']), '-Xswiftc', '-suppress-warnings', '--scratch-path', str(scratch)], cwd=tree)
        binarydir = subprocess.check_output(['swift', 'build', '--scratch-path', str(scratch), '--show-bin-path'], cwd=tree, text=True).strip()
        binary = Path(binarydir) / 'briglia'
        print('Instrumented binary: ' + str(binary), flush=True)
        # GPT_APPLY_PATCH_PLAN I1: the driver's model (gpt-5.6-luna) is
        # GPT-eligible; its frozen requests are the standard surface, so the
        # GPT editing profile is pinned off here (the profile's own wire
        # checks live in __gpt-profile-selftest).
        wire.command([str(binary), '__responses-lifecycle-selftest', '--output', str(root / 'fixtures')], cwd=tree, timeout=180,
                     env=dict(os.environ, BRIGLIA_GPT_PATCH='0'))
        print('Responses real-owner lifecycle PASS', flush=True)
    finally:
        if args.keep_tree:
            print('Retained test tree: ' + str(tree), flush=True)
        else:
            subprocess.run(['git', 'worktree', 'remove', '--force', str(tree)], cwd=ROOT, check=False)
            shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    main()

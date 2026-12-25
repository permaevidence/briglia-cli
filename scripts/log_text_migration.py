"""Undo the one log line of ToolModels.swift that 0.2.87 rewrote, before the other reviewed changes of that file.

The line no longer names the file of an attachment or quotes the whole error.
It is printed only; no persisted type, tool or request changes.
"""
BEFORE = b'print("[ToolResultMessage] Failed to snapshot attachment \\(filename): \\(error)")\n'
AFTER = b'print("[ToolResultMessage] Failed to snapshot an attachment (\\(LogText.kind(filename))): \\(LogText.code(error))")\n'


def reverse_swift(source):
    """ToolModels.swift as it was before this change. The line must be there exactly once."""
    if source.count(AFTER) != 1 or BEFORE in source:
        raise RuntimeError('Invalid log text migration in ToolModels.swift')
    return source.replace(AFTER, BEFORE, 1)

---
name: video-edit
description: "Reliably edit video files with ffmpeg and ffprobe: trim, join, transcode, resize, crop, speed-change, mix audio, add text/subtitles, make GIFs, and verify the result visually and with metadata."
requires: [ffmpeg, fonts, python]
---

# Video editing

Probe the source before choosing how to edit it. Preserve the original unless asked to overwrite. Retain the intended streams, timing and orientation. Avoid unnecessary re-encoding.

## Briglia tools

Briglia supplies `ffmpeg` and `ffprobe` on Mac and uses system builds on Linux. Check local capabilities with `ffmpeg -h filter=NAME`. Run the probe with `briglia-python`; quote paths containing spaces.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/probe_video.py input.mp4 --sheet --out-dir qa-in
briglia-python ${CLAUDE_SKILL_DIR}/probe_video.py output.mp4 --sheet --out-dir qa-out
briglia-python ${CLAUDE_SKILL_DIR}/probe_video.py output.mp4 --audio --out-dir qa-audio
```

Use `--scenes` or `--silence` to locate candidate cuts and repeated `--at SECONDS` to inspect specific moments. For captions, `transcribe_media` with `format: "srt"` produces timed text. Review it before use.

For text overlays, use `fontfile=$BRIGLIA_FONTS_DIR/Inter-Regular.ttf` or `fontsdir=$BRIGLIA_FONTS_DIR:force_style='FontName=Inter'` for subtitles. Double-quote the filter for variable expansion. If `$BRIGLIA_FONTS_DIR` is empty, run `briglia-toolchain wait fonts`. Optional examples: `${CLAUDE_SKILL_DIR}/recipes.md`.

## Editing pitfalls

- Stream-copy cuts depend on keyframes. Compatible streams can be concatenated without re-encoding. Re-encode affected streams for frame-accurate cuts or filtering; match the inputs required by the chosen filter.
- For segments starting at zero, reset timestamps after trimming with `setpts=PTS-STARTPTS` and `asetpts=PTS-STARTPTS`. Preserve intentional offsets. For large speed changes, chaining `atempo` stages at 0.5–2× can avoid skipped samples; check the installed filter's range.
- For common H.264/AAC playback, use even dimensions with `yuv420p`. For GIF quality, consider `palettegen` and `paletteuse`. Quote optional maps in zsh: `-map '0:a?'`.

## Before delivery

Verify duration, dimensions, orientation and streams. Open the output sheet. Inspect frame sequences around cuts, transitions, overlays and subtitle boundaries. For changed audio, compare levels, waveforms and timing against the source. Confirm requested silence or track removal. Waveforms don't prove intelligibility or lip sync; use playback when available.

Fix defects and recheck the final file. If progress stalls, change approach or disclose remaining limitations. When requested, send the result via `send_document_to_chat`; keep QA files local.

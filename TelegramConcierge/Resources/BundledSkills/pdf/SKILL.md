---
name: pdf
description: Create polished PDF documents with HTML/CSS source, renderer-aware layout, and visual QA by rendering pages to images. Use for fixed-layout reports, essays, invoices, letters, printable handouts, slide-style PDFs, and other final PDFs.
requires: [python, fonts, chromium@render]
---

# PDF

Design for the reader and the brief. Respect supplied references and preserve originals unless asked to overwrite them. Distinguish assumptions from facts; don't invent citations, signatures, legal terms or payment details.

## Briglia tools

Run helpers and scripts using bundled libraries with `briglia-python`, not a project interpreter or `$BRIGLIA_SYSTEM_PYTHON` (the host Python, when available). Quote paths containing spaces.

HTML/CSS is the default, not a design constraint. Print HTML only through `render_pdf.py` to preserve isolation. Never render over a PDF you must keep: an existing output is replaced.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/render_pdf.py input.html output.pdf
briglia-python ${CLAUDE_SKILL_DIR}/audit_pdf.py output.pdf --source input.html
briglia-python ${CLAUDE_SKILL_DIR}/render_pdf_pages.py output.pdf --out-dir qa --sheet
```

- Static UTF-8 only: no network, page JavaScript, frames or embedded documents. Use local assets and pre-render charts. Check `remote_resources_not_loaded`. Bundled fonts include Inter, Source Serif 4 and DejaVu Sans, Serif and Sans Mono.
- A4 by default; CSS `@page` overrides `--paper letter`. Chrome supports margin boxes and page counters, not `target-counter()` or CSS footnotes. Check the engine report: the Mac WebKit fallback omits margin boxes and their page numbers.
- If installation is pending, `briglia-toolchain wait chrome-headless-shell` waits for Chrome. Optional examples and troubleshooting: `${CLAUDE_SKILL_DIR}/reference.md`.

## Before delivery

Audit the final PDF. Verify page size, count, unexpected blanks and content completeness. Consecutive missing text chunks suggest clipping; isolated misses may reflect hyphenation. For non-HTML originals, skip HTML printing, omit `--source` and compare against the intended content independently.

Open the contact sheet. Read short documents in full at reading size. For longer ones, inspect first and last pages, every layout type and dense, changed or flagged pages. Check readability, clipping, overlaps, breaks, tables and missing assets. Use `--first-page`, `--last-page` and `--dpi` for detail.

Fix defects and recheck the final export. If progress stalls, change approach or explain what remains unverified. When delivery is requested, send the PDF via `send_document_to_chat`; keep QA files local.

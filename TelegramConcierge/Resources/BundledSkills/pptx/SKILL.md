---
name: pptx
description: Create and edit editable PowerPoint .pptx decks with native slides, template-aware structure, visual proof objects, and rendered QA. Use for slide decks, presentations, pitch decks, board decks, and Google Slides/Keynote-ready editable slides.
requires: [python, fonts, libreoffice@render, pandoc@onuse]
---

# PowerPoint

Let the purpose, audience and supplied material drive the story and design. Keep text, tables and charts editable; avoid flattening slides into screenshots. Treat visual references as style, not evidence. Don't invent metrics, sources, logos, endorsements or product screenshots.

Inspect a supplied deck before editing. Work on a copy unless asked otherwise. Preserve unrelated slides, speaker notes and theme. When matching a template, reuse its layouts, placeholders and dimensions.

## Briglia tools

Run helpers and scripts using bundled libraries with `briglia-python`, not a project interpreter. Quote paths containing spaces. Briglia includes `python-pptx` (blank decks default to 4:3; set the intended aspect ratio before positioning objects). Pandoc is available for outline drafts.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/inspect_pptx.py template.pptx --layouts
briglia-python ${CLAUDE_SKILL_DIR}/inspect_pptx.py output.pptx
briglia-python ${CLAUDE_SKILL_DIR}/audit_pptx.py output.pptx
briglia-python ${CLAUDE_SKILL_DIR}/render_doc_pages.py output.pptx --out-dir qa --sheet
```

Omit `--layouts` to inspect slide contents. Use LibreOffice only through the render helper: it previews a copy with a temporary profile, macros and network disabled, and a time limit. If it reports `user_must_act`, relay the `user_action`. Renders replace earlier page images; use a task-specific QA folder. Optional troubleshooting: `${CLAUDE_SKILL_DIR}/reference.md`.

## Before delivery

Check the saved deck's sequence, content and editability. Compare chart values, units and scales with their sources. Check requested notes, links and animations separately; a static preview cannot establish playback behavior.

Resolve exact geometry findings, including unintended off-slide elements and stretched images. Judge heuristic warnings visually: an overlap may be deliberate. Open the contact sheet and assess the deck as a sequence. Inspect each layout, changed slide and flagged area at presentation size. Check text overflow, clipping and readability even after a clean audit. Font substitution can change text fit in PowerPoint.

Fix defects and recheck the final deck. If progress stalls, change approach or explain what remains unverified. When delivery is requested, send the PPTX via `send_document_to_chat`; keep QA files local.

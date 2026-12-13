---
name: docx
description: Create and edit Microsoft Word .docx documents with real Word structure, template-aware styling, tables/forms/comments, and rendered QA. Use for editable reports, memos, proposals, letters, contracts, forms, CVs, and Google Docs-ready documents.
requires: [python, fonts, libreoffice@render, pandoc@onuse]
---

# Word

Design for the brief and for the next person editing the document. Use native styles, headings, lists, tables and sections. Follow supplied templates. Don't invent legal terms, signatures, figures, identifiers or citations; mark placeholders clearly.

For edits, inspect the original first and save a new file unless asked to overwrite. Change only what was requested. Preserve unrelated formatting, numbering, headers, footers, table geometry and review history. Check that the chosen method retains fields, comments and revisions. If true tracked changes aren't available, offer comments or a change summary; don't describe visible markup as tracked changes.

## Briglia tools

Run helpers and scripts using bundled libraries with `briglia-python`, not a project interpreter. Quote paths containing spaces. Briglia includes `python-docx` (blank documents default to US Letter; choose paper size deliberately). For a prose draft with a reference document, Pandoc supports `pandoc in.md --reference-doc=template.docx -o output.docx`.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/inspect_docx.py input.docx
briglia-python ${CLAUDE_SKILL_DIR}/inspect_docx.py output.docx
briglia-python ${CLAUDE_SKILL_DIR}/audit_docx.py output.docx
briglia-python ${CLAUDE_SKILL_DIR}/render_doc_pages.py output.docx --out-dir qa --sheet
```

Use LibreOffice only through Briglia's preview helper. It converts a copy with a temporary profile, macros and network disabled, and a time limit. If it reports `user_must_act`, relay the `user_action`. Use a task-specific QA folder: renders replace earlier page images. Optional troubleshooting: `${CLAUDE_SKILL_DIR}/reference.md`.

## Before delivery

Compare the saved document with the request and, for edits, the source. Verify nonprinting features such as comments and fields in the file itself.

Resolve exact audit findings; judge heuristic warnings against the document. Open the contact sheet and inspect changed, dense and flagged pages at reading size. Check pagination, clipping and tables, including pages affected by reflow. The preview can reveal errors the audit misses; substituted fonts may shift layout in Word.

Fix defects and recheck the saved file. If progress stalls, change approach or explain any remaining limitation. When delivery is requested, send the DOCX via `send_document_to_chat`; keep QA files local.

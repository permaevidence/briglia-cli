---
name: pdf
description: Create polished PDF documents with HTML/CSS source, renderer-aware layout, and visual QA by rendering pages to images. Use for fixed-layout reports, essays, invoices, letters, printable handouts, slide-style PDFs, and other final PDFs.
requires: [python, fonts, chromium@render]
---

# PDF Skill

PDF quality comes from judgment plus inspection. Use this skill to make final fixed-layout documents that survive printing, sharing, and close reading.

This skill is deliberately not a design template. Do not force every PDF into the same visual style. Choose the structure, density, typography, and amount of visual treatment that fits the user's intent, source material, audience, and any supplied reference.

**Tools**: Briglia provides everything this skill uses: its Python (with pypdfium2 and Pillow, for the audit, page images and contact sheet), its fonts (Inter, "Source Serif 4", "DejaVu Sans", "DejaVu Serif", "DejaVu Sans Mono"), and its own PDF print engine, installed on first use. Run every helper of this skill, and any script of yours that imports python-docx, python-pptx, openpyxl, pandas, matplotlib, pillow, pypdfium2 or formulas, with `briglia-python`. In Briglia's shells `python3`, `pip` and `briglia-python` are Briglia's own Python, and `pip install <package>` adds packages to your Python environment there; this computer's own Python, with its system packages, is `$BRIGLIA_SYSTEM_PYTHON` when it has one.

`${CLAUDE_SKILL_DIR}/reference.md` holds the detail: document-type guidance (essay/report/transactional/letter/slide/flyer), typography and layout defaults, a starter CSS foundation for both flowing and slide-style pages, the full QA checklist, and the symptom→fix table. Read it before designing, and again when fixing layout defects.

## Non-Negotiable Workflow

1. Identify the document type and audience (classify before designing — see reference.md).
2. Choose a source format. Default to HTML/CSS for new PDFs.
3. Build the document with reusable CSS and intentional page geometry.
4. Render: `briglia-python ${CLAUDE_SKILL_DIR}/render_pdf.py input.html output.pdf`.
5. Audit programmatically: `briglia-python ${CLAUDE_SKILL_DIR}/audit_pdf.py output.pdf --source input.html`.
6. Inspect visually: `briglia-python ${CLAUDE_SKILL_DIR}/render_pdf_pages.py output.pdf --out-dir pdf_qa --sheet`.
7. Fix objective defects and re-render. Repeat up to 3 times.

The file existing is not enough. Text extraction is not enough. A PDF is ready only when the rendered pages look correct.

## Render

`render_pdf.py` prints with Briglia's engine (its own pinned copy of Google's headless Chrome) and prints one JSON result naming the engine, its version and its limitations. What that means for the source:

- **The network is off while printing.** Remote images, stylesheets and fonts are not loaded. Download them into the working folder first (with your web tools or `curl`) and reference them by relative path; the result lists any remote references it saw in `remote_resources_not_loaded`. Fix those and render again.
- **Page JavaScript does not run**; iframes, `<object>`/`<embed>` and `<meta http-equiv="refresh">` are not supported. Build the final content into the HTML itself (charts as SVG or images).
- **The input must be UTF-8.**
- **CSS paged media works**: `@page` size and margins, margin boxes (`@top-center`, `@bottom-right`, …) with `counter(page)` and `counter(pages)`. Not supported: `target-counter()` page references (tables of contents with page numbers) and CSS footnotes; write those by hand or leave the numbers out.
- **Fonts**: Inter, "Source Serif 4", "DejaVu Sans", "DejaVu Serif" and "DejaVu Sans Mono" are always available by name; other families depend on the computer.
- The default paper is A4; `--paper letter` changes it, and an `@page { size: … }` rule in the CSS always wins.
- On a Mac where Briglia's engine cannot be used, Apple's WebKit is the stand-in and the result says why; it does not draw margin boxes or page numbers, so check those pages.
- If the result says the engine is still installing, render again in a minute (`briglia-toolchain wait chrome-headless-shell` waits for it).

Avoid imperative PDF libraries such as reportlab/fpdf for flowing documents — fine for precise generated forms or labels, harder than HTML/CSS for everything else.

Keep scratch files in a task-specific folder such as `tmp/pdfs/<task-slug>/`. Unless the user asks for internals, deliver the final PDF.

## Audit Before Looking

`audit_pdf.py` catches objective failures cheaply, before any image is read:

- Page count, page size, per-page text density, and near-empty-page flags (accidental blanks show up numerically; covers and dividers are legitimately sparse).
- With `--source input.html`: a text-completeness check — chunks of source text that never made it into the PDF mean content was silently clipped (the classic `overflow: hidden` failure on fixed-size slide pages, invisible in a dense thumbnail). Clusters of consecutive missing chunks are almost always real clipping; isolated ones may be hyphenation artifacts — verify those visually.

## Design Judgment

Before writing the source, make a short internal plan:

- Document type and audience.
- Page size and likely page count.
- Reading density: sparse, normal, dense, or appendix-like.
- Typography: body size, heading ladder, line height, and font fallbacks.
- Main content forms: prose, table, figure, chart, callout, form field, image, appendix.
- Risk areas: long tables, footnotes, narrow columns, images, page breaks, legal text, totals, source notes.

Use the simplest layout that expresses the content well. Prefer clear hierarchy over decoration. If the user provides a reference, template, brand guide, or explicit preference, follow that unless it causes objective quality problems.

Do not invent facts, citations, logos, signatures, legal terms, tax IDs, payment information, customer names, partner marks, product screenshots, or data. If placeholders are needed, make them obvious.

## Visual QA

Start with the contact sheet (`render_pdf_pages.py output.pdf --sheet`): one labelled image of every page, enough to judge page rhythm, accidental blanks, density balance, and thumbnail legibility for slide-style PDFs. Then read full-size page images only where the sheet or the audit flagged problems — plus, for long documents, every distinct layout type, first/last pages, and any page with tables, figures, footnotes, or dense content.

Check for: clipped/overlapping text, accidental blank pages, stranded headings, separated captions, overflowing tables, distorted images, inconsistent page furniture, and leftover placeholders. The full checklist and the common-fixes table are in reference.md.

Fix objective defects first. Do not spend iterations on subjective polish while there are still layout errors.

## Stopping Criterion

Ship when the rendered pages match the user's intent and have no objective layout defects. The design does not need to follow a house style; it needs to be clear, complete, visually stable, and appropriate for the document type.

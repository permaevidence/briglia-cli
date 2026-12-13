---
name: xlsx
description: Create and edit Microsoft Excel .xlsx workbooks with reliable data types, formulas, formatting, tables, multiple sheets, and programmatic verification. Use for spreadsheets, budgets, reports, invoices, CSV conversions, trackers, and structured data.
requires: [python, libreoffice@onuse]
---

# Excel

Design for the task. Distinguish inputs, assumptions and calculations. Store numbers and dates as typed values with number formats; preserve identifiers with significant leading zeros as text.

For edits, inspect first and save a separate file unless asked to overwrite. Load the original rather than rebuilding sheets or exporting through pandas: both can silently discard workbook features. `openpyxl` can also lose unsupported objects. For `.xlsm`, retain the extension and use `keep_vba=True` with `load_workbook`; verify preservation separately.

## Briglia tools

Use `briglia-python` for helpers and scripts using bundled `openpyxl`, pandas or `formulas`. Quote paths containing spaces. Input comparisons apply to edits.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/verify_xlsx.py manifest input.xlsx
briglia-python ${CLAUDE_SKILL_DIR}/verify_xlsx.py manifest output.xlsx
briglia-python ${CLAUDE_SKILL_DIR}/verify_xlsx.py diff input.xlsx output.xlsx
briglia-python ${CLAUDE_SKILL_DIR}/verify_xlsx.py inspect output.xlsx --rows 3
briglia-python ${CLAUDE_SKILL_DIR}/verify_xlsx.py check output.xlsx
```

For recalculation or print preview, use LibreOffice only through this helper. It converts a copy with a temporary profile, macros and network disabled, and a time limit. Use a fresh output filename each time. If it reports `user_must_act`, relay the `user_action`.

```sh
briglia-python ${CLAUDE_SKILL_DIR}/office_convert.py output.xlsx recalculated.xlsx --to xlsx
briglia-python ${CLAUDE_SKILL_DIR}/office_convert.py output.xlsx preview.pdf
```

Optional troubleshooting: `${CLAUDE_SKILL_DIR}/reference.md`.

## Before delivery

Reopen the workbook. Verify sheets, counts, types, formulas and ranges. Compare manifests and cell changes for edits. Check affected formatting, charts, hidden data and validation separately.

Resolve formula errors and judge warnings. For workbooks with formulas, check `evaluation` for skipped or failed calculations and `error_cells`; `computed_total` plus the error count should equal `formulas_found`. Independently reconcile key totals against source data: a valid formula can sum the wrong range.

`openpyxl` writes formulas without calculating results. Quick previews may show blanks. Read recalculated values with `data_only=True` without saving over formulas. LibreOffice rewrites the workbook; repeat structural and formula checks on any converted copy intended for delivery. When layout matters, open the rendered preview and check for truncation and bad page breaks.

Fix defects and recheck. If progress stalls, change approach or disclose remaining limitations. When requested, send the final workbook via `send_document_to_chat`.

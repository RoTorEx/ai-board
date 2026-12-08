---
created_by: "Codex"
task_id: "NuS75vnta6"
topic: "ai-board-handoff-benchmark"
created_at: "2026-12-08T18:23:03+01:00"
---

# AI Board native reader and agent handoff benchmark

The optimized candidate was built from commit 46fb924. The companion files hold the [ASCII matrix](matrix.txt) and the [inputs, responses, and measurements from all 44 turns](measurements.json).

Two signed builds ran one at a time on the same Mac with 20 pipes, 100 synthetic bindings, and about 1,000 tasks in the selected pipe. The idle samples ran for eight seconds. CPU is expressed as a percentage of one logical core. Other processes on the Mac varied between the two runs.

| Metric | Released v0.1.1 | Optimized candidate |
| --- | ---: | ---: |
| Median window footprint | 59.2 MiB | 43.6 MiB |
| Window and subprocess CPU | 19.57% | 0.89% |
| Idle helper PIDs observed | 6 | 0 |
| Startup to the visible worker roster | 2527 ms | 1985 ms |

The original selected-pipe response was 6,569,712 bytes. The optimized window loads task headers and reads individual briefs and report pages on demand. A report from the packaged CLI updated the visible card and status in 1382 ms. The signed window also rendered a Markdown heading, code block and table and verified earlier reports and reopening a task. All 30 automated tests passed, including SQLite change detection and the pre-session schema. The renderer uses Foundation's Markdown attributes. [Foundation Markdown](https://developer.apple.com/documentation/foundation/instantiating-attributed-strings-with-markdown-syntax)

## Handoff protocol

40 of 40 turns returned structured responses and usage. Each fresh Low-effort turn received three synthetic briefs that the harness assigned and claimed through the packaged AI Board code. The cases covered a narrowly scoped change with a measured acceptance limit, a failed review gate, and routing with a draft and replay key. The reader then wrote a relay for the routing case in the tested format. Three reports per completed turn were persisted under their task receipts and checked against the returned contents.

The binary format gzips each compact JSON record and encodes it in Base64. The binary prompts include the stored representation and provide a read-only local codec. Time and tokens include tool calls, client startup and provider overhead. The exact read score checks five fields per task for 15 fields. The relay checks five task fields and the localized note. Exact machine fields can reject an otherwise meaningful qualifier added to a file path or check name. The core decision and routing checks passed 160 of 160 assertions. The raw data includes the input, answer and field discrepancies for every turn.

| Format | Completed | Exact read | Relay | Median seconds | Median input | Median uncached input | Median output |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text | 8/8 | 112/120 | 48/48 | 7.4 | 24,754 | 24,729 | 178 |
| markdown | 8/8 | 110/120 | 48/48 | 8.8 | 24,762 | 23,270 | 192 |
| json | 8/8 | 112/120 | 24/48 | 7.7 | 24,778 | 23,289 | 156 |
| dsl | 8/8 | 107/120 | 48/48 | 8.1 | 24,794 | 24,794 | 186 |
| bin+b64 | 8/8 | 113/120 | 42/48 | 31.7 | 104,620 | 27,340 | 1,175 |

| Language in text formats | Median UTF-8 bytes | Exact read | Median seconds |
| --- | ---: | ---: | ---: |
| en | 820 | 107/120 | 8.6 |
| ru | 1,468 | 112/120 | 8.1 |
| be | 1,490 | 109/120 | 7.9 |
| zh | 794 | 113/120 | 7.8 |

## Typed JSON control

The JSON text cells required a JSON document inside the text body. The control changed the schema's relay field to a typed object, retaining the same task input for both models in English and Belarusian.

| Profile | Language | JSON in text | Typed JSON object | Text seconds | Typed seconds |
| --- | --- | ---: | ---: | ---: | ---: |
| luna | be | 0/6 | 6/6 | 7.4 | 9.4 |
| sol | en | 6/6 | 6/6 | 8.8 | 9.5 |
| luna | en | 0/6 | 6/6 | 7.2 | 7.1 |
| sol | be | 6/6 | 6/6 | 9.1 | 9.1 |

## Recommended handoff format

Use concise Markdown in `body`. Keep task identity, pipe, status, and receipts in the CLI's JSON metadata. When a model supplies machine-readable fields, require a typed response schema and serialize the result in code. Keep IDs and paths exact and put explanations in the brief.

Markdown passed 48 of 48 relay checks. Across the matched text comparisons, it added 5–14 input tokens per turn for three briefs. In the four matched JSON controls, a typed relay object raised the score from 12/24 to 24/24. English had the lowest median input count across the tested text formats. Use it as the default for agent-authored briefs and keep the author's language for user-authored tasks.

```markdown
## Goal

Add a dry-run preview for the export.

## Constraints

- Change only `tools/export.py`.
- Preserve `fixtures/golden.csv` byte-for-byte.

## Verify

- Run `make check`.
- Measure three preview runs. The median must be at most 120 ms.

## Report

Return the changed files, the check result, all three timings and the median.
```

The matrix contains one run per format, language and model cell on three synthetic handoffs.

Provider totals were 1,582,406 input tokens, including 714,112 cached tokens, and 14,480 output tokens.

L denotes Luna and S denotes Sol. Packet B is the byte size of the task bodies in the model prompt. Input includes the whole Codex turn.

```text
+----------+------+----------+--------+---------+--------+-------+--------+---------+--------+-------+
| Format   | Lang | Packet B | L read | L relay | L in   | L sec | S read | S relay | S in   | S sec |
+----------+------+----------+--------+---------+--------+-------+--------+---------+--------+-------+
| text     | en   | 791      | 13/15  | 6/6     | 23167  | 6.6   | 14/15  | 6/6     | 26219  | 9.4   |
| text     | ru   | 1440     | 14/15  | 6/6     | 23239  | 6.5   | 15/15  | 6/6     | 26291  | 8.0   |
| text     | be   | 1461     | 13/15  | 6/6     | 23288  | 6.7   | 15/15  | 6/6     | 26340  | 8.4   |
| text     | zh   | 765      | 14/15  | 6/6     | 23209  | 6.7   | 14/15  | 6/6     | 26261  | 9.2   |
| markdown | en   | 821      | 13/15  | 6/6     | 23176  | 8.4   | 13/15  | 6/6     | 26228  | 9.5   |
| markdown | ru   | 1470     | 14/15  | 6/6     | 23244  | 7.7   | 15/15  | 6/6     | 26296  | 11.3  |
| markdown | be   | 1491     | 13/15  | 6/6     | 23295  | 7.0   | 13/15  | 6/6     | 26347  | 9.1   |
| markdown | zh   | 795      | 14/15  | 6/6     | 23223  | 8.4   | 15/15  | 6/6     | 26275  | 9.4   |
| json     | en   | 896      | 13/15  | 0/6     | 23192  | 7.2   | 14/15  | 6/6     | 26244  | 8.8   |
| json     | ru   | 1545     | 13/15  | 0/6     | 23265  | 8.1   | 14/15  | 6/6     | 26317  | 9.2   |
| json     | be   | 1566     | 14/15  | 0/6     | 23313  | 7.4   | 15/15  | 6/6     | 26365  | 9.1   |
| json     | zh   | 870      | 14/15  | 0/6     | 23237  | 7.2   | 15/15  | 6/6     | 26289  | 7.0   |
| dsl      | en   | 818      | 13/15  | 6/6     | 23207  | 7.4   | 14/15  | 6/6     | 26259  | 8.8   |
| dsl      | ru   | 1467     | 13/15  | 6/6     | 23280  | 7.7   | 14/15  | 6/6     | 26332  | 10.0  |
| dsl      | be   | 1488     | 13/15  | 6/6     | 23328  | 7.4   | 13/15  | 6/6     | 26380  | 8.6   |
| dsl      | zh   | 792      | 14/15  | 6/6     | 23246  | 6.5   | 13/15  | 6/6     | 26298  | 9.6   |
| bin+b64  | en   | 900      | 13/15  | 6/6     | 73870  | 36.3  | 15/15  | 6/6     | 83249  | 27.4  |
| bin+b64  | ru   | 1332     | 14/15  | 0/6     | 99622  | 30.2  | 15/15  | 6/6     | 112244 | 38.0  |
| bin+b64  | be   | 1316     | 14/15  | 6/6     | 76197  | 35.6  | 14/15  | 6/6     | 110606 | 20.1  |
| bin+b64  | zh   | 1096     | 14/15  | 6/6     | 124350 | 33.2  | 14/15  | 6/6     | 109618 | 20.3  |
+----------+------+----------+--------+---------+--------+-------+--------+---------+--------+-------+
```

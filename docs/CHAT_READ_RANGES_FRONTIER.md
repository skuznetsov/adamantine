# Exact read-fragment ranges

Status: VERIFIED locally within the read-fragment and manual-proposal boundary.
Source anchor: `d4f14622dd3fce7c9a654798b249bbdbfc98cb7a`.

## Goal and boundary

Generic `editor.read_buffer` results must provide a ready-to-copy edit range
for each returned text fragment. At the source anchor, rows exposed individual
line/column fields while the live-demo Lua inspector reconstructed a
proposal-shaped span.
Make that shape host-produced for ordinary Chat and local/delegated Lua alike,
without adding authority or asking models to count Unicode characters.

Risk: CAUTION (shared serialized tool result and selection disclosure).
Rollback: one atomic feature commit on `codex/chat-read-ranges`.
Preserve the user's dirty Makefile byte-for-byte and exclude it from the commit.
No remote operations, paid model calls, dependency changes or installation.

## Design-sealed contract

- Each successful read row adds `range` with exactly `start_line`,
  `start_column`, `end_line` and `end_column`. Copy those four fields into an
  edit alongside `new_text`; the proposal input remains flat, with no nested
  `range` field.
  Lines are one-based, columns are zero-based Unicode codepoints, and the end
  is exclusive. Both lines equal the returned row's absolute line number.
- The range covers exactly `row.text`, not the physical line, unread suffix,
  selected newline or another row. A nonzero-start or truncated fragment gets
  only its exact fragment range. An empty row gets a zero-width text range.
  Existing row fields, continuation, completion and newline semantics remain.
- Produce ranges after selection intersection and text-byte truncation. Never
  inspect excluded physical prefixes/suffixes to classify a selected fragment
  as a whole line. Existing uniform out-of-selection refusal must remain.
- Reusing a range is convenience, not authorization. The exact buffer/revision,
  selection containment, one-attempt budget, lifetime receipts, successful
  child reap/provider completion and manual inline acceptance still apply.
  Read-only modes do not gain edit permission; None remains non-exporting.
- Provider tool descriptions explain copying a returned range and preserving
  adjacent text/newlines. The demo inspector consumes and validates host
  ranges rather than reconstructing coordinates or using Lua byte lengths.
  Missing/inconsistent range metadata must not produce a safe-span hint.
- The existing source/result/worker output limits stay unchanged. No duplicated
  source string or full-buffer materialization is needed for the new metadata.
  Ordinary reads also use the existing encoded-row budget: if the next row
  does not fit, return a partial page whose continuation starts at that
  unreturned row, rather than letting added metadata overflow the result cap.

Rejected: arbitrary text-search edit addressing, fuzzy matching/rebasing,
cross-file edits/navigation, inferred whole-file permission, autosave/autoapply,
raw Lua eval, new scripts or debugger authority.
Guard-only future: tokenized text anchors and the subsequent Chat UX/project
navigation/debugger/Lua-2 roadmap slices; this change does not implement them.

## Consumer inventory and bounded plan

Inventory command:
`rg -n 'read_buffer|start_column|end_column|Span:' src/adamantine/chat* src/adamantine/editor_tools* spec/*tools* spec/chat* examples/luna_lua_demo scripts/*lua* scripts/*chat*`.

1. `src/adamantine/editor_tools_controller.cr`: ordinary and selected row
   producers. First red: App tests require a proposal-shaped range whose text
   equals an independent slice of the source, including Unicode/CRLF, empty,
   partial, byte-budgeted and selection-clipped rows. Update both producers
   additively; retain stale revision/path and disclosure checks. Guard encoded
   ordinary-row paging with escaped-control text, exact continuation recovery,
   and the actual Crystal result serializer with a synthetic long Linux path.
   The latter is not a native Linux filesystem execution claim.
2. `src/adamantine/chat_provider_transport.cr` and its specs: describe fragment
   ranges in the read/proposal tool schemas; keep request parsing and authority
   unchanged. A loopback-provider test checks guidance reaches the wire.
3. `examples/luna_lua_demo/config/scripts/inspect_pagination.lua` and
   `scripts/test_luna_lua_inspector.rb`: consume host metadata; reject absent,
   inconsistent, reversed or cross-line ranges. Keep existing receipt/order,
   conservative hint eligibility and output-budget guards. Real Lua tests, not source labels,
   establish consumption.
4. App/real-Lua/proposal terminal tests: copy a returned range into an actual
   proposal, accept manually, Undo once and assert unchanged disk. Retain
   selected-only disclosure and stale-receipt negative controls.

Strongest failure: a fragment is mistaken for a physical whole line and an
edit consumes an unread/unselected suffix or newline. Guard with paired
prefix/suffix buffers, exact returned-text/range equality and a proposal copied
from a clipped Unicode range. Do not widen the slice if a gate fails.
An additional hostile-review discriminator is a 64-row, 8 KiB control-text
read with a 4,050-byte ASCII path: the new metadata can otherwise tip a formerly
fitting response over `MAX_SAFE_DATA_BYTES`. Return a bounded prefix and prove
that following continuations loses or duplicates no rows.

## Definition of done

- Record a failing focused range test before production changes, then green
  host/provider/Lua and selection/stale-source regressions.
- `crystal tool format --check src spec`; `git diff --check`.
- `make ci ADAMANTINE_BIN=<private>/adamantine-worker` with one private Crystal
  cache, real Lua 5.4 and `ADAMANTINE_LUA_WORKER` set; expect no failures/errors
  or pending/skipped runtime cases.
- Direct private release build/CLI, both `smoke_chat_edit_proposals.rb` modes,
  `smoke_chat_lua.rb`, `smoke_lua_scripts.rb`, `smoke_template_split.rb` and
  `test_luna_lua_inspector.rb`; no provider credentials or paid requests.
- Root review plus a scoped hostile review of ranges, disclosure, budgets and
  proposal authority; Makefile hash unchanged; clean up owned private builds.

## Evidence and next track

The host/App range assertions were red before the new metadata. The encoded-row
guard also had an actual Crystal red: 19 focused examples, two failures for
missing partial paging and the synthetic long-path Result rejection. Both are
green after bounded paging, with every row recovered through continuations.

Executed at the source/input seals in
[the evidence packet](../.landmark/evidence/chat-read-ranges.json):

- Luna Max's full `make ci`: **1,719 examples, zero failures/errors/pending**.
  Root's independent focused authority, lifetime, provider and real-Lua gate:
  **147 examples, zero failures/errors/pending**.
- Fresh private production release and CLI; ordinary and Unicode-selection
  proposal PTYs; Chat-to-Lua, local-Lua and template/split PTYs all passed.
  These exercise manual acceptance/rejection, one Undo and unchanged disk.
- Real-worker inspector: **9 runs, 503 assertions**, no failures/errors/skips.
  Demo/Chat-Lua harness checks: **24 runs, 77 assertions**, all green.
- Formatting, Ruby syntax, locked-dependency (`shards check`) and diff checks
  passed. The user's Makefile hash is unchanged and its edit is excluded from
  the commit.

The first terminal runs exposed two observation defects in the smoke script,
not production range failures. Its strict screen model now normalizes only the
two exact fixture glyphs, with split-byte and unknown-glyph negative controls;
actual provider receipts still use the original Unicode text and columns 9-15.
Rejection checks now wait for a stable post-Escape frame and still require the
candidate to be absent. Root repeated both original terminal commands green.

Scoped hostile verdict: ROBUST. Same-lineage review is correlated; the executed
gates, not model agreement, support this claim. No paid calls, remote CI, native
Linux filesystem run, full pinned-TUI suite or OS/RSS sandbox claim is made.
Four pre-existing debugger `Time.monotonic` warnings remain.

This certificate expires on row construction, coordinate conversion, selection
clipping, provider/Lua consumption, proposal validation or harness changes.
Refresh the affected falsifiers and real-runtime gates after drift; preserve
the source and report IN_PROGRESS if a required gate fails. The next local
track is contextual Chat actions, not implicit workspace-wide access.

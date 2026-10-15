# Reviewed Chat project navigation

Date: 2026-10-15. Status: **VERIFIED locally within the declared boundary**;
design sealed before implementation.
Anchor: `d44cab5`; local branch `codex/chat-project-navigation`.

## Problem and authority

Roadmap item 3 connects the existing bounded editor navigation tools to Chat.
The user authorized local implementation, Luna Max delegation and verification,
not paid calls, remote writes, dependency changes or automatic document edits.
The unrelated Makefile installation change remains untouched and excluded.

Risk: **CAUTION** (new per-turn capability). Rollback: one local feature commit
on the isolated branch; no persistent grant or settings migration is introduced.
The principal failure is treating opening a file as permission to export its
contents, or silently moving a read grant to the newly focused buffer.

## Admitted surface

- Two new explicit, one-send contexts: `ProjectNavigation` and
  `ProjectNavigationRead`. Both require Send review and a frozen canonical
  project identity/epoch. Navigation works with no editor open.
- Navigation exports bounded project-relative path and live-buffer metadata
  through `editor.list_buffers` and `editor.find_files`, and may show files to
  the user through `editor.open_file` and `editor.focus_buffer`.
  All four reuse the existing owner-side handlers and cumulative Chat quotas.
- Navigation attaches **no new editor text**, offers no read/proposal/Lua tool,
  and denies forged read requests in the frontend and scoped owner backend.
  Existing visible conversation history remains part of the separately
  reviewed Send and may include earlier source excerpts; no history erasure
  or automatic source redaction is implied by choosing navigation.
- The separately chosen read context additionally reviews the exact current
  file path, opaque buffer ID and revision. Only bounded reads of that frozen
  buffer are permitted, including its unsaved in-memory content. It grants no
  proposals. Navigation never changes this grant to the newly focused file.
- A read receipt is separate from the active-view receipt used by existing
  selection/proposal/Lua contexts. It remains valid across focus changes, but
  not source edits/ABA, close/reopen, path/root identity loss or turn retirement.
- To read a newly located file, the user selects the read-enabled context and
  reviews that specific file on a subsequent send. No mid-turn permission queue
  or project-wide content grant is introduced.
- Opening/focusing never discards, reloads, saves or replaces unsaved text.
  Normal-mode and commit-time permit/root/path guards remain mandatory.

## Context bridge and rejected surface

Generic `ReadEditor` currently covers both metadata and text. In a Chat
navigation session it is only a host routing prerequisite: the scoped backend
and frontend additionally allowlist request kinds and exact read receipts.
It is not a transferable content grant. Provider schema presence is guidance,
not enforcement. Opening may load disk data and notify the configured LSP,
but that is not model export or an expansion of existing LSP policy.

Existing selected-buffer contexts retain their narrower behavior; their shared
active-view/selection receipt must not be relaxed. Navigation contexts reject
named Lua scripts, proposals, debugger access, raw commands, saves, closes,
discard/reload, arbitrary disk reads and out-of-project access. Existing Chat
Lua and local Lua capabilities remain unchanged. Lua navigation, directory
content grants, recursive search of text and dynamic permission dialogs are
separate potential frontiers, not implied by this implementation.

Cancellation, new conversation, provider replacement, quit, committed root
A-B-A and observed root/symlink loss/retarget retire old sessions. Cancellation
after a navigation commit does not undo the already-visible navigation; it
does fence subsequent commits and results. Unobserved filesystem ABA is not
claimed solved. Existing modal review takes precedence over view-changing
navigation: open/focus return Busy without dismissing the modal. Already
authorized bounded metadata and exact-buffer reads need not pause for a modal.

## Plan and consumer inventory

Inventory: `rg` over `ContextMode`, `tool_context?`, `buffer_tools?`, source
metadata, tool schema/name mapping and Lua grants in `src/adamantine/chat*`.
Generic tool requests/catalog/handlers already exist in `editor_tools.cr` and
`editor_tools_controller.cr`; no generic capability assignments are changed.

1. `chat_submission.cr`, `chat_frontend.cr`, `chat_provider_transport.cr`:
   add validated context shapes, disjoint read/navigation predicates, bounded
   schemas/name mapping and strict typed scope guards. Consumers: submission
   equality/review, transport payload, owner dispatcher and existing Lua paths.
   First falsifier: new context admission fails at the baseline; then verify
   nav-only schemas and forged-read denial, legacy contexts still deny nav.
2. `chat_settings_controller.cr`, new `chat_navigation_controller.cr`, App
   inclusion: frozen project preparation, review/header labels, owner-issued
   navigation/read receipt and guarded shared handler dispatch. Consumers:
   context picker, Send review, lifecycle and transport session factory.
   Guard: focus changes cannot retarget text authority; stale identities deny.
3. New focused navigation specs and deterministic loopback-provider PTY:
   navigate with no read export, preserve dirty buffer identity, separately
   review exact reads and attack stale/cancel/root/modal/traversal boundaries.
4. Root inspects diff, independently runs focused and fresh-release PTY gates;
   full suite, formatting and relevant harnesses pass before local commit.
   Retain source-scoped results, residuals and refresh boundaries in evidence.

## Definition of Done and falsifiers

Commands use a task-owned private cache/config/output directory and unset
`OPENAI_API_KEY`; only loopback transports are used. Expected: zero failures,
errors or pending in full `make ci`, focused Chat/navigation/editor-tools/Lua
specs, a fresh direct release build, CLI help, navigation PTY, existing contextual
actions/proposal/Chat-Lua/local-Lua smokes and inspector/harness gates.
Formatting and `git diff --check` pass. Makefile, shard files and pinned TUI
remain unchanged. Only one heavy Crystal compile runs at a time.

Discriminators: no-file nav admission; path/metadata-only results and wire body;
forged content/proposal/Lua/debug denial; exact approved read after focus moves;
unapproved newly opened file denial; unsaved text preserved; stale edit/undo,
close/reopen and revision rejection; modal no-op; cancellation before a yielding
open commit; root A-B-A; traversal/symlink rejection; per-turn budget and legacy
selection/proposal/Lua regressions. A real release PTY is the fallback to unit
scope assertions, not a claim about paid-provider quality or remote CI.

Official function-calling schema/round-trip documentation refreshed 2026-10-15:
https://developers.openai.com/api/docs/guides/function-calling . The existing
compatible Chat Completions adapter is extended, not migrated or model-upgraded.

Evidence expires after relevant source, dependency, platform, receipt, review,
schema or lifecycle changes. Re-run the corresponding gates; structural fields
or a source seal alone do not prove behavior. Linux CI is not claimed without
an actual remote/native run. Owned temporary outputs are removed at closure.

## Observed verification and review

The final explicitly config-isolated `make ci` passed **1,773 examples, zero
failures/errors/pending**, with the trusted real Lua runtime. Root independently
passed **222 focused examples**, a fresh direct release build and CLI help,
and all eight navigation/contextual-action/proposal/Chat-Lua/local-Lua/split/
inspector runtime checks. Inspector: 9 runs, 503 assertions. Format, dependency,
Ruby harness/syntax, diff and Linux/macOS CI wiring checks passed. Existing
debugger deprecation and Ruby extension warnings remain. Remote CI was not run.

The crossover falsifier caught a navigation draft shadowing subsequent Explain
and legacy Lua preparation; successful captures now replace the old draft and
receipt. Hostile review also caught misleading no-source wording: the dialog
now explicitly distinguishes new editor source from reviewed visible history.
Exact history bytes remain unchanged. Hard-wrapped review prose required
whitespace-insensitive prose assertions, not weaker source/permission checks.

Scoped Adversary verdict: **ROBUST** for this local boundary. Actual owner and
frontend probes deny forged reads, Lua, proposals, debugger access and stale
receipts. The release PTY verifies no source export during navigation and a
separate exact unsaved-buffer read after focus changes, denying the new file.
Cancellation before a yielding open commit leaves no buffer/tab; modal dialogs
remain in place. This does not establish live-model quality, native Linux or
unobserved filesystem ABA. Same-lineage model review is correlated; Root's
source inspection and independent execution supply separate observed checks.
See the [source seals, exact commands and refresh boundaries](../.landmark/evidence/chat-project-navigation.json).

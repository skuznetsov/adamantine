# Contextual Chat actions

Status: VERIFIED locally within the declared boundary (2026-10-15).
Source anchor: `f85a7b3`.

## Goal and authority

Expose discoverable **Explain selection** and **Propose fix for selection**
actions through F1 and the editor's Quick Actions. They prepare an editable
Chat draft and focus the bottom Chat panel; they do not send a provider request.
Explain uses read-only Selection. Propose uses SelectionProposals. The existing
explicit Send review, completion gates and manual inline acceptance remain
authoritative. No whole-file fallback, model call, Lua execution, save or edit
is authorized by preparing an action.

## Design-sealed behavior

- Require a nonempty active-file selection within the existing 16 KiB limit.
  Unavailable actions remain discoverable with an actionable reason and
  recheck availability on invocation. No selection never means whole file.
- Seed a short editable prompt only if the draft is empty. Preserve any
  existing draft verbatim, including its Undo history. Contextual-action
  handlers refuse active Chat/Lua work and unsupported modal states without
  changing the draft or source. F1/Quick Actions additionally refuse entry
  specifically while a Chat proposal candidate is staged or its manual
  preview is open, except for the existing cancellation/preview controls.
  Guard F1 before the ordinary palette transition can close that proposal;
  when the palette binding conflicts with a preview control, delegate to the
  existing preview handler so acceptance, rejection and navigation still work.
  Guard Quick Actions at dispatch, without intercepting remapped modal keys
  such as Escape before the proposal can handle them.
  Existing discovery behavior for unrelated legacy LSP/Lua previews is
  unchanged and outside this contract.
  An active tool-context receipt alone is not a manual proposal: F1 and Quick
  Actions remain usable before a candidate exists, including while Lua runs.
  A staged candidate waiting for provider completion must not steal the
  active Chat turn's cancellation key when the palette binding is remapped.
  If a new candidate arrives while an already-open discovery modal remains
  open at completion, the existing completion gate discards it with a visible
  conflict warning and leaves source/disk unchanged. This slice does not add
  a deferred proposal queue or replace another modal to show the preview.
- A shortcut explicitly chooses its named selection scope and clears any
  previously selected named Lua script. Lua remains an additional explicit
  choice through the existing catalog and reviewed grant. A plain context
  chooser selection also clears the old script; changing scope cannot silently
  upgrade its effective capabilities. The dedicated `+ Lua` chooser is an
  explicit script-selection path.
- Bind the prepared action to the source view, buffer/revision, project/path,
  selection range and monotonic selection epoch present at invocation.
  Draft editing is allowed. Source/view/root/selection drift, including ABA,
  must refuse Send without losing the draft or silently recapturing a different
  fragment. Re-running an action or explicitly selecting Chat context can
  establish a new preparation. No new edit/read capability is minted here.
- Show a bounded local context summary (scope, project-relative file/range,
  selected script or None, and unavailable/stale state). It is advisory, never
  an authorization receipt. None displays no new path/range/source. Existing
  disclosed history is not erased by None. Clip safely in small terminals.
  The compact range uses exactly the Send-review/protocol convention:
  1-based lines, 0-based Unicode codepoint columns, exclusive end. It is not a
  byte offset, terminal-cell coordinate or a new editor access range.
  Escape terminal controls and invisible/bidirectional formatting characters;
  do not read or copy source text while painting the summary.
- Successful submission resets one-turn preparation and script selection as
  before. Cancelled Send review keeps the draft and its binding. New
  conversation clears the pending action binding and selected script.
  Explicit context changes replace the binding without inheriting its authority.

Rejected: automatic Send/accept/save, implicit whole-file permission,
workspace reads/navigation, raw Lua eval, autorun, debugger authority and paid
requests. Guard-only future: project navigation, debugger assistance and Lua-2.

## Risk and bounded implementation plan

Risk: CAUTION (UI intent crosses selection/disclosure/Send lifetime boundaries).
Rollback: one atomic feature commit on `codex/chat-context-actions`.
Preserve the user-owned dirty Makefile byte-for-byte and exclude it from commit.
No dependencies, persistence schema, provider protocol or installed binary change.

Consumer inventory: inspect Chat routing in `app.cr`,
`chat_settings_controller.cr`, `chat_lua_controller.cr`, `command_palette.cr`,
`input_router.cr`, and their command/context-menu metadata producers. Shared
context capture and the existing selected-scope receipts remain the backend.

1. Add failing App/UI tests for no-send preparation, preserved draft, exact
   selection scope and action-time drift before changing production code.
2. Extend existing command/context routing and minimal owner-side preparation
   state; propagate availability and reset hooks to all enumerated consumers.
3. Add bounded truthful context/script rendering, including None and tiny
   viewports. Exercise keyboard discovery and the real Send-review path in PTY.
4. Run focused plus full gates, attack stale/ABA/sibling-view and modal cases,
   record scoped evidence and commit only after green checks.

Strongest failure: a convenient shortcut sends a later or different selection,
or carries stale Lua/whole-file authority. Guards compare action-time source
identity before opening/approving Send review; tests inspect actual requests,
absence of requests before approval, unchanged source/disk, stale refusals and
explicit re-preparation. Existing range, proposal, one-Undo and no-autosave
regressions must remain green.
An additional route guard exercises actual F1 under a pending Chat preview,
not only the shortcut handler: discovery itself must not discard the preview.
Remapping Quick Actions to Escape must not prevent manual rejection.
Remapping the command palette to Escape or Enter must preserve preview
rejection or acceptance; its early discovery guard must not steal modal input.

## Definition of done

- Red/green App/context/palette/render tests, then relevant broader authority,
  selection, provider, Lua and lifetime regressions.
- `crystal tool format --check src spec`; `git diff --check`.
- `make ci ADAMANTINE_BIN=<private>/adamantine-worker` with a private Crystal
  cache and real Lua 5.4 library/worker; no runtime test silently skipped.
- Private production release and `--help`; keyless loopback PTY for contextual
  actions plus both existing proposal modes, Chat-Lua and local-Lua checks.
- Root source/test review and scoped hostile review; protected Makefile hash
  unchanged; exact feature staging; owned temporary builds cleaned afterward.

Expected: all executed gates green, no new provider request before explicit
review approval, no stale-source submission, no source/disk mutation from
preparation. Remote Linux/macOS CI and real paid-model behavior are not claimed.

Evidence decays on action routing, context capture/preparation, lifetime/reset,
Lua grant, Send-review or panel rendering changes. Refresh affected falsifiers
and runtime gates before reusing the local certificate. A required failing or
skipped gate leaves the corresponding capability IN_PROGRESS.

## Executed verification

Luna Max's full private `make ci` passed 1,752 examples with no failures,
errors or pending tests and real Lua enabled. Root independently passed 270
focused examples, a fresh production release/CLI, the new contextual-action
PTY, both proposal PTYs, real Chat-Lua/local-Lua and template/split PTYs,
and the 9-run/503-assertion real-worker inspector. The unchanged Chat-Lua PTY
now confirms F1 remains usable during a live Lua child, first Escape closes
the palette and second Escape cancels and reaps the child.

Scoped hostile review: ROBUST, supported by those executable checks. This is
local macOS evidence, not remote CI, native Linux execution, live-model quality
or a full pinned-TUI green claim. The protected user Makefile was preserved
and excluded. See [the source seals, commands and refresh boundaries](../.landmark/evidence/chat-context-actions.json).

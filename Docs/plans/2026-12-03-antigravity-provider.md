# Antigravity CLI as a third Assistant provider — Implementation Plan

**Date:** 2026-12-03
**Status:** Draft for review. Nothing implemented.
**Evidence:** live ACP probe of `agy` 1.5.23 on 2026-12-03 (scratch library and workspace; scripts and wire logs were kept in the session scratchpad, so re-run the Phase 0 checks rather than relying on them).
**Related:**
- [Assistant chat sidebar design](../specs/2026-07-04-assistant-chat-sidebar-design.md) (§4.1 provider protocol and process mechanics)
- [Codex app-server design](../specs/2026-07-06-codex-app-server-phase3b-design.md) (the closest precedent)
- [Codex model autodiscovery](../specs/2026-07-10-codex-model-autodiscovery-design.md)
- [Provider installation and updates](../specs/2026-10-02-provider-installation-and-updates-design.md)
- [Runtime architecture options](../specs/2026-07-23-assistant-runtime-architecture-options.md)
- [Scheduled jobs design](../specs/2026-07-16-scheduled-jobs-design.md)
- [User-tools opt-in](2026-07-15-assistant-user-tools-opt-in.md)

## Contract

Add Google Antigravity CLI (`agy`) as a third Assistant provider beside Claude Code and Codex, for Home and reader conversations. Drive it through its Agent Client Protocol server (`agy acp`, JSON-RPC 2.0 over stdio, ACP protocol version 1), not headless `agy -p`: headless stream-JSON has no approval round-trip (control messages end the session with exit 2; tools that need approval are soft-denied) and accepts text blocks only.

Boundaries:

- Launch only the official, unmodified `agy` binary through its documented ACP interface. The Antigravity FAQ explicitly permits wrapping the harness in a third-party UI via ACP; it forbids reusing its OAuth tokens or using it as a raw model proxy. Rubien never reads Antigravity credentials.
- Shared installation, like the other providers: Rubien uses the user's `agy`, signs in through Antigravity's own flows, and never installs a private copy.
- Default posture matches the other providers: Rubien's MCP server available, the user's own Antigravity MCP servers, plugins, skills, and settings not loaded, approvals for writes and commands.
- Web search is always on for this provider; there is no per-conversation web toggle. Product decision 2026-12-03: turning web off is almost never needed in practice, and Antigravity's `search_web` cannot be gated without a custom agent (see probe evidence). Claude and Codex keep their toggles.
- Hidden behind a preference until Phase 3 is complete, so partial phases can merge without exposing a half-built provider.
- No downgrade support. Data written once Antigravity exists (attribution entries, conversations, scheduled jobs) does not need to stay readable by Rubien builds that predate it. Product decision 2026-12-03: there is no downgrade path in practice.
- Mac first. Keep the ACP protocol layer pure Foundation so the portable Assistant subset still compiles on Linux.

## Probe evidence (agy 1.5.23)

Verified live with a scratch Rubien library (one reference) and a throwaway workspace:

| Concern | Finding |
| --- | --- |
| Handshake | `initialize` advertises `loadSession`, image and embedded-context prompts, session `load`/`resume`/`list`/`close`/`fork`, auth methods `oauth-personal`, `oauth-business`, `gemini-api-key`, `agent-platform`, and `_meta.antigravity.systemPrompt.append: true`. |
| Session setup | `session/new` returns `sessionId`, `modes` (`default`, `accept-edits`, `auto`, `plan`), `models`, `configOptions` (`model`, `thought_level`, `mode`), and `_meta.antigravity.tier`. No model call; it does persist an empty conversation. |
| Seed | `_meta.antigravity.systemPrompt.append` (string) on `session/new` was obeyed and persisted through `session/load` without being resent. Undocumented: found from the binary's validation messages (`missing 'append' key`, `'append' key must be a string`). |
| Rubien MCP | ACP `mcpServers` on `session/new` (stdio; `env` is `[{name, value}]`) loaded the full catalog. Calls appear as `tool_call` named `mcp_rubien_rubien_<tool>`, `kind: other`; completed updates carry `content` and `rawOutput` with the tool's text result. |
| Approvals | `session/request_permission` with options `allow` (`allow_once`) and `deny` (`reject_once`) only. Rubien MCP tools and `run_command` ask; a denial ends the turn `end_turn` with **no assistant text**; the failed tool update carries a readable reason (`user denied permission to run command…`). |
| Completion | `session/prompt` returns `stopReason` (`end_turn`, `cancelled`) and `usage` (`inputTokens`, `outputTokens`, `cachedReadTokens`, `cachedWriteTokens`, `thoughtTokens`, `totalTokens`). `usage_update` notifications report context use. |
| Cancel | `session/cancel` produced `stopReason: cancelled` promptly with partial text intact. |
| Attachments | An `image` block (PNG) and an embedded `resource` block (markdown text) were both read correctly. |
| Resume | `session/load` in a new process replayed history as one `user_message_chunk` / `agent_message_chunk` per message plus `tool_call` entries (no message IDs). **Model and thinking level reset to the user's defaults after load**; `session/set_config_option` re-applies them. `session/list` returns id, cwd, title, `updatedAt`. |
| Isolation | `--gemini-dir <dir>` keeps sign-in (keyring) while moving global MCP config, agents, settings, and conversation storage into `<dir>`. A planted global server loaded from the scratch dir. `--app-data-dir` must be relative. A workspace `.agents/mcp_config.json` did not load (probably workspace trust). |
| Web | The ACP tool surface has `search_web` and no page reader; fetches otherwise go through `run_command` (`curl`), which asks. **`search_web` runs without a permission prompt and ignores `read_url(*)` deny rules.** |
| Web off (not used; see Contract) | A custom agent (`<gemini-dir>/config/agents/<name>/agent.md`, selected with `agy acp --agent <name>`) with a `tools:` allowlist removes `search_web`. Listing MCP tools (or `call_mcp_tool`) in `tools:` fails with `not found in registry`, **reported as assistant text with `end_turn`**. Declaring the Rubien server in the agent's own `mcpServers` frontmatter works; calls then arrive as `call_mcp_tool {ServerName, ToolName, Arguments}` with `kind: execute`. |
| Default tools | `read_file`, `run_command`, `write_file`, `edit_file`, `search_web`, `ask_question`, `manage_task`, `update_steps`, `send_message`, `schedule`, `invoke_subagent`, `define_subagent`, `manage_subagents`, `run_workflow`, `swarm`, `call_mcp_tool`, `list_resources`, `read_resource`. `manage_task`, `list_resources`, `read_resource` stay present under an allowlist. |
| Models | Gemini 4 Neon/Carbon/Hydrogen, orchestrator variants, and Claude Opus/Sonnet 5.5 through Antigravity; thinking levels `low`, `medium`, `high`, `xhigh` (label "Extra"). |
| Updates | `agy` self-updates in the background; its lock and debounce marker live under `<gemini-dir>/antigravity-cli/updater/`, and `AGY_CLI_DISABLE_AUTO_UPDATE=true` opts out. Official installer: `curl -fsSL https://antigravity.google/cli/install.sh | bash` into `~/.local/bin/agy`. Releases ship almost daily (1.5.21–1.5.23 in three days). The updater checks at most every 15 minutes, calls an undocumented Cloud Run service, keeps the replaced binary as `agy.<n>.old`, and writes its result to `antigravity-cli/updater/update_status.json`. `agy update` takes no flags, so there is no check-only mode. The public changelog's first `## x.y.z` heading named the installed version. |

## Design decisions

1. **One Rubien-owned Antigravity home.** Every Rubien-launched `agy acp` gets `--gemini-dir <Rubien Application Support>/ProviderData/antigravity`. Rubien creates the directory and Antigravity populates it; Rubien conversations stay there, out of the user's `/resume` list. Sign-in is shared through the keyring.
2. **Use Antigravity's default agent.** Attach the Rubien MCP server through ACP `mcpServers` on `session/new` (full or `--read-only` catalog, `RUBIEN_LIBRARY_ROOT`, the app-presentation environment entry), exactly as the live probe did. No generated agent files: the custom-agent route was only needed to remove `search_web`, and it adds undocumented frontmatter MCP, a second MCP call shape, and configuration errors that arrive as assistant text. Keep it in reserve for one case: if Phase 0 shows `schedule`, `swarm`, `send_message`, `run_workflow`, or the subagent tools create work that outlives the turn without asking, a single `rubien` agent with a `tools:` allowlist (including `search_web`) trims them.
3. **Seed via `_meta.antigravity.systemPrompt.append`** on `session/new`. It persists in the conversation; editing the Settings prompt affects new conversations only. If a release drops the key, fall back to a first-turn context block and show a notice in debug builds.
4. **Normalize tool identities in the adapter.** `AssistantToolApprovalPolicy.bareRubienToolName` and `ChatPaperPresentation.isPresentationTool` only recognize `mcp__rubien__X`, `rubien/X`, and bare `rubien_X`. The adapter maps both Antigravity shapes, `mcp_rubien_rubien_X` and `call_mcp_tool {ServerName: "rubien", ToolName: X}`, to `rubien/X` before emitting events. Existing controller policy then works unchanged: silent reads and the presentation tool are auto-allowed without a card, writes raise cards, and unknown Rubien tools are denied. Antigravity's own read built-ins (per its docs, only out-of-workspace `read_file` is expected to ask; not observed in the probe) get an entry beside Claude's `silentReadBuiltins` only if Phase 0 shows they prompt. Optimization if the auto-answer round trip is visible: `permissions.allow` rules (`mcp(rubien/<tool>)`) in the Rubien home's `settings.json`.
5. **One posture per Rubien home.** `--gemini-dir` is a process flag, and with web always on and user tools unsupported (decision 6) nothing changes it mid-conversation, so v1 has no posture restarts. Reattaching a session in a new process uses `session/resume` (falling back to `session/load`) and re-applies model and thinking level.
6. **User tools opt-in is unsupported for Antigravity in v1.** Honoring it means the user's `~/.gemini` home, which splits conversation storage: a conversation could not move between postures. The descriptor reports the capability as unavailable and the UI hides the toggle for this provider.
7. **Updates work like the Claude and Codex native installs.** As the [installation design](../specs/2026-10-02-provider-installation-and-updates-design.md) requires, `agy`'s own background updater stays on and Rubien runs no automatic-install loop of its own. Rubien adds the same two pieces it has for the other providers:
   - **Release check and notice.** A new `ProviderReleaseSource` reads the first `## x.y.z` heading of the public changelog at `https://raw.githubusercontent.com/google-antigravity/antigravity-cli/refs/heads/main/CHANGELOG.md`. On 2026-12-03 its top entry was 1.5.23, matching the installed build. Rubien does not call the updater's undocumented Cloud Run service. The changelog can list a version before the rollout reaches `agy update`, so an update that finds nothing newer is a no-op, which the design already requires.
   - **Update now.** A native maintenance plan runs `agy update` for a verified `~/.local/bin/agy`. Any other install location gets instructions only.

   One wrinkle is specific to Antigravity. The updater's lock and 15-minute debounce live under the gemini dir, so Rubien's home and the user's `~/.gemini` run two uncoordinated updaters against one `~/.local/bin/agy`. Phase 0 item 7 checks whether concurrent updates are safe. If they aren't, set `AGY_CLI_DISABLE_AUTO_UPDATE=true` for Rubien's processes only. The notice and Update now still cover anyone who uses `agy` only through Rubien.

8. **Process model gated on Phase 0 measurement.** Start with one `agy acp` per chat controller, spawned on first turn and reaped on idle or close, like ACP editors do. Move to one shared process (ACP multiplexes sessions) only if measured memory or startup cost demands it.
9. **No OS sandbox picker.** `agy --sandbox` is a terminal sandbox with different semantics from Codex's read-only/workspace-write modes; the descriptor reports no sandbox support in v1.
10. **Capabilities live in the descriptor, not in `== .codex` checks.** Add descriptor flags for discovered models, web toggle, user-tools opt-in, sandbox, and whether a model change forces a new conversation. Antigravity discovers models (like Codex) but switches them live through `session/set_config_option` (like Claude). The controller's Codex-only model-discovery branches become descriptor-driven, and `availableModels() -> CodexCatalog?` gets a provider-neutral catalog type (a rename plus typealias keeps Codex call sites stable).
11. **A small JSON-RPC connection of its own.** Codex's request correlation lives inside the private `CodexRuntimeBroker` and is entangled with thread leases, so it is not reused. A portable ACP codec (framing, classification, typed subset, tool-name normalization) sits beside `CodexAppServerProtocol.swift`; a Mac-gated connection on top of `SpawnedAgentProcess` handles request ids, timeouts, and inbound requests.

## ACP → Rubien mapping

| ACP | Rubien |
| --- | --- |
| `session/new` result `sessionId` | `.sessionStarted` once per conversation (stable; does not rotate like Claude's), published through `identityObserver.sessionStarted` before the event is yielded; close the observer only after the turn has retired |
| `configOptions.model.currentValue` after apply | `.modelResolved` |
| `agent_message_chunk` text | `.assistantDelta`; accumulate and emit `.assistantMessageCompleted` when a tool call starts after text and at turn end |
| `agent_thought_chunk` | ignored in v1 |
| `tool_call` / `tool_call_update` | `.toolUseStarted(name, detail: title)` / `.toolUseCompleted(name)`. Rubien tools arrive as `mcp_rubien_rubien_<tool>` (strip `mcp_rubien_`); also accept the lazy-call shape `call_mcp_tool {ServerName, ToolName, Arguments}`, which the default agent can use too |
| completed `rubien_*` presentation tool | `.paperPresentation` from `rawOutput`, using the same recognizer as the other providers |
| `session/request_permission` | `.approvalRequested(id: JSON-RPC id, toolName, summary: title)`; `respondToApproval` answers with `allow` or `deny`; "allow for conversation" stays in-app and auto-answers repeats |
| failed tool after Rubien's deny | `.toolDenied(name, reason)` from the update's text, so the transcript explains the empty turn |
| prompt result `stopReason` | `end_turn` → succeeded; `cancelled` → interrupted; `max_tokens`, `max_turn_requests`, `refusal` → failed plus a notice |
| prompt result `usage` | `AgentUsage` (`cachedWriteTokens` → cache creation; no cost) |
| JSON-RPC error `-32000` | signed-out notice and availability flips to unauthenticated |
| assistant text starting `⚠ failed to construct executor` | failed outcome and a configuration notice (seen only with agent files; kept as a defensive check) |
| `session/cancel` | `cancel()`; `shutdown()` closes stdin, then bounded terminate |
| identity for durable capture | `providerItemID` = ACP `toolCallId` for tool events; a synthesized per-segment id for assistant text, advanced when a tool call interrupts the text (the recorder starts a new entry when the id changes) |

## Phase 0 — Close the remaining contract gaps (no app code)

Run with a scratch library, workspace, and gemini dir, on a cheap model:

1. Autonomy tools under the default agent: do `schedule`, `swarm`, `send_message`, `run_workflow`, and the subagent tools ask for permission, and can their work outlive the turn or the process? The answer decides whether decision 2's reserve agent is needed.
2. `session/resume` in a fresh process: history kept, seed kept, config reset or not; compare with `load`.
3. Lazy MCP calls: whether the default agent ever routes Rubien tools through `call_mcp_tool`, and that both shapes reach the same approval and presentation paths.
4. Cost of a process: RSS and time to first `session/new` for one `agy acp`, and for three sessions in one process versus three processes. Feeds decision 8.
5. Which Antigravity tools raise permission requests in the default agent and default mode (expected: Rubien MCP tools, `run_command`, `write_file`/`edit_file`, out-of-workspace `read_file`). Optional: whether `permissions.allow` with `mcp(rubien/<tool>)` in the Rubien home suppresses read-tool prompts.
6. Presentation tool: a paper-card call's `rawOutput` matches what the existing recognizer expects.
7. Updater behavior under `--gemini-dir`: whether `agy acp` runs the background updater from Rubien's home, where its lock lives, whether two homes can replace `~/.local/bin/agy` concurrently without damage, and that `AGY_CLI_DISABLE_AUTO_UPDATE=true` stops it. Also check that `agy update` exits cleanly with no TTY, and that its output and exit code distinguish "updated" from "already current". Feeds decision 7.
8. Sign-in from a GUI-spawned process: ACP `authenticate` with `oauth-personal` opens the browser and completes. Needs a signed-out account or machine; otherwise document Terminal sign-in as the fallback.
9. Behavior when the binary is replaced while an `agy acp` process is alive (the updater renames the old binary to `agy.<n>.old`).

Record results in this plan before Phase 2 starts. Phase 1 does not depend on Phase 0 and can start first.

Delivery: each phase lands as one or more green commits. Before committing non-trivial work, ask whether to run the independent review and `/simplify` sweep (repository rule).

## Phase 1 — Provider identity and the two-provider audit

A code audit found about 24 two-way sites in ProviderManagement and about 12 in views and the controller. Each one compiles with a third case and silently treats "not Codex" as Claude: Antigravity would get Claude's installer, sign-in arguments, singleton, binary-path preference, and setup card. Phase 1 makes the compiler flag them all, and gives Antigravity explicit "unsupported" answers until Phases 2–3 fill them in.

Files:

- `Sources/RubienCore/Models/ScheduledJob.swift`: `ScheduledJobProvider.antigravity` (raw `"antigravity"`), `knownCases`, `isSupported`, and a new `isSchedulable` (Claude and Codex until Phase 4). `ScheduledJobDatabase.swift` validation uses `isSchedulable`. No migration: provider columns are free text with a non-empty check.
- `Sources/Rubien/Assistant/AgentProvider.swift`, `AssistantModelOptions.swift` (both portable): the kind, `storedProvider`/`init`, and the descriptor with capability flags (decision 10).
- `Sources/Rubien/Assistant/ReaderChatSession.swift`: factory and `defaultsProvider` switches. Antigravity returns no provider until Phase 2.
- `Sources/Rubien/RubienPreferences.swift`: `assistant.antigravity.binaryPath`, `.model`, `.effort`, and the hidden `assistant.antigravity.enabled` gate.
- `Sources/Rubien/Assistant/AssistantSessionAttributionStore.swift`: no change. Antigravity entries go into the existing file through the new `AgentProviderKind` case. An older build can't decode that file, which is acceptable under the no-downgrade boundary.
- ProviderManagement, to exhaustive switches or one per-provider setup-facts table:
  - `ProviderInstallation.swift:7-29`
  - `ProviderSetupStore.swift:214`
  - `ProviderSetupModel.swift:11, 70, 163, 274, 378-381`
  - `ProviderUpdateModel.swift:9, 40`
  - `ProviderUpdateActionModel.swift:18, 62` (also remove the `ProviderReleaseSource.source(...)!` force-unwrap at `:297`)
  - `ProviderMaintenancePlan.swift:115-139` (Antigravity gets no plan until Phase 3)
  - `ProviderUpdateScheduler.swift:39-41`
- Views and app:
  - `ProviderSetupCard.swift:125-126, 148-154`
  - `ProviderUpdatesView.swift:187-195`
  - `RubienApp.swift:205, 211`
  - `RubienSettingsView.swift:713, 779-792, 811-833, 850-851`
  - `ChatSidebarView.swift:1507-1510`: picker built from enabled kinds
  - `ChatSessionController.swift:2742-2769`: model-change and remembered-pick behavior from descriptor flags
- CLI parity for the value `isSupported` now accepts: `RubienCLI.swift:1573` error text for `assistant-conversations list --provider`, `Docs/CLI-Reference.md`, `RubienCLITests`. `jobs --provider antigravity` parses but is rejected by `isSchedulable` until Phase 4.
- `Tests/RubienTests/ProviderUpdateTests.swift`, `AssistantModelOptionsTests.swift`, and a Core test for the new provider value.

Implement:

1. Add the case and descriptor (display name "Antigravity"; discovered models; efforts Low/Medium/High/Extra mapped to `low`…`xhigh`; no sandbox; no user-tools opt-in; no web toggle; live model switch).
2. Convert the listed sites; the Antigravity arms return explicit unsupported/nil values for now.
3. Hide Antigravity from pickers, Settings, and scheduled-job choices while the gate is off.
4. No behavior change for Claude or Codex.

Checkpoint: build; focused Core and app tests; a grep for `== .codex ?`, `== .claude ?`, and `if .* == .codex` in the listed files shows only Codex-scoped branches.

## Phase 2 — ACP client and AntigravityProvider (interactive)

Files:

- `Sources/Rubien/Assistant/ACPProtocol.swift` (new, portable): framing, inbound classification, typed subset, update decoding, tool-identity normalization
- `Sources/Rubien/Assistant/ACPConnection.swift` (new, `#if os(macOS)`): request correlation, timeouts, inbound agent→client requests over `SpawnedAgentProcess`
- `Sources/Rubien/Assistant/AntigravityProvider.swift` (new, `#if os(macOS)`)
- `Sources/Rubien/Assistant/ReaderChatSession.swift`: `AssistantProviderFactory.make` case
- `Sources/Rubien/Assistant/MCPContentChannel.swift`: ACP-shaped server entry (`env` as `[{name, value}]`) built from `serverConfiguration(readOnly:)`, keeping `RUBIEN_APP_PRESENTATION`
- `Sources/Rubien/Assistant/AssistantToolApprovalPolicy.swift`: Antigravity read built-ins, only if Phase 0 item 5 needs them
- `Sources/Rubien/Assistant/ChatSessionController.swift`: descriptor-driven catalog refresh and live model switch (decision 10)
- `Sources/Rubien/Assistant/AgentProvider.swift`, `CodexModelCatalog.swift`: provider-neutral model catalog type (decision 10)
- `Tests/RubienTests/ACPProtocolTests.swift` (new), `Tests/RubienTests/AntigravityProviderTests.swift` (new)
- `Tests/RubienTests/Fixtures/fake-agy-acp.py` (new): long-lived fake configured by a JSON file in the turn's cwd, following `fake-codex-app-server.py`
- `Tests/RubienTests/Fixtures/agy-*.ndjson` (new): sanitized wire transcripts from Phase 0 (basic turn, approval allow/deny, cancel, load replay)

Implement:

1. A pure-Foundation ACP layer: line-delimited JSON-RPC framing, request/response correlation, inbound agent→client requests, notifications, and typed decoding of the subset Rubien uses. Unknown fields and update kinds are ignored, not fatal.
2. The Rubien Antigravity home: create the directory before launch; Antigravity populates it. Write a `settings.json` only if decision 4's optimization is adopted.
3. `AntigravityProvider`: process lifecycle (decision 8), `initialize`, `session/new` with seed and the Rubien MCP server, `session/set_config_option` for model and thinking level on every new or reattached session, prompt blocks for text, images, and markdown/txt attachments, the event mapping above, approvals, cancel, shutdown, and the minimal environment (plus `AGY_CLI_DISABLE_AUTO_UPDATE` only if decision 7 calls for it). Create the ACP session on the first sent turn, not when the sidebar opens.
4. Availability: resolve the binary, `agy --version`, treat installed as authenticated until a turn reports `-32000` (as Claude does).
5. Model catalog from `configOptions` (models and thinking levels), cached per binary version.

Tests: decoder and mapper tests from recorded ACP transcripts (sanitized fixtures copied from Phase 0 runs); provider tests against a fake `agy` that replays canned ACP exchanges; both MCP call shapes; config re-apply after reattach; denial producing `.toolDenied`; executor-error text producing a failed outcome; cancel.

Checkpoint: build, focused tests, then a live interactive smoke in a preview build with a scratch library.

## Phase 3 — Setup, settings, and pickers

Files:

- `Sources/Rubien/Assistant/ProviderManagement/ProviderInstallation.swift`: Antigravity setup facts (binary `agy`; installer `https://antigravity.google/cli/install.sh`, run with `/bin/bash`; candidates `~/.local/bin`, then Homebrew prefixes; native root; path hint)
- `ProviderSetupStore.swift`: installer redirect hosts for `antigravity.google`
- `ProviderSetupModel.swift`: install verification, sign-in route, availability probe through `AntigravityProvider`, quit-time sign-in cleanup
- `ProviderRelease.swift`: the changelog release source and its version parser (decision 7)
- `ProviderMaintenancePlan.swift`, `ProviderUpdateScheduler.swift`, `ProviderUpdateModel.swift`, `ProviderUpdateActionModel.swift`: a native `agy update` plan with the same ownership checks as Claude's, and Antigravity included in the scheduled checks
- `Sources/Rubien/Assistant/SpawnedAgentProcess.swift`: `AgentAuthProbe` stays Claude/Codex; Antigravity availability is version-only (decision in Phase 2, item 4)
- `Sources/Rubien/Views/ProviderSetupCard.swift`, `RubienSettingsView.swift`, `ChatSidebarView.swift` (setup copy at `:810-830`, picker, model/effort menus)
- `Tests/RubienTests/ProviderSetupTests.swift`, `ProviderUpdateTests.swift`

Implement:

1. Discovery, path hint, and executable override (its own preference key).
2. Official installer card (`curl -fsSL https://antigravity.google/cli/install.sh | bash`), shown and executed the same way as the other native installers, verified with `agy --version`.
3. Sign-in: ACP `authenticate` with `oauth-personal` if Phase 0 item 8 passes; otherwise a Terminal instruction (run `agy` and choose Google sign-in) plus Recheck.
4. Updates per decision 7: installed version, "Updates managed by Antigravity", release notice, and Update now, matching the Claude and Codex cards.
5. Provider picker, Settings defaults, and model/effort menus fed by the descriptor and catalog; hide the web, user-tools, and sandbox controls for Antigravity.
6. Remove the hidden preference gate once the smoke matrix passes.

Checkpoint: UI checks in a preview build (`scripts/preview-app.sh`) covering setup states, picker, and a full chat.

## Phase 4 — History and scheduled jobs

Implement:

1. Provider History: `recentSessionsResult` from `session/list` (cwd = workspace); `sessionTranscriptResult` from `session/load` replay into `ChatRenderMessage`s; `ReferenceAttribution` from the arguments of replayed Rubien tool calls (either shape, after normalization). Content search stays unsupported (default empty) unless replay-based search proves cheap.
2. Scheduled jobs:
   - Rubien server with `--read-only`; every permission request denied, so writes and commands cannot run; `AgentExecutionMode.scheduled` honored; web search stays on, consistent with the Contract.
   - Fail closed like Codex: before the run, confirm the Rubien home has no MCP configuration of its own (`config/mcp_config.json` absent or empty) and no user plugins. Otherwise throw `isolationUnavailable`, with its message made provider-neutral.
   - If Phase 0 item 1 found unapproved background tools, scheduled runs use the reserve agent.
   - Add Antigravity to `isSchedulable`, and hide the job editor's web control for it.
3. CLI and MCP parity for scheduling:
   - `MCPAppSchedulingToolCatalog.swift:44-48` provider enum.
   - `RubienCLI.swift`: `jobs create/update --provider` help and errors.
   - `Docs/CLI-Reference.md` jobs section (`:1098-1170`) and `RubienCLITests`.
   - The npm MCP server has no provider surface, so it needs no change.

Files: `ChatSessionController.swift` (History and import), `AntigravityProvider.swift`, `ScheduledJobRunner.swift`, `ScheduledJobsView.swift`, `ScheduledJob.swift`, `AgentProvider.swift` (error text), `MCPAppSchedulingToolCatalog.swift`, `RubienCLI.swift`, `Docs/CLI-Reference.md`, and tests (`ScheduledJobRunnerTests`, `RubienCLITests`, `AntigravityProviderTests`).

Checkpoint: focused tests; one live scheduled run against a scratch library.

## Verification matrix (before enabling by default)

- Fresh conversation: seed obeyed, Rubien read tools run without cards, a write tool raises a card, allow and deny both render correctly.
- Reattach in a new process (relaunch or idle reap): history intact, seed still obeyed, model and thinking level re-applied.
- Attachments: image and markdown in one turn.
- Stop during streaming; window close during a turn; app quit with live `agy acp` processes (no orphans).
- Resume after relaunch; History lists Antigravity conversations with titles.
- Signed out: clear notice and Sign in path; not installed: setup card.
- Claude and Codex unchanged (existing focused suites green).
- Linux build of the portable subset still compiles.

## Risks

- **Undocumented surface.** The seed `_meta` key and `--gemini-dir` are not in the published docs and could change in any of the near-daily releases. Mitigation: a launch-time capability check (`initialize` advertises `systemPrompt.append`), Phase 0 re-verification on each Rubien release, and graceful fallbacks.
- **Silent configuration failures** arrive as assistant text (seen with agent files); the mapper should still detect the `failed to construct executor` prefix defensively.
- **Quota.** Turns spend the user's Antigravity quota or AI credits; Rubien should not add background model calls (no auth probe turns, no catalog turns).
- **Persisted empty conversations.** `session/new` writes a conversation even without a prompt; create sessions only when a turn is sent.

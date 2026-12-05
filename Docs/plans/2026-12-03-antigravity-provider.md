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
| Updates | `agy` self-updates in the background; its lock and debounce marker live under `<gemini-dir>/antigravity-cli/updater/`, and `AGY_CLI_DISABLE_AUTO_UPDATE=true` opts out. Official installer: `curl -fsSL https://antigravity.google/cli/install.sh | bash` into `~/.local/bin/agy`. Releases ship almost daily (1.5.21–1.5.23 in three days). The updater checks at most every 15 minutes, calls an undocumented Cloud Run service, keeps the replaced binary as `agy.<n>.old`, and writes its result to `antigravity-cli/updater/update_status.json`. `agy update` takes no flags, so there is no check-only mode. The public changelog's first `## x.y.z` heading named the installed version. Phase 0: the background updater runs only from the interactive CLI, never inside `agy acp`. |

## Design decisions

1. **One Rubien-owned Antigravity home.** Every Rubien-launched `agy acp` gets `--gemini-dir <Rubien Application Support>/ProviderData/antigravity`. Rubien creates the directory and Antigravity populates it; Rubien conversations stay there, out of the user's `/resume` list. Sign-in is shared through the keyring.
2. **Use Antigravity's default agent, with an allowlist that Rubien enforces.** Attach the Rubien MCP server through ACP `mcpServers` on `session/new`, exactly as the live probe did: full or `--read-only` catalog, `RUBIEN_LIBRARY_ROOT`, and the app-presentation environment entry. Servers attached this way load eagerly, so the model sees every Rubien tool's full schema.
   - **The problem.** Phase 0 found that `schedule`, the subagent tools and `swarm` run without asking, and that a daemon cron keeps acting after the turn ends.
   - **The allowlist.** The adapter allows only these tool names: Rubien's own tools, plus `read_file`, `write_file`, `edit_file`, `run_command`, `search_web`, `manage_task` and `update_steps`.
   - **Enforcement.** On the first `tool_call` with any other name, the adapter sends `session/cancel` and the turn ends as interrupted, with a notice naming the tool.
   - **Verified in Phase 0.** A cancel sent on first sight of `schedule` or `invoke_subagent` stopped both before they took effect. Antigravity cancels with `kill_background_tasks=true`, and the turn ended `cancelled`.
   - **Fail-closed.** A tool added by a future release is cancelled until it has been reviewed. `ask_question` stays off the list until Phase 2 checks what it does over ACP.
   - **The seed** tells the model not to schedule, delegate or use subagents, so that cancellations stay rare.
   - **The reserve option** is a generated `rubien` custom agent whose `tools:` allowlist removes these tools at the source. Phase 0 verified it too. Use it only if cancelled turns turn out to be common in practice. Its cost is real: Rubien tools then arrive lazily through `call_mcp_tool` (`kind: execute`) instead of with eager schemas, and Rubien must generate one agent file per library and posture.
3. **Seed via `_meta.antigravity.systemPrompt.append`** on `session/new`. It persists in the conversation; editing the Settings prompt affects new conversations only. If a release drops the key, fall back to a first-turn context block and show a notice in debug builds.
4. **Normalize tool identities in the adapter.** `AssistantToolApprovalPolicy.bareRubienToolName` and `ChatPaperPresentation.isPresentationTool` only recognize `mcp__rubien__X`, `rubien/X`, and bare `rubien_X`. The adapter maps both Antigravity shapes, `mcp_rubien_rubien_X` and `call_mcp_tool {ServerName: "rubien", ToolName: X}`, to `rubien/X` before emitting events. Existing controller policy then works unchanged: silent reads and the presentation tool are auto-allowed without a card, writes raise cards, and unknown Rubien tools are denied. Phase 0 settled the details:
   - Every Rubien tool asks for permission, reads included. The controller's auto-answer keeps silent reads silent.
   - `permissions.allow` rules in `<gemini-dir>/antigravity-cli/settings.json` are loaded but ignored by ACP prompts (Phase 0), so there is no shortcut through Antigravity's own config.
   - Of Antigravity's built-ins, `read_file` inside the workspace runs without asking. Outside the workspace it asks, and it gets a normal approval card (no `silentReadBuiltins` entry). `write_file`, `edit_file` and `run_command` ask even inside the workspace.
   - The normalizer keys on the event's `name` field, which calls, updates and permission requests all carry, and never on `title`. It drops the `toolSummary` key that Antigravity adds to `rawInput`.
   - Servers attached through ACP load eagerly, so the default agent only ever produces `mcp_rubien_rubien_X`. The `call_mcp_tool` branch stays as a defensive fallback.
5. **One posture per Rubien home.** `--gemini-dir` is a process flag, and with web always on and user tools unsupported (decision 6) nothing changes it mid-conversation, so v1 has no posture restarts. Reattaching a session in a new process (Phase 0):
   - Use `session/resume` first. It takes about 1 s, replays no history, and keeps the seed and earlier context.
   - If resume errors (`-32603`), fall back to `session/load` and drop its replayed updates until the load response arrives.
   - If load returns `-32002` (session not found), start a fresh conversation.
   - Both methods reset model and thinking level to the user's Antigravity defaults, so re-apply them every time. Read the applied values from the `set_config_option` reply, because the `config_option_update` notification can arrive later.
   - **A session has exactly one live process.** Two processes attached to the same session both succeed, and the last writer silently drops the other's turn. Reap any old process before reattaching.
6. **User tools opt-in is unsupported for Antigravity in v1.** Honoring it means the user's `~/.gemini` home, which splits conversation storage: a conversation could not move between postures. The descriptor reports the capability as unavailable and the UI hides the toggle for this provider.
7. **Updates: release notice and Update now, like the Claude and Codex native installs.** Phase 0 found that `agy acp` never runs the background updater; only the interactive CLI does. A user who runs `agy` only through Rubien therefore never updates unless Rubien offers it.
   - **Rubien's own processes** set `AGY_CLI_DISABLE_AUTO_UPDATE=true`. That is a no-op today and insurance if a release adds an updater to `acp`. Two concurrent updaters left a valid binary in testing, but one of them always failed.
   - **Release check and notice.** A new `ProviderReleaseSource` reads `tag_name` from `https://api.github.com/repos/google-antigravity/antigravity-cli/releases/latest`. On 2026-12-03 it was 1.5.23, matching what `agy update` installed. The public changelog's first `## X.Y.Z` heading is an equivalent fallback: it has 107 headings, strictly descending. Rubien does not call the updater's undocumented Cloud Run service.
   - **Update now.** A native maintenance plan for a verified `~/.local/bin/agy` runs exactly `agy update`. That command rejects `--gemini-dir` and always uses the updater lock in `~/.gemini`, which coordinates with the user's own `agy`. It needs no TTY, and outcomes are read like this:
     - exit 0 with "already on the latest version": a no-op;
     - any other exit 0: success; confirm with `agy --version` before and after;
     - exit 1: failure, possibly because a concurrent update won, so recheck the version before reporting it.
   - **Side effects of Update now.** Serialize it in the app. It deletes older `agy.*.old` files. That is harmless: a running `agy acp` kept working after its binary was replaced and its `.old` file deleted.
   - **Other install locations** get instructions only.

8. **One `agy acp` per chat controller** (measured in Phase 0). Spawn it on the first turn and reap it on idle or close, as ACP editors do.
   - **Cost per process:** about 180 MB RSS after `session/new` (footprint about 114 MB) plus an 11 MB `rubien-cli mcp` child. The first `session/new` takes about 1 s; that is `agy`'s own cost, not the MCP server's.
   - **A shared process** would add each extra session for a few milliseconds and about 20 MB. Revisit only if memory becomes a problem.
   - **No prewarming.** It would need `session/new`, which persists an empty conversation.
   - **MCP children** are pooled per process and per server config. `session/close` does not reap them, which matters only for a shared process.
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
| `tool_call` / `tool_call_update` | `.toolUseStarted(name, detail: title)` / `.toolUseCompleted(name)`. Rubien tools arrive as `mcp_rubien_rubien_<tool>`: strip `mcp_rubien_`, normalize from `name` rather than `title`, and drop `rawInput.toolSummary`. The lazy shape `call_mcp_tool {ServerName, ToolName, Arguments}` is a defensive fallback only. File tools' titles are relative paths, so take details from `rawInput.Path` or `locations` |
| completed `rubien_present_document_cards` | `.paperPresentation`: pass the completed update's `rawOutput` string to `ChatPaperPresentation.decodeToolResult(_:)`. Don't pass `content`: its items have type `content`, not `text` |
| `session/load` replay (History) | user and agent chunks, and each tool call as a single **completed `tool_call`** with `rawOutput` (no `tool_call_update`). The History parser must accept that shape |
| `session/request_permission` | `.approvalRequested(id: JSON-RPC id, toolName, summary: title)`; `respondToApproval` answers with `allow` or `deny`; "allow for conversation" stays in-app and auto-answers repeats |
| failed tool after Rubien's deny | `.toolDenied(name, reason)` from the update's text, so the transcript explains the empty turn |
| `tool_call` whose name is not on the allowlist (decision 2) | `session/cancel` at once, then `.notice` naming the tool. The turn ends interrupted |
| `session/update` with no prompt in flight | ignored and logged. Reaping the process on idle or close ends any background task that slipped through |
| prompt result `stopReason` | `end_turn` → succeeded; `cancelled` → interrupted; `max_tokens`, `max_turn_requests`, `refusal` → failed plus a notice |
| prompt result `usage` | `AgentUsage` (`cachedWriteTokens` → cache creation; no cost) |
| JSON-RPC error `-32000` | signed-out notice and availability flips to unauthenticated |
| assistant text starting `⚠ failed to construct executor` | failed outcome and a configuration notice (seen only with agent files; kept as a defensive check) |
| `session/cancel` | `cancel()`; `shutdown()` closes stdin, then bounded terminate |
| identity for durable capture | `providerItemID` = ACP `toolCallId` for tool events; a synthesized per-segment id for assistant text, advanced when a tool call interrupts the text (the recorder starts a new entry when the id changes) |

## Phase 0 — Live checks (results, 2026-12-03)

Results from 2026-12-03 on agy 1.5.23. Three probe agents used scratch homes, libraries and workspaces and spent 22 cheap model turns in total. The user's `~/.gemini` and `~/.local/bin/agy` were verified unchanged afterwards. Scripts and wire logs were left in the session scratchpad.

1. **Autonomy tools.** `schedule`, `define_subagent`, `invoke_subagent`, `manage_subagents`, `send_message` and `swarm` run without asking; only `run_workflow` asks.
   - A daemon cron (`schedule` with `IsDaemon`) ended the turn at once and fired about 8 s later. It sent unsolicited `agent_message_chunk` and `usage_update` notifications and no closing `stopReason`. It did not survive the process.
   - A one-shot timer or a subagent keeps `session/prompt` open until it finishes. A subagent's own activity never appears on the wire.
   - Nothing left the machine: `send_message` only addresses conversations.
   - Follow-ups verified both remedies:
     - **Cancel on first sight.** The `tool_call` arrives with its full `rawInput` before the tool executes. Cancelling it 0.1 ms later failed the call. No cron fired within 75 s, and no subagent was created. `define_subagent` completes before a cancel can land, but a definition does nothing on its own.
     - **A custom agent with `tools: [read_file, write_file, edit_file, run_command, search_web]`** removed the tools without "not found in registry" errors. With it, Rubien calls arrived as `call_mcp_tool`, asked for permission, and returned `rawOutput`, and the seed was still obeyed.
   - Decision 2 picks cancel-on-sight.
2. **Reattach.** See decision 5:
   - `session/resume` works in a fresh process, with no replay; seed and context are kept.
   - Resume and load both reset model and thinking level.
   - Errors: resume returns `-32603`, and load of an unknown id returns `-32002`.
   - Two processes on one session lose a turn.
3. **Call shape.** ACP-attached servers load eagerly, so the default agent never declares `call_mcp_tool`. Only config-file and agent-frontmatter servers load lazily. Calls, updates and permission requests all carry `name`.
4. **Process cost.** See decision 8. Closing stdin exits in about 10 ms and reaps children, with no orphans.
5. **Permissions.** See decision 4. Options are always `allow_once` and `reject_once`. `permissions.allow` rules (`mcp(rubien/…)`, `command(echo)`) in `<gemini-dir>/antigravity-cli/settings.json` had no effect, although `agy acp` does load that file.
6. **Presentation.** `RUBIEN_APP_PRESENTATION=1` enables `rubien_present_document_cards`. Its completed update's `rawOutput` string feeds `decodeToolResult` unchanged; see the mapping table. Antigravity's added `toolSummary` is stripped before the MCP call.
7. **Updater.** See decision 7.
   - `agy acp` reaches no updater code, live or in the call graph.
   - `agy update` rejects `--gemini-dir`, needs no TTY, exits 0 for "updated" and for "already current" (the printed text differs), and exits 1 on failure.
   - `AGY_CLI_DISABLE_AUTO_UPDATE` does not block an explicit `agy update`.
   - Two concurrent updaters on one binary: one always fails, and the binary stayed valid (checked with `codesign -v`).
8. **Sign-in.** Only static checks, plus a live signed-out error check:
   - A signed-out `session/new` returns `-32000 "Authentication required"`.
   - The keychain lookup follows `HOME`, so a fake `HOME` is signed out. This allows a live sign-in test without touching the user's sign-in.
   - The strings show that ACP `authenticate` with `oauth-personal` opens the browser itself, uses a PKCE loopback callback, needs no TTY, and blocks until the callback. Not called live.
   - `ANTIGRAVITY_REMOTE_OOB_AUTH` (pasted code) is unsuitable for Rubien.
9. **Binary replaced while running.** A live `agy acp` kept working: new sessions, a turn and `run_command` all succeeded after its binary was replaced and its `.old` file deleted. It spawns no `agy` children.

Phase 1 does not depend on Phase 0.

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
3. `AntigravityProvider`: process lifecycle (decision 8), `initialize`, `session/new` with seed and the Rubien MCP server, `session/set_config_option` for model and thinking level on every new or reattached session, prompt blocks for text, images, and markdown/txt attachments, the event mapping above, approvals, cancel, shutdown, and the minimal environment, plus `AGY_CLI_DISABLE_AUTO_UPDATE=true` (decision 7). Create the ACP session on the first sent turn, not when the sidebar opens.
4. Availability: resolve the binary, `agy --version`, treat installed as authenticated until a turn reports `-32000` (as Claude does).
5. Model catalog from `configOptions` (models and thinking levels), cached per binary version.

Tests: decoder and mapper tests from recorded ACP transcripts (sanitized fixtures copied from Phase 0 runs); provider tests against a fake `agy` that replays canned ACP exchanges; both MCP call shapes; config re-apply after reattach; denial producing `.toolDenied`; executor-error text producing a failed outcome; cancel.

Checkpoint: build, focused tests, then a live interactive smoke in a preview build with a scratch library.

## Phase 3 — Setup, settings, and pickers

Files:

- `Sources/Rubien/Assistant/ProviderManagement/ProviderInstallation.swift`: Antigravity setup facts (binary `agy`; installer `https://antigravity.google/cli/install.sh`, run with `/bin/bash`; candidates `~/.local/bin`, then Homebrew prefixes; native root; path hint)
- `ProviderSetupStore.swift`: installer redirect hosts for `antigravity.google`
- `ProviderSetupModel.swift`: install verification, sign-in route, availability probe through `AntigravityProvider`, quit-time sign-in cleanup
- `ProviderRelease.swift`: the GitHub releases source (`tag_name`) and its version parser (decision 7)
- `ProviderMaintenancePlan.swift`, `ProviderUpdateScheduler.swift`, `ProviderUpdateModel.swift`, `ProviderUpdateActionModel.swift`: a native `agy update` plan with the same ownership checks as Claude's, and Antigravity included in the scheduled checks
- `Sources/Rubien/Assistant/SpawnedAgentProcess.swift`: `AgentAuthProbe` stays Claude/Codex; Antigravity availability is version-only (decision in Phase 2, item 4)
- `Sources/Rubien/Views/ProviderSetupCard.swift`, `RubienSettingsView.swift`, `ChatSidebarView.swift` (setup copy at `:810-830`, picker, model/effort menus)
- `Tests/RubienTests/ProviderSetupTests.swift`, `ProviderUpdateTests.swift`

Implement:

1. Discovery, path hint, and executable override (its own preference key).
2. Official installer card (`curl -fsSL https://antigravity.google/cli/install.sh | bash`), shown and executed the same way as the other native installers, verified with `agy --version`.
3. Sign-in: ACP `authenticate` with `oauth-personal`, which opens the browser itself (Phase 0 item 8, from static checks). Verify it live with a fake `HOME`, which is signed out; the user completes the browser step. Keep a Terminal fallback (run `agy` and choose Google sign-in) plus Recheck.
4. Updates per decision 7: installed version, "Updates managed by Antigravity", release notice, and Update now, matching the Claude and Codex cards.
5. Provider picker, Settings defaults, and model/effort menus fed by the descriptor and catalog; hide the web, user-tools, and sandbox controls for Antigravity.
6. Remove the hidden preference gate once the smoke matrix passes. Done 2026-12-04, after the live sign-in check: the `assistant.antigravity.enabled` preference, `isEnabled`, the picker and installation filters, and the factory's unavailable stand-in are gone, so Antigravity appears everywhere Claude and Codex do.

Checkpoint: UI checks in a preview build (`scripts/preview-app.sh`) covering setup states, picker, and a full chat.

## Phase 4 — History and scheduled jobs

Implement:

1. Provider History: `recentSessionsResult` from `session/list` (cwd = workspace); `sessionTranscriptResult` from `session/load` replay into `ChatRenderMessage`s; `ReferenceAttribution` from the arguments of replayed Rubien tool calls (either shape, after normalization). Content search stays unsupported (default empty) unless replay-based search proves cheap.
2. Scheduled jobs:
   - Rubien server with `--read-only`; every permission request denied, so writes and commands cannot run; `AgentExecutionMode.scheduled` honored; web search stays on, consistent with the Contract.
   - Fail closed like Codex: before the run, confirm the Rubien home has no MCP configuration of its own (`config/mcp_config.json` absent or empty) and no user plugins. Otherwise throw `isolationUnavailable`, with its message made provider-neutral.
   - The decision 2 allowlist applies unchanged. A scheduled run that reaches a forbidden tool ends as failed, recording the tool's name.
   - Add Antigravity to `isSchedulable`, and hide the job editor's web control for it.
3. CLI and MCP parity for scheduling:
   - `MCPAppSchedulingToolCatalog.swift:44-48` provider enum.
   - `RubienCLI.swift`: `jobs create/update --provider` help and errors.
   - `Docs/CLI-Reference.md` jobs section (`:1098-1170`) and `RubienCLITests`.
   - The npm MCP server has no provider surface, so it needs no change.

Files: `ChatSessionController.swift` (History and import), `AntigravityProvider.swift`, `ScheduledJobRunner.swift`, `ScheduledJobsView.swift`, `ScheduledJob.swift`, `AgentProvider.swift` (error text), `MCPAppSchedulingToolCatalog.swift`, `RubienCLI.swift`, `Docs/CLI-Reference.md`, and tests (`ScheduledJobRunnerTests`, `RubienCLITests`, `AntigravityProviderTests`).

Checkpoint: focused tests; one live scheduled run against a scratch library.

## Implementation notes (2026-12-03)

Decisions taken while implementing, where the code differs from the phase text above:

- **Signed-out state.** No probe can tell signed-in from signed-out without spending quota or persisting a conversation, so Antigravity counts as signed in until a turn returns `-32000`. `AntigravityAuthState` holds that state in memory, and both the engine and the setup model read it.
  - Sign in appears after that failed turn. A session that opens or a successful sign-in clears the state.
  - An explicit Recheck also clears it, which covers the Terminal fallback. If the user is still signed out, the next turn detects it again.
- **Scheduled approvals.** Antigravity asks permission even for Rubien reads, so a scheduled run allows the silent-read `rubien/` tools: the only ones the `--read-only` server exposes, mirroring Claude's scheduled `--allowedTools`. It denies everything else at once, and no approval card is raised.
- **Scheduled isolation.**
  - `config/mcp_config.json` and `config/hooks.json` must each be absent or empty. agy 1.5.23 creates `mcp_config.json` with 0 bytes.
  - `config/plugins` must be absent or hold only hidden entries.
  - Skills and workflows are not checked.
- **CLI.** `jobs --provider antigravity` is accepted whatever the app's gate says. With the gate off, the run fails `providerUnavailable`.
- **History.**
  - Every operation runs in its own short-lived `agy acp` process, one per query and never one per row.
  - A transcript or attribution load claims the session in `AntigravitySessionRegistry`. A session in an active turn is skipped as busy. An idle owner is reaped and later reattaches with `session/resume`. A turn that wants the session closes the history process.
  - Live `session/list` returns `{sessions: [{sessionId, cwd, title, updatedAt}]}` with no `nextCursor`. `session/load` does not change `updatedAt`.
- **Live scheduled run.** On `gemini-4-hydrogen`/`low`, the run listed references, had `run_command` denied, and ended `succeeded` without final text. agy recorded none either. An empty successful run was a product question; decided 2026-12-04: a scheduled run that ends cleanly with no answer (no non-blank text and no paper card) after any tool was denied is recorded as Failed (`permissionDenied`), for every provider. The turn keeps the provider's clean finish; only the run carries the failure (`ScheduledJobRunner`).

## Verification matrix (before enabling by default)

- Fresh conversation: seed obeyed, Rubien read tools run without cards, a write tool raises a card, allow and deny both render correctly.
- Reattach in a new process (relaunch or idle reap): history intact, seed still obeyed, model and thinking level re-applied.
- Attachments: image and markdown in one turn.
- Stop during streaming; window close during a turn; app quit with live `agy acp` processes (no orphans).
- Resume after relaunch; History lists Antigravity conversations with titles.
- Signed out: clear notice and Sign in path; not installed: setup card.
- Asking for a reminder, a schedule, or parallel subagents: the turn is cancelled with a notice, and nothing runs afterwards.
- Claude and Codex unchanged (existing focused suites green).
- Linux build of the portable subset still compiles.

## Risks

- **Undocumented surface.** The seed `_meta` key and `--gemini-dir` are not in the published docs and could change in any of the near-daily releases. Mitigation: a launch-time capability check (`initialize` advertises `systemPrompt.append`), Phase 0 re-verification on each Rubien release, and graceful fallbacks.
- **Silent configuration failures** arrive as assistant text (seen with agent files); the mapper should still detect the `failed to construct executor` prefix defensively.
- **Quota.** Turns spend the user's Antigravity quota or AI credits; Rubien should not add background model calls (no auth probe turns, no catalog turns).
- **Autonomy tools.** Enforcement is reactive: it depends on the `tool_call` notification arriving before execution, which Phase 0 observed. If a release changes that, switch to the reserve custom agent (decision 2).
- **Persisted empty conversations.** `session/new` writes a conversation even without a prompt; create sessions only when a turn is sent.

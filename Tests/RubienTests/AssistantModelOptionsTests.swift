#if os(macOS)
import XCTest
@testable import Rubien
import RubienCore

/// Locks in the per-backend descriptor guarantees (Phase 3b-3): the seed default is
/// always a value the backend actually offers (so a fresh conversation never starts
/// on an unselectable/unaccepted slug), and normalization snaps stale/foreign values
/// back onto the list.
final class AssistantModelOptionsTests: XCTestCase {

    /// Claude keeps the static co-location invariant. Codex's static model list is
    /// GONE (discovery-fed, spec §4.8) — only its fallback efforts remain static.
    func testClaudeDefaultsAreInItsOwnLists() {
        let models = AssistantModelOptions.models(for: .claude).map(\.value)
        let efforts = AssistantModelOptions.efforts(for: .claude).map(\.value)
        XCTAssertEqual(AssistantModelOptions.defaultModel(for: .claude), "opus")
        XCTAssertTrue(models.contains("opus"))
        XCTAssertTrue(efforts.contains(AssistantModelOptions.defaultEffort(for: .claude)))
    }

    func testCodexDescriptorIsDiscoveryFed() {
        XCTAssertEqual(AssistantModelOptions.models(for: .claude).map(\.value), ["fable", "opus", "sonnet"])
        XCTAssertTrue(AssistantModelOptions.models(for: .codex).isEmpty,
                      "Codex models come from the live catalog, never a baked list (spec §4.6/§4.7)")
        XCTAssertNil(AssistantModelOptions.defaultModel(for: .codex),
                     "no static default — Codex seeds from the first discovered model")
        // The universal fallback four (catalog-less effort picker only).
        XCTAssertEqual(AssistantModelOptions.efforts(for: .codex).map(\.value),
                       ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(AssistantModelOptions.defaultEffort(for: .codex), "medium")
    }

    /// Claude normalization is unchanged; Codex values PASS THROUGH (no static list
    /// to normalize against — validity is the catalog-aware picker's job).
    func testNormalizationClaudeOnlyCodexPassesThrough() {
        XCTAssertEqual(AssistantModelOptions.normalizedModel("sonnet", for: .claude), "sonnet")
        XCTAssertEqual(AssistantModelOptions.normalizedModel("gpt-5.5", for: .claude), "opus")
        XCTAssertEqual(AssistantModelOptions.normalizedModel("anything", for: .codex), "anything")
        XCTAssertEqual(AssistantModelOptions.normalizedEffort("bogus", for: .claude), "high")
        XCTAssertEqual(AssistantModelOptions.normalizedEffort("ultra", for: .codex), "ultra",
                       "no static clamp — ultra is valid on 5.6 models")
    }

    func testDescriptorMetadata() {
        XCTAssertEqual(AgentProviderKind.claude.displayName, "Claude")
        XCTAssertEqual(AgentProviderKind.codex.displayName, "Codex")
        XCTAssertEqual(AgentProviderKind.antigravity.displayName, "Antigravity")
        XCTAssertFalse(AgentProviderKind.claude.descriptor.supportsSandbox)
        XCTAssertTrue(AgentProviderKind.codex.descriptor.supportsSandbox)
    }

    /// Capabilities the controller and pickers read instead of `== .codex`
    /// checks. Claude and Codex values match their pre-existing behavior.
    func testDescriptorCapabilityFlagsForEveryBackend() {
        let claude = AgentProviderKind.claude.descriptor
        XCTAssertFalse(claude.discoversModels)
        XCTAssertTrue(claude.supportsWebToggle)
        XCTAssertTrue(claude.supportsUserTools)
        XCTAssertFalse(claude.supportsSandbox)
        XCTAssertFalse(claude.modelChangeStartsNewConversation)

        let codex = AgentProviderKind.codex.descriptor
        XCTAssertTrue(codex.discoversModels)
        XCTAssertTrue(codex.supportsWebToggle)
        XCTAssertTrue(codex.supportsUserTools)
        XCTAssertTrue(codex.supportsSandbox)
        XCTAssertTrue(codex.modelChangeStartsNewConversation)

        let antigravity = AgentProviderKind.antigravity.descriptor
        XCTAssertEqual(antigravity.displayName, "Antigravity")
        XCTAssertTrue(antigravity.discoversModels)
        XCTAssertFalse(antigravity.supportsWebToggle)
        XCTAssertFalse(antigravity.supportsUserTools)
        XCTAssertFalse(antigravity.supportsSandbox)
        XCTAssertFalse(antigravity.modelChangeStartsNewConversation)

        // Every backend answers each flag consistently with its model source.
        for kind in AgentProviderKind.allCases {
            let descriptor = kind.descriptor
            XCTAssertEqual(descriptor.discoversModels, descriptor.models.isEmpty, kind.rawValue)
            XCTAssertEqual(descriptor.discoversModels, descriptor.defaultModel == nil, kind.rawValue)
            XCTAssertTrue(descriptor.efforts.contains { $0.value == descriptor.defaultEffort }, kind.rawValue)
        }
    }

    func testAntigravityEffortsAndPassThroughNormalization() {
        XCTAssertTrue(AssistantModelOptions.models(for: .antigravity).isEmpty)
        XCTAssertNil(AssistantModelOptions.defaultModel(for: .antigravity))
        XCTAssertEqual(AssistantModelOptions.efforts(for: .antigravity).map(\.label),
                       ["Low", "Medium", "High", "Extra"])
        XCTAssertEqual(AssistantModelOptions.efforts(for: .antigravity).map(\.value),
                       ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(AssistantModelOptions.effortLabel(for: "xhigh", kind: .antigravity), "Extra")
        XCTAssertEqual(AssistantModelOptions.normalizedModel("gemini-4-neon", for: .antigravity), "gemini-4-neon")
        XCTAssertEqual(AssistantModelOptions.normalizedEffort("ultra", for: .antigravity), "ultra")
    }

    func testStoredProviderRoundTripsEveryBackend() {
        for kind in AgentProviderKind.allCases {
            XCTAssertEqual(AgentProviderKind(kind.storedProvider), kind)
            XCTAssertEqual(kind.storedProvider.rawValue, kind.rawValue)
        }
        XCTAssertEqual(AgentProviderKind.antigravity.storedProvider, .antigravity)
        XCTAssertNil(AgentProviderKind(AssistantProvider.unknown("future")))
    }

    /// The hidden gate keeps Antigravity out of pickers and from becoming the
    /// default backend while it is off (the default).
    func testAntigravityGateHidesItFromPickersAndDefaults() {
        let defaults = UserDefaults.standard
        let keys = [RubienPreferences.assistantAntigravityEnabledKey, RubienPreferences.assistantProviderKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }

        defaults.removeObject(forKey: RubienPreferences.assistantAntigravityEnabledKey)
        XCTAssertFalse(RubienPreferences.assistantAntigravityEnabled)
        XCTAssertFalse(AgentProviderKind.antigravity.isEnabled)
        XCTAssertEqual(AgentProviderKind.enabledCases, [.claude, .codex])
        defaults.set("antigravity", forKey: RubienPreferences.assistantProviderKey)
        XCTAssertEqual(RubienPreferences.assistantProvider, .claude)
        defaults.set("codex", forKey: RubienPreferences.assistantProviderKey)
        XCTAssertEqual(RubienPreferences.assistantProvider, .codex)

        RubienPreferences.assistantAntigravityEnabled = true
        XCTAssertEqual(AgentProviderKind.enabledCases, [.claude, .codex, .antigravity])
        RubienPreferences.assistantProvider = .antigravity
        XCTAssertEqual(RubienPreferences.assistantProvider, .antigravity)
    }

    // MARK: Shared picker row builders (sidebar + Settings consume the same logic)

    private let terra = CodexModelInfo(
        id: "gpt-5.6-terra", displayName: "GPT-5.6-Terra", description: "Balanced.",
        efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                  CodexEffortInfo(value: "ultra", label: "Ultra", description: nil)],
        defaultEffort: "medium", isDefault: false, hidden: false)
    private let sol = CodexModelInfo(
        id: "gpt-5.6-sol", displayName: "GPT-5.6-Sol", description: nil,
        efforts: [], defaultEffort: "low", isDefault: true, hidden: false)

    func testCodexModelRowsAreConcreteModelsOnly() {
        let rows = AssistantModelOptions.codexModelRows(models: [terra, sol], pinned: nil)
        // No leading nil "Codex default" row — row 0 is the first concrete model.
        XCTAssertEqual(rows.map(\.value), ["gpt-5.6-terra", "gpt-5.6-sol"])
        XCTAssertEqual(rows[0].label, "GPT-5.6-Terra")
        XCTAssertEqual(rows[1].label, "GPT-5.6-Sol")
    }

    /// A pinned slug stays visible/selectable even when absent from the catalog
    /// (spec finding #6: never strand or silently rewrite a pin).
    func testCodexModelRowsKeepUnknownPinVisible() {
        let loaded = AssistantModelOptions.codexModelRows(models: [terra], pinned: "gpt-5.5-pro")
        // The catalog model, then the unknown pin as a trailing warning row.
        XCTAssertEqual(loaded.map(\.value), ["gpt-5.6-terra", "gpt-5.5-pro"])
        XCTAssertEqual(loaded.last?.label, "gpt-5.5-pro — not offered by this codex")
        // Catalog not loaded yet (empty): keep the pin WITHOUT the warning suffix.
        let pending = AssistantModelOptions.codexModelRows(models: [], pinned: "gpt-5.5-pro")
        XCTAssertEqual(pending.map(\.value), ["gpt-5.5-pro"])
        XCTAssertEqual(pending.last?.label, "gpt-5.5-pro")
        // A pinned slug IN the catalog is not duplicated.
        let known = AssistantModelOptions.codexModelRows(models: [terra], pinned: "gpt-5.6-terra")
        XCTAssertEqual(known.map(\.value), ["gpt-5.6-terra"])
        // No pin, non-empty catalog: concrete rows only.
        let unpinned = AssistantModelOptions.codexModelRows(models: [terra, sol], pinned: nil)
        XCTAssertEqual(unpinned.map(\.value), ["gpt-5.6-terra", "gpt-5.6-sol"])
    }

    func testCodexEffortRowsFollowGoverningModelElseUniversal() {
        XCTAssertEqual(AssistantModelOptions.codexEffortRows(governing: terra).map(\.value),
                       ["low", "ultra"])
        // No governing model, or one with no effort data → the universal four.
        XCTAssertEqual(AssistantModelOptions.codexEffortRows(governing: nil).map(\.value),
                       ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(AssistantModelOptions.codexEffortRows(governing: sol).map(\.value),
                       ["low", "medium", "high", "xhigh"])
    }

    /// The picker never renders a blank selection: an out-of-list current effort is
    /// appended as a labeled trailing row; a listed one is not duplicated; nil is a
    /// no-op (the default-arg parity every existing call site relies on).
    func testCodexEffortRowsIncludeCurrentWhenUnlisted() {
        // `terra` offers [low, ultra]; a stored `max` (governing model lacks it) is
        // appended last with its display label.
        let withMax = AssistantModelOptions.codexEffortRows(governing: terra, includingCurrent: "max")
        XCTAssertEqual(withMax.map(\.value), ["low", "ultra", "max"])
        XCTAssertEqual(withMax.last?.label, "Max")
        // A current effort already in the list is NOT duplicated.
        XCTAssertEqual(
            AssistantModelOptions.codexEffortRows(governing: terra, includingCurrent: "low").map(\.value),
            ["low", "ultra"])
        // nil (and empty) current leaves the rows unchanged.
        XCTAssertEqual(
            AssistantModelOptions.codexEffortRows(governing: terra, includingCurrent: nil).map(\.value),
            ["low", "ultra"])
    }

    // MARK: Antigravity pickers

    private let neon = AgentModelInfo(
        id: "gemini-4-neon", displayName: "Gemini 4 Neon", description: nil,
        efforts: [AgentEffortInfo(value: "low", label: "Low", description: nil),
                  AgentEffortInfo(value: "high", label: "High", description: nil)],
        defaultEffort: nil, isDefault: true, hidden: false)

    /// Thinking levels come from the governing discovered model, else the
    /// descriptor's four (before the first conversation taught Rubien any), and
    /// an unlisted current level keeps Antigravity's own label ("Extra").
    func testAntigravityEffortRowsFollowTheCatalogElseTheDescriptor() {
        let before = AssistantModelOptions.discoveredEffortRows(kind: .antigravity, governing: nil)
        XCTAssertEqual(before.map(\.value), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(before.last?.label, "Extra")

        let learned = AssistantModelOptions.discoveredEffortRows(
            kind: .antigravity, governing: neon, includingCurrent: "xhigh")
        XCTAssertEqual(learned.map(\.value), ["low", "high", "xhigh"])
        XCTAssertEqual(learned.last?.label, "Extra")
        XCTAssertEqual(
            AssistantModelOptions.discoveredEffortRows(kind: .antigravity, governing: neon, includingCurrent: "high")
                .map(\.value),
            ["low", "high"])
        let future = AssistantModelOptions.discoveredEffortRows(
            kind: .antigravity, governing: neon, includingCurrent: "ultra")
        XCTAssertEqual(future.last?.label, "Ultra")
    }

    /// Empty before the first conversation (the menu then says models appear
    /// after the first message); a stored pick stays selectable meanwhile.
    func testAntigravityModelRowsAreDiscoveredOnly() {
        XCTAssertTrue(AssistantModelOptions.discoveredModelRows(
            models: [], pinned: nil, runtimeName: "Antigravity").isEmpty)
        let pending = AssistantModelOptions.discoveredModelRows(
            models: [], pinned: "gemini-4-carbon", runtimeName: "Antigravity")
        XCTAssertEqual(pending.map(\.value), ["gemini-4-carbon"])
        let learned = AssistantModelOptions.discoveredModelRows(
            models: [neon], pinned: "gemini-4-carbon", runtimeName: "Antigravity")
        XCTAssertEqual(learned.map(\.value), ["gemini-4-neon", "gemini-4-carbon"])
        XCTAssertEqual(learned.last?.label, "gemini-4-carbon — not offered by Antigravity")
    }

    /// Pickers list Antigravity only while its gate is on, but keep a hidden
    /// backend that is already selected so the selection always has a row.
    func testPickerChoicesFollowTheGateAndKeepTheCurrentBackend() {
        XCTAssertEqual(AgentProviderKind.enabledCases(antigravityEnabled: false), [.claude, .codex])
        XCTAssertEqual(AgentProviderKind.enabledCases(antigravityEnabled: true), [.claude, .codex, .antigravity])
        XCTAssertEqual(AgentProviderKind.pickerChoices(antigravityEnabled: false, keeping: .codex), [.claude, .codex])
        XCTAssertEqual(AgentProviderKind.pickerChoices(antigravityEnabled: false, keeping: .antigravity),
                       [.claude, .codex, .antigravity])
        XCTAssertEqual(AgentProviderKind.pickerChoices(antigravityEnabled: true, keeping: .claude),
                       [.claude, .codex, .antigravity])
        XCTAssertEqual(AgentProviderKind.managedInstallationProviders(antigravityEnabled: true),
                       [.codex, .claude, .antigravity], "Setup lists every enabled provider")
    }

    /// Antigravity hides the web, user-tools, and sandbox controls.
    func testAntigravityHidesWebUserToolsAndSandboxControls() {
        let descriptor = AgentProviderKind.antigravity.descriptor
        XCTAssertFalse(descriptor.supportsWebToggle)
        XCTAssertFalse(descriptor.supportsUserTools)
        XCTAssertFalse(descriptor.supportsSandbox)
        XCTAssertTrue(descriptor.discoversModels)
        XCTAssertTrue(descriptor.learnsModelsFromConversations)
    }
}
#endif

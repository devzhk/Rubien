#if os(macOS)
import XCTest
@testable import Rubien
import RubienCore

final class ScheduledJobEditorOptionsTests: XCTestCase {
    func testExistingAbsentOverridesStayUnpinnedWhileNewJobsUseDefaults() {
        XCTAssertEqual(ScheduledJobEditorOptions.initialOverride(
            savedValue: nil,
            defaultValue: "opus",
            isEditing: true
        ), "")
        XCTAssertEqual(ScheduledJobEditorOptions.initialOverride(
            savedValue: nil,
            defaultValue: "opus",
            isEditing: false
        ), "opus")
        XCTAssertEqual(ScheduledJobEditorOptions.initialOverride(
            savedValue: "saved-model",
            defaultValue: "opus",
            isEditing: true
        ), "saved-model")
    }

    func testNewJobDefaultsPreserveWebPreferenceAndEnableNotifications() {
        XCTAssertFalse(ScheduledJobEditorOptions.initialWebSearch(
            savedValue: nil,
            preference: false
        ))
        XCTAssertTrue(ScheduledJobEditorOptions.initialWebSearch(
            savedValue: nil,
            preference: true
        ))
        XCTAssertTrue(ScheduledJobEditorOptions.initialNotifyOnCompletion(savedValue: nil))

        XCTAssertTrue(ScheduledJobEditorOptions.initialWebSearch(
            savedValue: true,
            preference: false
        ))
        XCTAssertFalse(ScheduledJobEditorOptions.initialNotifyOnCompletion(savedValue: false))
    }

    func testClaudeRowsUseCuratedChoicesAndRetainUnknownSavedValues() {
        let models = ScheduledJobEditorOptions.modelRows(
            provider: .claude,
            discoveredModels: [],
            current: "future-model",
            catalogLoaded: true
        )
        XCTAssertEqual(models.map { $0.value }, ["fable", "opus", "sonnet", "future-model"])
        XCTAssertTrue(models.last?.label.contains("not offered") == true)

        let efforts = ScheduledJobEditorOptions.effortRows(
            provider: .claude,
            discoveredModels: [],
            model: "future-model",
            current: "future-effort"
        )
        XCTAssertEqual(efforts.last?.value, "future-effort")
        XCTAssertTrue(efforts.last?.label.contains("not offered") == true)
    }

    func testAntigravityIsOfferedOnlyWhileItsGateIsOnAndHidesTheWebToggle() {
        XCTAssertEqual(ScheduledJobEditorOptions.offeredProviders(isEnabled: { $0 != .antigravity }),
                       [.claude, .codex])
        XCTAssertEqual(ScheduledJobEditorOptions.offeredProviders(isEnabled: { _ in true }),
                       [.claude, .codex, .antigravity])
        XCTAssertTrue(ScheduledJobEditorOptions.showsWebSearchToggle(provider: .claude))
        XCTAssertTrue(ScheduledJobEditorOptions.showsWebSearchToggle(provider: .codex))
        XCTAssertFalse(ScheduledJobEditorOptions.showsWebSearchToggle(provider: .antigravity))
    }

    func testAntigravityRowsUseDiscoveredModelsAndTheirThinkingLevels() {
        let levels = [
            CodexEffortInfo(value: "low", label: "Low", description: nil),
            CodexEffortInfo(value: "high", label: "High", description: nil),
        ]
        let models = [
            CodexModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", description: nil,
                           efforts: levels, defaultEffort: "high", isDefault: true, hidden: false),
            CodexModelInfo(id: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", description: nil,
                           efforts: levels, defaultEffort: "high", isDefault: false, hidden: false),
        ]
        let rows = ScheduledJobEditorOptions.modelRows(
            provider: .antigravity, discoveredModels: models, current: "", catalogLoaded: true)
        XCTAssertEqual(rows.map { $0.value }, ["", "gemini-4-neon", "gemini-4-hydrogen"])
        XCTAssertEqual(rows.first?.label, "Antigravity default")
        XCTAssertEqual(ScheduledJobEditorOptions.modelRows(
            provider: .antigravity, discoveredModels: [], current: "", catalogLoaded: false
        ).first?.label, "Loading Antigravity models…")

        let efforts = ScheduledJobEditorOptions.effortRows(
            provider: .antigravity, discoveredModels: models, model: "", current: "xhigh")
        XCTAssertEqual(efforts.map { $0.value }, ["low", "high", "xhigh"])
        XCTAssertTrue(efforts.last?.label.contains("not offered by Antigravity") == true)
        let undiscovered = ScheduledJobEditorOptions.effortRows(
            provider: .antigravity, discoveredModels: [], model: "", current: "")
        XCTAssertEqual(undiscovered.first?.value, "")
        XCTAssertGreaterThan(undiscovered.count, 1, "the descriptor's levels stand in before discovery")
    }

    func testCodexRowsUseDiscoveredModelsAndSelectedModelsEfforts() {
        let models = [
            CodexModelInfo(
                id: "gpt-a",
                displayName: "GPT A",
                description: nil,
                efforts: [
                    CodexEffortInfo(value: "medium", label: "Medium", description: nil),
                    CodexEffortInfo(value: "ultra", label: "Ultra", description: nil),
                ],
                defaultEffort: "medium",
                isDefault: true,
                hidden: false
            ),
            CodexModelInfo(
                id: "gpt-b",
                displayName: "GPT B",
                description: nil,
                efforts: [CodexEffortInfo(value: "high", label: "High", description: nil)],
                defaultEffort: "high",
                isDefault: false,
                hidden: false
            ),
        ]

        let modelRows = ScheduledJobEditorOptions.modelRows(
            provider: .codex,
            discoveredModels: models,
            current: "gpt-a",
            catalogLoaded: true
        )
        XCTAssertEqual(modelRows.map { $0.value }, ["gpt-a", "gpt-b"])

        let effortRows = ScheduledJobEditorOptions.effortRows(
            provider: .codex,
            discoveredModels: models,
            model: "gpt-a",
            current: "ultra"
        )
        XCTAssertEqual(effortRows.map { $0.value }, ["medium", "ultra"])
    }

    func testCodexRowsRetainUnavailablePinnedModelAndDegradeToDefault() {
        let pinnedRows = ScheduledJobEditorOptions.modelRows(
            provider: .codex,
            discoveredModels: [],
            current: "retired-model",
            catalogLoaded: true
        )
        XCTAssertEqual(pinnedRows.map { $0.value }, ["retired-model"])

        let unavailableRows = ScheduledJobEditorOptions.modelRows(
            provider: .codex,
            discoveredModels: [],
            current: "",
            catalogLoaded: true
        )
        XCTAssertEqual(unavailableRows.map { $0.value }, [""])
        XCTAssertEqual(unavailableRows.first?.label, "Codex default")
    }

    func testCodexRowsRetainProviderDefaultAlongsideDiscoveredModels() {
        let model = CodexModelInfo(
            id: "gpt-a",
            displayName: "GPT A",
            description: nil,
            efforts: [],
            defaultEffort: nil,
            isDefault: true,
            hidden: false
        )
        let rows = ScheduledJobEditorOptions.modelRows(
            provider: .codex,
            discoveredModels: [model],
            current: "",
            catalogLoaded: true
        )
        XCTAssertEqual(rows.map { $0.value }, ["", "gpt-a"])
        XCTAssertEqual(rows.first?.label, "Codex default")
    }

    /// A job can name Antigravity while its gate is off (CLI, scheduling tool);
    /// opening it must not start `agy` to load a catalog.
    func testDiscoveredCatalogLoadsOnlyForCodexAndAnEnabledAntigravity() {
        XCTAssertTrue(ScheduledJobEditorOptions.loadsDiscoveredCatalog(provider: .codex, isEnabled: { _ in false }))
        XCTAssertFalse(ScheduledJobEditorOptions.loadsDiscoveredCatalog(
            provider: .antigravity, isEnabled: { $0 != .antigravity }))
        XCTAssertTrue(ScheduledJobEditorOptions.loadsDiscoveredCatalog(provider: .antigravity, isEnabled: { _ in true }))
        XCTAssertFalse(ScheduledJobEditorOptions.loadsDiscoveredCatalog(provider: .claude, isEnabled: { _ in true }))
    }

    /// Switching a job to Codex keeps the pre-Antigravity fallback: the first
    /// model of the last loaded Codex catalog when no Codex model is remembered.
    /// Antigravity has no such fallback (its runtime default applies).
    func testSwitchedProviderModelFallsBackToTheFirstCodexModelOnly() {
        let model = CodexModelInfo(
            id: "gpt-a", displayName: "GPT A", description: nil,
            efforts: [], defaultEffort: nil, isDefault: true, hidden: false)
        XCTAssertEqual(ScheduledJobEditorOptions.defaultModel(
            provider: .codex, remembered: nil, codexModels: [model]), "gpt-a")
        XCTAssertEqual(ScheduledJobEditorOptions.defaultModel(
            provider: .codex, remembered: "gpt-b", codexModels: [model]), "gpt-b")
        XCTAssertEqual(ScheduledJobEditorOptions.defaultModel(
            provider: .codex, remembered: nil, codexModels: []), "")
        XCTAssertEqual(ScheduledJobEditorOptions.defaultModel(
            provider: .antigravity, remembered: nil, codexModels: [model]), "")
        XCTAssertEqual(ScheduledJobEditorOptions.defaultModel(
            provider: .claude, remembered: "opus", codexModels: [model]), "opus")
    }

    func testAbsentEffortHasProviderDefaultRow() {
        let rows = ScheduledJobEditorOptions.effortRows(
            provider: .claude,
            discoveredModels: [],
            model: "",
            current: ""
        )
        XCTAssertEqual(rows.first?.value, "")
        XCTAssertEqual(rows.first?.label, "Claude default")
    }
}
#endif

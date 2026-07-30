@testable import RepoPromptApp
import XCTest

final class CodexCLIProviderReconciliationTests: XCTestCase {
    func testCanonicalCompletionReconcilesStreamingTailAndConnectionReplacement() async throws {
        let scope = CodexNativeSessionController.ItemScope(turnID: "turn", itemID: "assistant")
        let streamingProvider = makeProvider(events: [
            .canonicalAssistantDelta(text: "hel", scope: scope),
            .assistantCompleted(.init(scope: scope, text: "hello")),
            .turnCompleted(turnID: "turn", status: .completed)
        ])

        let stream = try await streamingProvider.streamMessage(
            AIMessage(systemPrompt: "", userMessage: "prompt"),
            model: .codexCustom(name: "test-model")
        )
        var content: [String] = []
        var messageStopCount = 0
        for try await result in stream {
            if result.type == "content", let text = result.text {
                content.append(text)
            } else if result.type == "message_stop" {
                messageStopCount += 1
            }
        }
        XCTAssertEqual(content, ["hel", "lo"])
        XCTAssertEqual(messageStopCount, 1)

        let connectionProvider = makeProvider(events: [
            .canonicalAssistantDelta(text: "OK", scope: scope),
            .assistantCompleted(.init(scope: scope, text: "NO")),
            .turnCompleted(turnID: "turn", status: .completed)
        ])
        let connected = try await connectionProvider.testConnection(timeout: 5)
        XCTAssertFalse(connected)
    }

    func testStructuredFailedCompletionMessagePropagatesThroughStreamingAndConnectionPaths() async throws {
        let failure = CodexNativeSessionController.Event.turnCompleted(
            turnID: "turn",
            status: .failed,
            failure: .init(message: "authoritative provider failure")
        )

        let streamingProvider = makeProvider(events: [failure])
        let stream = try await streamingProvider.streamMessage(
            AIMessage(systemPrompt: "", userMessage: "prompt"),
            model: .codexCustom(name: "test-model")
        )
        do {
            for try await _ in stream {}
            XCTFail("Expected the structured streaming failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "authoritative provider failure")
        }

        let connectionProvider = makeProvider(events: [failure])
        do {
            _ = try await connectionProvider.testConnection(timeout: 5)
            XCTFail("Expected the structured connection failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "authoritative provider failure")
        }
    }

    func testUnsupportedUltrafastCapturedBeforeReadinessDoesNotReviveAfterDisableReenable() async throws {
        let suiteName = "CodexCLIProviderReconciliationTests.UnsupportedUltrafast.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let unsupportedModel = try XCTUnwrap(CodexAppServerClient.remoteModel(from: [
            "id": "codex-auto-review",
            "model": "codex-auto-review",
            "displayName": "Codex Auto Review",
            "description": "Automated review",
            "isDefault": false,
            "supportedReasoningEfforts": [],
            "serviceTiers": []
        ]))
        _ = CodexDynamicModelMapper.options(
            from: [unsupportedModel],
            includeExperimentalUnsupportedTiers: true,
            provenanceDefaults: defaults
        )
        CodexExperimentalUnsupportedTierPreferences.acknowledgePublicBeta(defaults: defaults)
        XCTAssertTrue(
            CodexExperimentalUnsupportedTierPreferences.setShowsExperimentalUnsupportedTiers(
                true,
                defaults: defaults
            )
        )

        let controller = ScriptedCodexProviderController(
            events: [.turnCompleted(turnID: "turn", status: .completed)],
            unsupportedTierDefaults: defaults
        )
        let provider = CodexCLIProvider(
            defaultRequestTimeout: 5,
            maxRetries: 0,
            appServerReadyHook: {
                XCTAssertTrue(
                    CodexExperimentalUnsupportedTierPreferences.setShowsExperimentalUnsupportedTiers(
                        false,
                        defaults: defaults
                    )
                )
                XCTAssertTrue(
                    CodexExperimentalUnsupportedTierPreferences.setShowsExperimentalUnsupportedTiers(
                        true,
                        defaults: defaults
                    )
                )
            },
            unsupportedTierDefaults: defaults,
            sessionControllerFactory: { _, _ in controller }
        )

        let stream = try await provider.streamMessage(
            AIMessage(systemPrompt: "", userMessage: "prompt"),
            model: .codexCustom(name: "codex-auto-review-ultrafast")
        )
        for try await _ in stream {}
        XCTAssertEqual(controller.serviceTiers, ["<omitted>", "<omitted>"])
    }

    private func makeProvider(
        events: [CodexNativeSessionController.Event]
    ) -> CodexCLIProvider {
        CodexCLIProvider(
            defaultRequestTimeout: 5,
            testRequestTimeout: 5,
            maxRetries: 0,
            appServerReadyHook: {},
            sessionControllerFactory: { _, _ in
                ScriptedCodexProviderController(events: events)
            }
        )
    }
}

private final class ScriptedCodexProviderController: CodexSessionControlling {
    let events: AsyncStream<CodexNativeSessionController.Event>
    private(set) var serviceTiers: [String] = []
    private let unsupportedTierDefaults: UserDefaults?
    private var unsupportedTierRevocationGeneration: Int?

    init(
        events: [CodexNativeSessionController.Event],
        unsupportedTierDefaults: UserDefaults? = nil
    ) {
        self.unsupportedTierDefaults = unsupportedTierDefaults
        self.events = AsyncStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    var hasActiveThread: Bool {
        true
    }

    func ensureEventsStreamReady() {}

    func retainUnsupportedTierRevocationGeneration(_ generation: Int) {
        unsupportedTierRevocationGeneration = generation
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String
    ) async throws -> CodexNativeSessionController.SessionRef {
        .init(conversationID: "thread", rolloutPath: nil, model: nil, reasoningEffort: nil)
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        recordServiceTier(model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier)
        return .init(conversationID: "thread", rolloutPath: nil, model: nil, reasoningEffort: nil)
    }

    func startUserTurn(
        text _: String,
        images _: [AgentImageAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexTurnStartReceipt {
        recordServiceTier(model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier)
        return .init(provisionalSubmissionID: "turn")
    }

    private func recordServiceTier(
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) {
        let tier = unsupportedTierDefaults.map {
            CodexExperimentalUnsupportedTierPreferences.executionServiceTier(
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier,
                requestRevocationGeneration: unsupportedTierRevocationGeneration,
                defaults: $0
            )
        } ?? serviceTier
        serviceTiers.append(tier ?? "<omitted>")
    }

    func steerUserTurn(
        text _: String,
        images _: [AgentImageAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt {
        .init(acceptedTurnID: expectedTurnID)
    }

    func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
        .init(interruptedTurnID: expectedTurnID)
    }

    func cancelCurrentTurn() async {}
    func shutdown() async {}
    func respondToServerRequest(id _: CodexAppServerRequestID, result _: [String: Any]) async {}
}

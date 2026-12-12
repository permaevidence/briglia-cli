import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 0.2.80: the ChatGPT list trimmed to the latest of each family, and GPT-6.3
/// Astra and GPT-6.1 Terra wired like the existing models: their effort
/// ranges on every request route (Sign in with ChatGPT, the legacy
/// subscription route, an OpenAI key), the repairs each operation applies
/// with the new table, the editing family, and the research prices.
extension GPTProfileSelftest {
    static func gpt63Tests(_ t: CPTest) {
        let astra = "gpt-6.3-astra", terra = "gpt-6.1-terra"
        t.check("E the ChatGPT list is exactly GPT-6.2 Sol (default), GPT-6.3 Astra, GPT-6.1 Terra, GPT-6 Luna, in that order",
                ResponsesAdapter.subscriptionModelChoices.map(\.id) == ["gpt-6.2-sol", astra, terra, "gpt-6-luna"]
                    && ResponsesAdapter.subscriptionDefaultModel == "gpt-6.2-sol")
        let retired = ["gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-astra", "gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol"]
        t.check("E the retired models stay known (labels, validation), not listed",
                retired.allSatisfy { id in ResponsesAdapter.subscriptionKnownModels.contains { $0.id == id }
                    && !ResponsesAdapter.subscriptionModelChoices.contains { $0.id == id } })
        t.check("E efforts: GPT-6.3 Astra low…max; GPT-6.1 Terra none plus low…max; dated snapshots alike",
                ResponsesAdapter.allowedEfforts(model: astra) == ["low", "medium", "high", "xhigh", "max"]
                    && ResponsesAdapter.allowedEfforts(model: terra) == ["none", "low", "medium", "high", "xhigh", "max"]
                    && ResponsesAdapter.allowedEfforts(model: astra + "-2026-12-01") == ResponsesAdapter.allowedEfforts(model: astra)
                    && ResponsesAdapter.allowedEfforts(model: terra + "-2026-12-01") == ResponsesAdapter.allowedEfforts(model: terra))
        for model in [astra, terra, "openai/" + astra, "openai/" + terra] {
            t.check("E \(model) is in the GPT editing family", GPTModelMatcher.isGPT(model))
        }

        // The three request routes refuse the same values before sending
        // and send the accepted ones verbatim.
        let input = [ResponsesAdapter.message(role: "system", text: "p"), ResponsesAdapter.message(role: "user", text: "u")]
        func keyRoute(_ model: String, _ effort: String) -> ProviderExecutionContext {
            .responsesAPI(baseURL: "https://api.openai.com/v1", key: "synthetic-key", model: model, lane: .main, effort: effort)
        }
        func legacyRoute(_ model: String, _ effort: String) -> ProviderExecutionContext {
            var c = ProviderExecutionContext.responsesAPI(baseURL: SubscriptionEndpoint.inference, key: "synthetic-key", model: model, lane: .main, effort: effort)
            c.subscriptionGeneration = "g1"
            return c
        }
        func siwcRoute(_ model: String, _ effort: String) -> ProviderExecutionContext {
            var c = ProviderExecutionContext.responsesAPI(baseURL: SIWCEndpoint.apiBase, key: "", model: model, lane: .main, effort: effort)
            c.siwc = SIWCCredentialSource(storeDirectory: StoragePaths.configRoot.appendingPathComponent("gpt63-siwc-fixture"), clientId: "oaiappGPT63Fixture",
                                          generation: "g-fixture", epoch: 0, identityFingerprint: String(repeating: "a", count: 64))
            return c
        }
        // Refused: before any request is made, with the error naming the
        // effort and the model and giving the hint.
        func outcome(_ context: ProviderExecutionContext) -> (sent: String?, refused: Bool) {
            do {
                let request = try ResponsesAdapter(context: context).request(input: input, tools: nil)
                let object = request.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                return ((object?["reasoning"] as? [String: Any])?["effort"] as? String, false)
            } catch {
                let text = "\(error)"
                let effort = context.reasoningEffort ?? context.reasoning?.effort ?? "?"
                return (nil, text.contains("reasoning effort \(effort) for \(context.model)") && text.contains("use /effort off or a supported value"))
            }
        }
        let routes: [(String, (String, String) -> ProviderExecutionContext)] = [("OpenAI key", keyRoute), ("legacy ChatGPT", legacyRoute), ("Sign in with ChatGPT", siwcRoute)]
        for (label, route) in routes {
            for effort in ["none", "minimal"] {
                t.check("E \(label): GPT-6.3 Astra effort \(effort) is refused before sending, with the hint", outcome(route(astra, effort)).refused)
            }
            for effort in ["low", "max"] {
                t.check("E \(label): GPT-6.3 Astra effort \(effort) is sent", outcome(route(astra, effort)).sent == effort)
            }
            t.check("E \(label): GPT-6.1 Terra effort none is sent", outcome(route(terra, "none")).sent == "none")
            t.check("E \(label): GPT-6.1 Terra effort minimal is refused before sending", outcome(route(terra, "minimal")).refused)
            t.check("E \(label): GPT-6.1 Terra effort max is sent", outcome(route(terra, "max")).sent == "max")
        }

        // The existing repairs, applied with the new table (plan E.3).
        t.check("E ChatGPT /model (compatibleEffort): Astra none and minimal become low; Terra none stays, minimal becomes low; max stays",
                ResponsesAdapter.compatibleEffort("none", model: astra) == "low" && ResponsesAdapter.compatibleEffort("minimal", model: astra) == "low"
                    && ResponsesAdapter.compatibleEffort("none", model: terra) == "none" && ResponsesAdapter.compatibleEffort("minimal", model: terra) == "low"
                    && ResponsesAdapter.compatibleEffort("max", model: astra) == "max" && ResponsesAdapter.compatibleEffort("max", model: terra) == "max")
        t.check("E the activation rule (the model's first supported level, which activation applies: SIWCSelftest R5): Astra → low; Terra (minimal unsupported) → none",
                ResponsesAdapter.allowedEfforts(model: astra).first == "low" && ResponsesAdapter.allowedEfforts(model: terra).first == "none"
                    && !ResponsesAdapter.allowedEfforts(model: terra).contains("minimal"))
        t.check("E OpenCode Go (per request): minimal → low for both; Astra none dropped (endpoint default); Terra none sent",
                OpenCodeGo.compatibleEffort("minimal", for: astra) == "low" && OpenCodeGo.compatibleEffort("minimal", for: terra) == "low"
                    && OpenCodeGo.compatibleEffort("none", for: astra) == nil && OpenCodeGo.compatibleEffort("none", for: terra) == "none")

        // "Other model…" in the terminal wizard: a preset id, new or older,
        // is that preset; anything else is a custom model. (`typedIsPreset`
        // is what the wizard's Other sets its preset flag from; with it set
        // the wizard asks no vision question.)
        t.check("E the wizard's preset test for Other (typedIsPreset): GPT-6.3 Astra, GPT-6.1 Terra and GPT-6 Luna typed are presets; a custom id is not",
                SetupWizard.typedIsPreset("openai/gpt-6.3-astra") && SetupWizard.typedIsPreset("openai/gpt-6.1-terra")
                    && SetupWizard.typedIsPreset("openai/gpt-6-luna") && !SetupWizard.typedIsPreset("moonshotai/kimi-k3"))

        // OpenRouter: both are presets now (native-image vision, the OpenAI
        // host as their default, outside the remembered-host limit).
        for id in ["openai/gpt-6.3-astra", "openai/gpt-6.1-terra"] {
            t.check("E OpenRouter \(id): a preset (vision as presets have it), /orprovider default's host OpenAI, not counted toward the remembered-host limit",
                    OpenRouterPresets.preset(forModel: id)?.autoHost == "openai" && OpenRouterPresets.isCatalogModel(id))
        }

        // Research prices (OpenAI's pages, 2026-12-12), and the family match.
        t.check("E rates: GPT-6.3 Astra $8 / $40, GPT-6.1 Terra $1 / $5; dated, openai/ and -pro variants resolve to the family; GPT-6.2 Astra unchanged",
                ResearchSpend.rates(forOpenAIModel: astra) == (8.0, 40.0) && ResearchSpend.rates(forOpenAIModel: terra) == (1.0, 5.0)
                    && ResearchSpend.rates(forOpenAIModel: astra + "-2026-12-01") == (8.0, 40.0)
                    && ResearchSpend.rates(forOpenAIModel: "openai/" + terra) == (1.0, 5.0)
                    && ResearchSpend.rates(forOpenAIModel: astra + "-pro") == (8.0, 40.0)
                    && ResearchSpend.rates(forOpenAIModel: "gpt-6.2-astra") == (8.0, 40.0))
    }
}

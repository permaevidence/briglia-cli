import Foundation

/// Owner decision 2026-09-25: on the OpenRouter lane Briglia needs only the
/// OpenRouter key. The menu must not require (or ask first for) an OpenAI
/// key there, must show voice & images as working "via OpenRouter", and must
/// keep the OpenAI key required on OpenCode Go and the local/other lane.
@MainActor
extension MenuSelftestContext {

    func openRouterLaneWithoutOpenAI() async {
        let w = world()
        let wf = await make(w)
        var r = await act(wf, ["action": "lane", "lane": "openrouter"])
        check("or-media: choosing OpenRouter does not make the OpenAI key required",
              ok(r) && ai(wf)["planned"] as? String == "openrouter" && ai(wf)["openai_required"] as? Bool == false
              && step(wf, "openai")["required"] as? Bool == false && !wf.missingRequired.contains(.openai)
              && step(wf, "openai")["title"] as? String == "Voice & images")
        check("or-media: before OpenRouter runs, voice & images are not claimed as working",
              ai(wf)["media_via"] is NSNull && !done(wf, "openai"))

        r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
        check("or-media: with OpenRouter running and no OpenAI key, voice & images show as done via OpenRouter",
              ok(r) && ai(wf)["active"] as? String == "openrouter" && ai(wf)["media_via"] as? String == "openrouter"
              && done(wf, "openai") && step(wf, "openai")["summary"] as? String == "Via OpenRouter"
              && step(wf, "openai")["required"] as? Bool == false)
        await act(wf, ["action": "lang", "lang": "it"])
        check("or-media: the Italian dashboard says Tramite OpenRouter",
              step(wf, "openai")["summary"] as? String == "Tramite OpenRouter" && step(wf, "openai")["title"] as? String == "Voce e immagini")
        await act(wf, ["action": "lang", "lang": "en"])

        r = await act(wf, ["action": "key", "kind": "openai", "key": w.good["openai"]!])
        check("or-media: an optional OpenAI key can still be added on OpenRouter; it then serves voice & images",
              ok(r) && ai(wf)["media_via"] as? String == "openai" && (step(wf, "openai")["summary"] as? String ?? "").hasPrefix("Key ")
              && msg(r).contains("Voice messages") && !msg(r).contains("Web research"))
        r = await act(wf, ["action": "key_remove", "kind": "openai"])
        check("or-media: the OpenAI key can be removed on OpenRouter, and voice & images fall back to OpenRouter",
              ok(r) && msg(r).contains("through OpenRouter") && ai(wf)["media_via"] as? String == "openrouter" && done(wf, "openai"))

        // The other paid lanes keep the OpenAI key required.
        for lane in ["opencode", "local"] {
            let w2 = world()
            let wf2 = await make(w2)
            let r2 = await act(wf2, ["action": "lane", "lane": lane])
            check("or-media: \(lane) still requires the OpenAI key",
                  ok(r2) && ai(wf2)["openai_required"] as? Bool == true && wf2.missingRequired.contains(.openai))
        }
        check("or-media: lane rule — only OpenCode Go and local/other need OpenAI",
              MenuLane.allCases.filter(\.needsOpenAI) == [.opencode, .local])
    }

    /// 0.2.76, follow-up 19: any saved OpenRouter key serves voice and images
    /// whatever lane runs, so a ChatGPT user needs no OpenAI key; on OpenCode
    /// Go and servers the OpenAI key still reads web pages, so completion
    /// keeps requiring it.
    func openRouterKeyOnEveryLane() async {
        let w = world()
        w.snap.chatgpt = .signedIn(active: true, model: "gpt-6-sol", effort: "high", generation: "g0")
        w.snap.activeProfile = "chatgpt"
        let wf = await make(w)
        check("or-media (0.2.76): on ChatGPT with no key, voice & images are optional and not claimed",
              ai(wf)["active"] as? String == "chatgpt" && ai(wf)["media_via"] is NSNull && step(wf, "openai")["required"] as? Bool == false
              && !done(wf, "openai") && step(wf, "openai")["summary"] as? String == "Not set")
        var r = await act(wf, ["action": "lane", "lane": "openrouter"])
        r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
        check("or-media (0.2.76): adding OpenRouter on ChatGPT keeps ChatGPT in use and says voice and images now go through it",
              ok(r) && ai(wf)["active"] as? String == "chatgpt" && msg(r).hasPrefix("Saved. Voice messages and images now go through it."), msg(r))
        check("or-media (0.2.76): voice & images then show as done via OpenRouter on ChatGPT",
              ai(wf)["media_via"] as? String == "openrouter" && done(wf, "openai") && step(wf, "openai")["summary"] as? String == "Via OpenRouter"
              && step(wf, "openai")["required"] as? Bool == false && !wf.missingRequired.contains(.openai))
        r = await act(wf, ["action": "key", "kind": "openai", "key": w.good["openai"]!])
        check("or-media (0.2.76): an OpenAI key added on ChatGPT wins for voice & images", ok(r) && ai(wf)["media_via"] as? String == "openai")
        r = await act(wf, ["action": "key_remove", "kind": "openai"])
        check("or-media (0.2.76): removing it on ChatGPT falls back to the OpenRouter key, voice and images",
              ok(r) && msg(r) == "Key removed. Voice messages and images now go through OpenRouter." && ai(wf)["media_via"] as? String == "openrouter")
        check("or-media (0.2.76): the page is told the image and OCR routes (OpenRouter here)",
              ai(wf)["image_via"] as? String == "openrouter" && ai(wf)["ocr_via"] as? String == "openrouter")
        // Images staying on Gemini (a Google key): the replies name voice only.
        w.imageViaOverride = .gemini
        r = await act(wf, ["action": "key", "kind": "openai", "key": w.good["openai"]!])
        r = await act(wf, ["action": "key_remove", "kind": "openai"])
        check("or-media (0.2.76): with images on Gemini the removal reply names voice only",
              ok(r) && msg(r) == "Key removed. Voice messages now go through OpenRouter.", msg(r))
        w.imageViaOverride = nil


        // Opened from Voice & images with nothing in use yet: saving the key
        // never makes OpenRouter the AI Briglia thinks with.
        let w3 = world()
        let wf3 = await make(w3)
        r = await act(wf3, ["action": "lane", "lane": "openrouter", "purpose": "media"])
        check("or-media (0.2.76): a lane opened from Voice & images is marked so",
              ok(r) && wf3.plannedForMedia && ai(wf3)["planned"] as? String == "openrouter" && ai(wf3)["active"] is NSNull)
        r = await act(wf3, ["action": "provider_key", "profile": "openrouter", "key": w3.good["openrouter"]!])
        check("or-media (0.2.76): saving it with nothing in use does not switch the AI Briglia thinks with",
              ok(r) && ai(wf3)["active"] is NSNull && w3.snap.activeProfile == nil
              && msg(r).hasPrefix("Saved. Voice messages and images now go through it."), msg(r))
        r = await act(wf3, ["action": "lane", "lane": "openrouter"])
        check("or-media (0.2.76): opening the lane any other way is an ordinary lane setup again", ok(r) && !wf3.plannedForMedia)

        // OpenCode Go in use without the OpenAI key: an OpenRouter key never
        // completes the required row (v0.2.75's requirement stands).
        let w2 = world()
        w2.snap.activeProfile = "opencode"
        w2.snap.providers["opencode"] = MenuSnapshot.Provider(configured: true, model: OpenCodeGo.defaultModel, effort: "high")
        w2.snap.providers["openrouter"] = MenuSnapshot.Provider(configured: true, model: MenuWorkflow.openRouterDefaultModel, effort: "high")
        let wf2 = await make(w2)
        check("or-media (0.2.76): on OpenCode Go an OpenRouter key does not complete the required OpenAI row",
              ai(wf2)["active"] as? String == "opencode" && ai(wf2)["openai_required"] as? Bool == true
              && ai(wf2)["media_via"] as? String == "openrouter" && !done(wf2, "openai")
              && wf2.missingRequired.contains(.openai) && step(wf2, "openai")["summary"] as? String == "Not set"
              && step(wf2, "openai")["title"] as? String == "OpenAI key")
    }
}

import Foundation

extension BrigliaLinkSelfCheck {
    /// The control messages: one closed schema per type.
    static func checkControl(_ log: CheckLog) {
        controlSamples(log)
        controlRefusals(log)
        controlRules(log)
        controlTransport(log)
        controlSecrets(log)
    }

    /// One valid message of every type, as its JSON content.
    static let controlSamples: [(ControlType, String)] = [
        (.pairRequest, "{\"t\":\"pair_request\",\"secret\":\"AAAAAAAAAAAAAAAAAAAAAA\",\"name\":\"iPhone di Matteo\",\"app\":\"1.0\",\"platform\":\"ios\"}"),
        (.pairOK, "{\"t\":\"pair_ok\",\"pairing\":1,\"wipe\":0}"),
        (.hello, "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\"}"),
        (.hello, "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\",\"s\":12}"),
        (.hello, "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\",\"echo\":\"0f0e0d0c0b0a09080706050403020100\",\"wipe\":2,\"floor\":3,\"cutoff\":4,\"high\":9,\"accepted\":5,\"pairing\":1}"),
        (.reconcile, "{\"t\":\"sync\",\"echo\":\"000102030405060708090a0b0c0d0e0f\",\"have\":7,\"wipe\":2}"),
        (.ack, "{\"t\":\"ack\",\"upto\":7}"),
        (.ack, "{\"t\":\"ack\",\"mid\":\"m-1\",\"gen\":2,\"seq\":3,\"state\":\"result\",\"ok\":true,\"code\":\"done\"}"),
        (.ack, "{\"t\":\"ack\",\"mid\":\"r-1\",\"state\":\"in_progress\"}"),
        (.status, "{\"t\":\"status\",\"state\":\"working\",\"text\":\"Reading files\"}"),
        (.presence, "{\"t\":\"presence\",\"state\":\"active\"}"),
        (.menu, "{\"t\":\"menu\",\"text\":\"Update available\",\"buttons\":[{\"label\":\"Update\",\"line\":\"/upgrade\"}]}"),
        (.command, "{\"t\":\"command\",\"id\":\"c-1\",\"line\":\"/keepsummaries 10\"}"),
        (.routeSet, "{\"t\":\"route_set\",\"id\":\"r-1\",\"model\":\"openai/gpt-6-luna\",\"expect\":{\"provider\":\"openrouter\",\"model\":\"deepseek/deepseek-v4.1-flash-1017\"}}"),
        (.stop, "{\"t\":\"stop\",\"id\":\"s-1\"}"),
        (.result, "{\"t\":\"result\",\"id\":\"c-1\",\"ok\":true,\"code\":\"done\",\"lines\":[\"Kept 10 summaries.\"]}"),
        (.stateGet, "{\"t\":\"state_get\",\"id\":\"g-1\",\"sections\":[\"status\",\"providers\"]}"),
        (.state, "{\"t\":\"state\",\"id\":\"g-1\",\"v\":1,\"sections\":{\"status\":{\"model\":\"x\"}}}"),
        (.stateChanged, "{\"t\":\"state_changed\",\"sections\":[\"settings\"]}"),
        (.keyAdd, "{\"t\":\"key_add\",\"id\":\"k-1\",\"provider\":\"openrouter\",\"key\":\"sk-or-synthetic-0000\"}"),
        (.keyReplace, "{\"t\":\"key_replace\",\"id\":\"k-2\",\"provider\":\"openai\",\"key\":\"sk-synthetic-0000\",\"model\":\"gpt-6-luna\",\"expect\":{\"revision\":\"rev-1\"}}"),
        (.serverCheck, "{\"t\":\"server_check\",\"id\":\"v-1\",\"address\":\"http://127.0.0.1:8080/v1\"}"),
        (.serverSave, "{\"t\":\"server_save\",\"id\":\"v-2\",\"name\":\"Home\",\"address\":\"http://127.0.0.1:8080/v1\",\"model\":\"local\",\"protocol\":\"chat\"}"),
        (.removal, "{\"t\":\"remove\",\"id\":\"x-1\",\"server\":\"srv-1\",\"expect\":{\"revision\":\"rev-2\"}}"),
        (.signIn, "{\"t\":\"siwc\",\"id\":\"w-1\",\"action\":\"start\"}"),
        (.signIn, "{\"t\":\"siwc\",\"id\":\"w-2\",\"action\":\"finish\",\"address\":\"http://localhost:1455/auth/callback?code=synthetic\",\"expect\":{\"attempt\":\"a-1\"}}"),
        (.computerLogin, "{\"t\":\"chatgpt_computer_login\",\"id\":\"l-1\",\"action\":\"logout\",\"expect\":{\"route\":\"computer\",\"generation\":3}}"),
        (.providerResult, "{\"t\":\"provider_result\",\"id\":\"k-1\",\"ok\":false,\"code\":\"key_refused\"}"),
        (.pushRegister, "{\"t\":\"push_register\",\"id\":\"p-1\",\"token\":\"00ff\",\"capability\":\"cap\",\"environment\":\"sandbox\"}"),
        (.relays, "{\"t\":\"relays\",\"version\":2,\"set\":[\"wss://relay.example\"]}"),
        (.unpair, "{\"t\":\"unpair\"}"),
        (.unpaired, "{\"t\":\"unpaired\"}"),
        (.wipe, "{\"t\":\"wipe\",\"gen\":3}"),
    ]

    private static func controlSamples(_ log: CheckLog) {
        for (index, (type, text)) in controlSamples.enumerated() {
            let message = try? ControlMessage(content: text)
            log.check("CT1 a valid \(type.rawValue) is read and written back byte for byte (sample \(index + 1))",
                      message?.type == type && sameBytes(message?.encoded(), text))
        }
        let covered = Set(controlSamples.map { $0.0 })
        log.check("CT2 there is a sample for every one of the \(ControlType.allCases.count) types", ControlType.allCases.allSatisfy { covered.contains($0) })
        log.check("CT3 the types are the plan's twenty-eight", ControlType.allCases.count == 28)
        let shuffled = try? ControlMessage(content: "{\"line\":\"/prune\",\"id\":\"c\",\"t\":\"command\"}")
        log.check("CT4 members in another order are read and written in the table's order", sameBytes(shuffled?.encoded(), "{\"t\":\"command\",\"id\":\"c\",\"line\":\"/prune\"}"))
        let built = try? ControlMessage(.command, [.text("line", "/prune"), .text("id", "c")])
        log.check("CT5 a built message equals the one that is read", built == shuffled && built?.requestID == "c" && built?.text("line") == "/prune")
        let nested = try? ControlMessage(content: "{\"t\":\"route_set\",\"id\":\"r\",\"effort\":\"high\",\"expect\":{\"model\":\"m\",\"provider\":\"openrouter\"}}")
        log.check("CT6 a nested record is written in its table's order too", sameBytes(nested?.encoded(), "{\"t\":\"route_set\",\"id\":\"r\",\"effort\":\"high\",\"expect\":{\"provider\":\"openrouter\",\"model\":\"m\"}}"))
    }

    private static func controlRefusals(_ log: CheckLog) {
        let cases: [(String, String, ControlFailure)] = [
            ("not JSON", "ciao", .json(.unexpectedCharacter)), ("an array", "[]", .notAnObject), ("without a type", "{\"id\":\"c\"}", .missingType),
            ("with a number for the type", "{\"t\":1}", .missingType), ("of an unknown type", "{\"t\":\"reboot\"}", .unknownType),
            ("of a type in upper case", "{\"t\":\"STOP\",\"id\":\"s\"}", .unknownType),
            ("of a type that only looks like stop", "{\"t\":\"\u{0455}top\",\"id\":\"s\"}", .unknownType),
            ("with two types", "{\"t\":\"stop\",\"t\":\"stop\",\"id\":\"s\"}", .json(.duplicateName)),
            ("with a member the type does not define", "{\"t\":\"stop\",\"id\":\"s\",\"force\":true}", .unexpectedField),
            ("with a member that only looks like id", "{\"t\":\"stop\",\"id\":\"s\",\"\u{0456}d\":\"x\"}", .unexpectedField),
            ("without a required field", "{\"t\":\"command\",\"id\":\"c\"}", .missing("line")),
            ("with a number where text is due", "{\"t\":\"command\",\"id\":\"c\",\"line\":7}", .shape("line")),
            ("with text of too many bytes", "{\"t\":\"command\",\"id\":\"c\",\"line\":\"" + String(repeating: "x", count: 513) + "\"}", .shape("line")),
            ("with an id that has a space", "{\"t\":\"stop\",\"id\":\"a b\"}", .shape("id")),
            ("with an empty id", "{\"t\":\"stop\",\"id\":\"\"}", .shape("id")),
            ("with an id of 65 bytes", "{\"t\":\"stop\",\"id\":\"" + String(repeating: "i", count: 65) + "\"}", .shape("id")),
            ("with a word outside the choice", "{\"t\":\"presence\",\"state\":\"asleep\"}", .shape("state")),
            ("with a choice in upper case", "{\"t\":\"presence\",\"state\":\"Active\"}", .shape("state")),
            ("with a challenge that is not 32 hex characters", "{\"t\":\"hello\",\"n\":\"abc\"}", .shape("n")),
            ("with an upper-case challenge", "{\"t\":\"hello\",\"n\":\"000102030405060708090A0B0C0D0E0F\"}", .shape("n")),
            ("with a negative number", "{\"t\":\"ack\",\"upto\":-1}", .shape("upto")),
            ("with a number above 2^53-1", "{\"t\":\"ack\",\"upto\":9007199254740992}", .shape("upto")),
            ("with text for a flag", "{\"t\":\"result\",\"id\":\"c\",\"ok\":\"true\",\"code\":\"done\",\"lines\":[]}", .shape("ok")),
            ("with a list that is too long", "{\"t\":\"state_get\",\"id\":\"g\",\"sections\":[\"status\",\"status\",\"status\",\"status\",\"status\",\"status\",\"status\",\"status\",\"status\"]}", .shape("sections")),
            ("with a list of the wrong things", "{\"t\":\"state_get\",\"id\":\"g\",\"sections\":[\"secrets\"]}", .shape("sections")),
            ("with a record that has an extra member", "{\"t\":\"remove\",\"id\":\"x\",\"server\":\"s\",\"expect\":{\"revision\":\"r\",\"force\":1}}", .shape("expect")),
            ("with a record that lacks a member", "{\"t\":\"remove\",\"id\":\"x\",\"server\":\"s\",\"expect\":{}}", .shape("expect")),
            ("with a state section this protocol does not have", "{\"t\":\"state\",\"id\":\"g\",\"v\":1,\"sections\":{\"secrets\":{}}}", .shape("sections")),
            ("with a state section that is not an object", "{\"t\":\"state\",\"id\":\"g\",\"v\":1,\"sections\":{\"status\":\"ok\"}}", .shape("sections")),
            ("with a key that has a space", "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openrouter\",\"key\":\"sk or\"}", .shape("key")),
            ("with a provider that takes no key", "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"chatgpt\",\"key\":\"sk\"}", .shape("provider")),
            ("with a wipe generation of 0", "{\"t\":\"wipe\",\"gen\":0}", .shape("gen")),
            ("with a field on a type that has none", "{\"t\":\"unpair\",\"why\":\"x\"}", .unexpectedField),
        ]
        for (index, (what, text, failure)) in cases.enumerated() {
            log.refused("CT7 a control message \(what) is refused (case \(index + 1))", failure) { _ = try ControlMessage(content: text) }
        }
        log.refused("CT8 a control message of more bytes than a layer holds is refused unparsed", ControlFailure.tooLarge) {
            _ = try ControlMessage(content: "{\"t\":\"unpair\"}" + String(repeating: " ", count: ControlMessage.maximumBytes))
        }
        log.refused("CT9 the builder refuses what the reader refuses", ControlFailure.shape("line")) {
            _ = try ControlMessage(.command, [.text("id", "c"), .number("line", 7)])
        }
        log.refused("CT9 also a field the type does not define", ControlFailure.unexpectedField) {
            _ = try ControlMessage(.stop, [.text("id", "s"), .flag("force", true)])
        }
    }

    private static func controlRules(_ log: CheckLog) {
        let cases: [(String, String, String)] = [
            ("an ack that is cumulative and about an item", "{\"t\":\"ack\",\"upto\":1,\"mid\":\"m\",\"state\":\"message\"}", "ack shape"),
            ("an empty ack", "{\"t\":\"ack\"}", "ack shape"),
            ("an answer without a state", "{\"t\":\"ack\",\"mid\":\"m\"}", "ack answer"),
            ("an answer with a number and no generation", "{\"t\":\"ack\",\"mid\":\"m\",\"seq\":1,\"state\":\"message\"}", "ack number"),
            ("a hello with reconciliation data and no echo", "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\",\"wipe\":1,\"floor\":0,\"cutoff\":0,\"high\":0,\"accepted\":0,\"pairing\":1}", "hello data"),
            ("a hello with half the reconciliation data", "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\",\"echo\":\"000102030405060708090a0b0c0d0e0f\",\"wipe\":1}", "hello data"),
            ("a hello that numbers a session and echoes one", "{\"t\":\"hello\",\"n\":\"000102030405060708090a0b0c0d0e0f\",\"s\":1,\"echo\":\"000102030405060708090a0b0c0d0e0f\"}", "hello session"),
            ("a server edit without what it expects", "{\"t\":\"server_save\",\"id\":\"v\",\"server\":\"srv-1\",\"name\":\"n\",\"address\":\"http://h\",\"model\":\"m\",\"protocol\":\"chat\"}", "server expect"),
            ("a new server with an expectation", "{\"t\":\"server_save\",\"id\":\"v\",\"expect\":{\"address\":\"http://h\",\"revision\":\"r\"},\"name\":\"n\",\"address\":\"http://h\",\"model\":\"m\",\"protocol\":\"chat\"}", "server expect"),
            ("a removal of a provider and a server", "{\"t\":\"remove\",\"id\":\"x\",\"provider\":\"openai\",\"server\":\"srv-1\",\"expect\":{\"revision\":\"r\"}}", "remove target"),
            ("a removal of nothing", "{\"t\":\"remove\",\"id\":\"x\",\"expect\":{\"revision\":\"r\"}}", "remove target"),
            ("a sign-in finish without the address", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"finish\"}", "siwc address"),
            ("a sign-in start with an address", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"start\",\"address\":\"http://localhost/x\"}", "siwc address"),
            ("a route change that changes nothing", "{\"t\":\"route_set\",\"id\":\"r\",\"expect\":{}}", "route change"),
            ("a key for OpenAI without a model", "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openai\",\"key\":\"sk-synthetic\"}", "key model"),
            ("a new key for OpenCode without a model", "{\"t\":\"key_replace\",\"id\":\"k\",\"provider\":\"opencode\",\"key\":\"sk-synthetic\",\"expect\":{\"revision\":\"r\"}}", "key model"),
            ("a sign-in 'use' that does not say which login", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"use\"}", "siwc expect"),
            ("a sign-in 'logout' that names the route only", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"logout\",\"expect\":{\"route\":\"official\"}}", "siwc expect"),
            ("a sign-in 'cancel' that does not say which attempt", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"cancel\"}", "siwc expect"),
            ("a sign-in finish that names a login, not its attempt", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"finish\",\"address\":\"http://localhost/x\",\"expect\":{\"route\":\"official\",\"client\":\"c\",\"generation\":1}}", "siwc expect"),
            ("a sign-in start that expects something", "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"start\",\"expect\":{\"attempt\":\"a\"}}", "siwc expect"),
        ]
        for (index, (what, text, rule)) in cases.enumerated() {
            log.refused("CT10 \(what) is refused (case \(index + 1))", ControlFailure.rule(rule)) { _ = try ControlMessage(content: text) }
        }
        let whole = [
            "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openai\",\"key\":\"sk-synthetic\",\"model\":\"gpt-6-luna\"}",
            "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openrouter\",\"key\":\"sk-or-synthetic\"}",
            "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"use\",\"expect\":{\"route\":\"official\",\"client\":\"c\",\"generation\":1}}",
            "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"logout\",\"expect\":{\"generation\":2,\"client\":\"c\",\"route\":\"official\"}}",
            "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"cancel\",\"expect\":{\"attempt\":\"a\"}}",
            "{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"status\"}",
        ]
        log.check("CT18 the same requests with what the plan requires are accepted: a model for OpenAI, none needed for OpenRouter, the login or the attempt a sign-in action was issued against",
                  whole.allSatisfy { (try? ControlMessage(content: $0)) != nil })
    }

    private static func controlTransport(_ log: CheckLog) {
        func message(_ text: String) -> ControlMessage? { try? ControlMessage(content: text) }
        func sample(_ type: ControlType, _ index: Int = 0) -> ControlMessage? {
            let found = controlSamples.filter { $0.0 == type }
            return found.count > index ? message(found[index].1) : nil
        }
        // (type, sample index, from the phone, from the assistant)
        let table: [(ControlType, Int, ControlTransport?, ControlTransport?)] = [
            (.pairRequest, 0, .durable, nil), (.pairOK, 0, nil, .durable), (.hello, 0, .durable, .durable),
            (.reconcile, 0, .durable, .durable), (.ack, 0, .ephemeral, nil), (.ack, 1, nil, .durable), (.ack, 2, nil, .durable),
            (.status, 0, nil, .ephemeral), (.presence, 0, .ephemeral, nil), (.menu, 0, nil, .numbered),
            (.command, 0, .numbered, nil), (.routeSet, 0, .numbered, nil), (.stop, 0, .numbered, nil),
            (.result, 0, nil, .numbered), (.stateGet, 0, .durable, nil), (.state, 0, nil, .durable),
            (.stateChanged, 0, nil, .ephemeral), (.keyAdd, 0, .durable, nil), (.keyReplace, 0, .durable, nil),
            (.serverCheck, 0, .durable, nil), (.serverSave, 0, .numbered, nil), (.removal, 0, .numbered, nil),
            (.hello, 1, .durable, .durable), (.hello, 2, .durable, .durable), (.signIn, 0, .numbered, nil), (.signIn, 1, .durable, nil), (.computerLogin, 0, .numbered, nil),
            (.providerResult, 0, nil, .numbered), (.pushRegister, 0, .numbered, nil), (.relays, 0, nil, .numbered),
            (.unpair, 0, .durable, nil), (.unpaired, 0, nil, .durable), (.wipe, 0, nil, .durable),
        ]
        for (type, index, phone, assistant) in table {
            let found = sample(type, index)
            log.check("CT11 \(type.rawValue) (sample \(index + 1)) travels as the table says, from each side",
                      found != nil && found?.transport(sentBy: .phone) == phone && found?.transport(sentBy: .assistant) == assistant)
        }
        log.check("CT12 every type is in the transport table", ControlType.allCases.allSatisfy { type in table.contains { $0.0 == type } })
        let withKey = message("{\"t\":\"server_save\",\"id\":\"v\",\"name\":\"n\",\"address\":\"http://h\",\"key\":\"sk-synthetic\",\"model\":\"m\",\"protocol\":\"chat\"}")
        let checkWithKey = message("{\"t\":\"server_check\",\"id\":\"v\",\"address\":\"http://h\",\"key\":\"sk-synthetic\"}")
        let status = message("{\"t\":\"siwc\",\"id\":\"w\",\"action\":\"status\"}")
        let classes: [(String, ControlMessage?, RequestClass?, ControlTransport?)] = [
            ("command", sample(.command), .mutation, .numbered), ("route_set", sample(.routeSet), .mutation, .numbered),
            ("stop", sample(.stop), .mutation, .numbered), ("remove", sample(.removal), .mutation, .numbered),
            ("server_save without a key", sample(.serverSave), .mutation, .numbered),
            ("server_save with a key", withKey, .secretMutation, .durable),
            ("siwc start", sample(.signIn, 0), .mutation, .numbered), ("siwc finish", sample(.signIn, 1), .secretMutation, .durable),
            ("siwc status", status, .inquiry, .durable), ("chatgpt_computer_login", sample(.computerLogin), .mutation, .numbered),
            ("push_register", sample(.pushRegister), .mutation, .numbered), ("key_add", sample(.keyAdd), .secretMutation, .durable),
            ("key_replace", sample(.keyReplace), .secretMutation, .durable), ("state_get", sample(.stateGet), .inquiry, .durable),
            ("server_check without a key", sample(.serverCheck), .inquiry, .durable),
            ("server_check with a key", checkWithKey, .secretInquiry, .durable),
            ("hello", sample(.hello), nil, .durable), ("presence", sample(.presence), nil, .ephemeral),
        ]
        for (what, found, expected, transport) in classes {
            log.check("CT13 \(what) is classified as plan §3.9 says", found != nil && found?.requestClass == expected && found?.transport(sentBy: .phone) == transport)
        }
        // The rule the two tables must keep: a secret is never numbered.
        let phoneSamples = controlSamples.compactMap { message($0.1) } + [withKey, checkWithKey].compactMap { $0 }
        log.check("CT14 no message that carries a secret travels in the numbered stream",
                  phoneSamples.allSatisfy { !$0.carriesSecret || $0.transport(sentBy: .phone) != .numbered })
        log.check("CT15 every mutation without a secret is numbered, every one with a secret is not",
                  phoneSamples.allSatisfy { sample in
                      switch sample.requestClass {
                      case .mutation?: return sample.transport(sentBy: .phone) == .numbered
                      case .secretMutation?, .secretInquiry?: return sample.transport(sentBy: .phone) == .durable && sample.carriesSecret
                      default: return true
                      }
                  })
    }

    private static func controlSecrets(_ log: CheckLog) {
        let canary = "sk-or-CANARY-7f3a9c"
        let messages = [
            try? ControlMessage(.keyAdd, [.text("id", "k"), .text("provider", "openrouter"), .text("key", canary)]),
            try? ControlMessage(.signIn, [
                .text("id", "w"), .text("action", "finish"), .text("address", "http://localhost/" + canary),
                .init("expect", .object([.text("attempt", "a-1")])),
            ]),
            try? ControlMessage(.pairRequest, [.text("secret", "CANARYAAAAAAAAAAAAAAAA"), .text("name", "x"), .text("app", "1"), .text("platform", "ios")]),
        ].compactMap { $0 }
        log.check("CT16 the summary of a message names its fields and shows no value",
                  messages.count == 3 && messages.allSatisfy { !$0.summary.contains("CANARY") && $0.carriesSecret }
                      && sameBytes(messages.first?.summary, "key_add{id,provider,key}"))
        var leaked = false
        let attempts = [
            "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openrouter\",\"key\":\"" + canary + " \"}",
            "{\"t\":\"key_add\",\"id\":\"k\",\"provider\":\"openrouter\",\"key\":\"x\",\"" + canary + "\":1}",
            "{\"t\":\"key_add\",\"id\":\"" + canary + " \",\"provider\":\"openrouter\",\"key\":\"x\"}",
            "{\"t\":\"" + canary + "\"}",
        ]
        for text in attempts {
            do {
                _ = try ControlMessage(content: text)
                leaked = true
            } catch {
                if "\(error)".contains("CANARY") { leaked = true }
            }
        }
        log.check("CT17 a refusal never contains the sender's text: not a value, not a member name, not a type name", !leaked)
    }
}

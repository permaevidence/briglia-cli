extension BrigliaLinkSelfCheck {
    static func checkJSON(_ log: CheckLog) {
        checkJSONAccepted(log)
        checkJSONRefused(log)
    }

    private static func checkJSONAccepted(_ log: CheckLog) {
        // (text read, compact text written back)
        let cases: [(String, String)] = [
            ("null", "null"), ("true", "true"), ("false", "false"), ("0", "0"), ("-0", "0"), ("-12", "-12"),
            ("9223372036854775807", "9223372036854775807"), ("-9223372036854775808", "-9223372036854775808"),
            ("\"\"", "\"\""), ("[]", "[]"), ("{}", "{}"),
            (" [ 1 , \"a\" , [ ] , { } ] ", "[1,\"a\",[],{}]"),
            ("{\"b\":1,\"a\":[true,null]}", "{\"b\":1,\"a\":[true,null]}"),
            ("\"\\u0041\\u00e8\\u65e5\"", "\"Aè日\""),
            ("\"\\ud83d\\udc34\"", "\"🐴\""),
            ("\"\\/\"", "\"/\""),
            ("\"\\n\\r\\t\\b\\f\\\"\\\\\"", "\"\\n\\r\\t\\b\\f\\\"\\\\\""),
            ("\"\\u0000\\u0001\\u001f\"", "\"\\u0000\\u0001\\u001f\""),
            ("\"\u{7f}\u{2028}\u{2029}<>&\"", "\"\u{7f}\u{2028}\u{2029}<>&\""),
        ]
        for (index, (text, expected)) in cases.enumerated() {
            let parsed = try? LinkJSON.parse(text, maximumBytes: 1_000)
            log.check("J1 valid JSON case \(index + 1) reads and writes back compact", sameBytes(parsed?.encoded(), expected),
                      "got \(parsed?.encoded() ?? "a refusal")")
        }
        let object = try? LinkJSON.parse("{\"z\":1,\"a\":2,\"m\":3}", maximumBytes: 100)
        log.check("J2 object members keep their order", object?.members?.map { $0.name } == ["z", "a", "m"])
        log.check("J3 member lookup", object?.member("a")?.integerValue == 2 && object?.member("q") == nil)
        let nested = String(repeating: "[", count: LinkJSON.maximumDepth + 1) + String(repeating: "]", count: LinkJSON.maximumDepth + 1)
        log.check("J4 nesting up to the limit is read", (try? LinkJSON.parse(nested, maximumBytes: 1_000)) != nil)
        log.check("J5 exactly the size limit is read", (try? LinkJSON.parse("\"abcd\"", maximumBytes: 6)) != nil)
    }

    private static func checkJSONRefused(_ log: CheckLog) {
        let cases: [(String, LinkJSON.Failure)] = [
            ("", .unexpectedEnd), ("   ", .unexpectedEnd), ("nul", .unexpectedEnd), ("nulL", .unexpectedCharacter),
            ("1.5", .invalidNumber), ("1e3", .invalidNumber), ("1E3", .invalidNumber), ("01", .invalidNumber),
            ("-", .invalidNumber), ("9223372036854775808", .invalidNumber), ("+1", .unexpectedCharacter),
            ("[1,]", .unexpectedCharacter), ("[1 2]", .unexpectedCharacter), ("[1", .unexpectedEnd),
            ("{\"a\":1,}", .unexpectedCharacter), ("{\"a\" 1}", .unexpectedCharacter), ("{a:1}", .unexpectedCharacter),
            ("{\"a\":1,\"a\":2}", .duplicateName), ("{\"a\":1,\"\\u0061\":2}", .duplicateName),
            ("\"abc", .unexpectedEnd), ("\"a\nb\"", .invalidString), ("\"a\tb\"", .invalidString),
            ("\"\\x\"", .invalidString), ("\"\\u12\"", .unexpectedEnd), ("\"\\u12zz\"", .invalidString),
            ("\"\\ud83d\"", .invalidString), ("\"\\ud83dx\"", .invalidString), ("\"\\udc34\"", .invalidString),
            ("\"\\ud83d\\u0041\"", .invalidString),
            ("1 2", .trailingCharacters), ("{} x", .trailingCharacters), ("[]]", .trailingCharacters),
            ("'a'", .unexpectedCharacter), ("NaN", .unexpectedCharacter), ("// x\n1", .unexpectedCharacter),
        ]
        for (index, (text, expected)) in cases.enumerated() {
            log.refused("J6 invalid JSON case \(index + 1) is refused as \(expected)", expected) {
                _ = try LinkJSON.parse(text, maximumBytes: 1_000)
            }
        }
        let tooDeep = String(repeating: "[", count: LinkJSON.maximumDepth + 2) + String(repeating: "]", count: LinkJSON.maximumDepth + 2)
        log.refused("J7 nesting beyond the limit is refused", LinkJSON.Failure.tooDeep) {
            _ = try LinkJSON.parse(tooDeep, maximumBytes: 1_000)
        }
        log.refused("J8 one byte over the size limit is refused", LinkJSON.Failure.tooLarge) {
            _ = try LinkJSON.parse("\"abcd\"", maximumBytes: 5)
        }
        log.refused("J9 bytes that are not UTF-8 are refused", LinkJSON.Failure.invalidUTF8) {
            _ = try LinkJSON.parse(bytes: [0x22, 0xff, 0x22], maximumBytes: 10)
        }
        log.refused("J10 an overlong UTF-8 encoding is refused", LinkJSON.Failure.invalidUTF8) {
            _ = try LinkJSON.parse(bytes: [0x22, 0xc0, 0xaf, 0x22], maximumBytes: 10)
        }
    }
}

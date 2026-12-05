import Foundation

// MARK: - M1c round-4 correction: TU86d

extension PacksHarness {
    func runM1cRoundFour() {
        run("m1c r4 lost cancel reply") {
            use([PacksFixture.pin("lr", "1.0")])
            defer { OwnerSocket.transportForTesting = nil }
            var results: [String] = []
            for mode in ["lost", "no-ended", "unavailable"] {
                OwnerSocket.transportForTesting = { _ in
                    switch mode {
                    case "lost": throw OwnerSocket.Failure.lost
                    case "unavailable": throw OwnerSocket.Failure.unavailable
                    default: return ["type": "pack_result", "state": "ok", "cancelled": ["lr"]]
                    }
                }
                let code = PackToolchainCLI.remove("lr", old: false, table: table, emit: { _ in })
                let api = PackSetupAPI.perform("packs.remove", ["pack": "lr"], table: table)
                results.append("\(mode):\(code):\(api["ok"] as? Bool ?? true):\(api["cancel_pending"] as? Bool ?? false)")
            }
            check("TU86d", "cancel: a lost answer or one without `ended` is unconfirmed (remove 75, setup-api ok false + cancel_pending); no assistant at all is not",
                  results == ["lost:75:false:true", "no-ended:75:false:true", "unavailable:0:true:false"], "\(results)")
        }
    }
}

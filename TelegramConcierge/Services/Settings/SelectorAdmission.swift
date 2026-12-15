import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Only the Mac selector reserves this namespace. Time limits first
/// admission, never application, replay of an answer or recovery.
struct SelectorAdmission {
    private static let prefix = "mac-r3-"

    /// Do not let a mistyped separator or case turn a reserved selector
    /// submission into an ordinary, indefinitely admissible request.
    static func reserved(_ id: String) -> Bool {
        id.prefix(6).lowercased() == "mac-r3"
    }

    let boot: String
    let deadline: UInt64

    init?(_ id: String) {
        let bytes = id.utf8
        guard bytes.starts(with: Self.prefix.utf8), bytes.count == Self.prefix.utf8.count + 50 else { return nil }
        let fields = bytes.dropFirst(Self.prefix.utf8.count).split(separator: 45, omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ field in
            field.count == 16 && field.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }), let time = UInt64(String(decoding: fields[1], as: UTF8.self), radix: 16) else { return nil }
        boot = String(decoding: fields[0], as: UTF8.self)
        deadline = time
    }

    struct Evidence {
        let boot: String
        let seconds: UInt64

        init?(uuid: String, ticks: UInt64, numerator: UInt32, denominator: UInt32) {
            guard uuid.utf8.count == 36, let validated = UUID(uuidString: uuid),
                  numerator > 0, denominator > 0 else { return nil }
            boot = String(validated.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
            let product = ticks.multipliedFullWidth(by: UInt64(numerator))
            let divisor = UInt64(denominator) * 1_000_000_000
            guard product.high < divisor else { return nil }
            seconds = divisor.dividingFullWidth(product).quotient
        }

        static func current() -> Evidence? {
            #if canImport(Darwin)
            var bytes = [UInt8](repeating: 0, count: 37)
            var size = bytes.count
            var scale = mach_timebase_info_data_t()
            guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
                  size == bytes.count, bytes.last == 0, mach_timebase_info(&scale) == KERN_SUCCESS else { return nil }
            return Evidence(uuid: String(decoding: bytes.dropLast(), as: UTF8.self), ticks: mach_continuous_time(),
                            numerator: scale.numer, denominator: scale.denom)
            #else
            return nil
            #endif
        }
    }

    nonisolated(unsafe) static var evidenceForTesting: (() -> Evidence?)?

    /// nil is neither permission to admit nor proof of closure.
    func closed() -> Bool? {
        guard let now = (Self.evidenceForTesting ?? Evidence.current)() else { return nil }
        return boot != now.boot || now.seconds >= deadline
    }
}

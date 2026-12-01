import Foundation
@testable import LazySendScan

/// What the page fixtures are drawn with: integer arithmetic only and one xorshift32 generator, so a fixture is the
/// same pixels on every run (the checksums in the tests pin them).
enum TestPages {
    /// xorshift32 (13, 17, 5).
    final class Rng {
        private var state: UInt32

        init(_ seed: UInt32) {
            state = seed == 0 ? 1 : seed
        }

        func next() -> UInt32 {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return state
        }

        /// 0 ..< n.
        func below(_ n: Int) -> Int {
            Int(next() % UInt32(n))
        }

        /// Scanner noise: the sum of four uniform 0...6 values minus 12 (sigma = 4 levels).
        func noise() -> Int {
            let a = below(7)
            let b = below(7)
            let c = below(7)
            let d = below(7)
            return a + b + c + d - 12
        }
    }

    static func clamp(_ value: Int) -> UInt8 {
        UInt8(min(255, max(0, value)))
    }
}

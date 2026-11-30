import Testing
import Foundation

/// Standalone Swift Testing entry point (replaces `swift test` when SwiftPM
/// is unavailable). Uses the same entry point `swift test` drives; runs
/// every @Test in this module and exits non-zero on any failure.
@main
struct TestRunner {
    static func main() async {
        let exitCode: CInt = await Testing.__swiftPMEntryPoint()
        exit(exitCode)
    }
}

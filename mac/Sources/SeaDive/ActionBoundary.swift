import Foundation

/// Install only around a pending desktop input. Call check immediately
/// before dispatch, never between mouse down/up or during a readback.
enum ActionBoundary {
    struct Interrupted: Error {}
    @TaskLocal static var shouldPause: (@MainActor @Sendable () -> Bool)?

    @MainActor
    static func check() throws {
        try Task.checkCancellation()
        if shouldPause?() == true { throw Interrupted() }
    }
}

/// Waits until `condition` holds, and returns whether it did.
///
/// For work that finishes on another task. A fixed sleep guesses how long that
/// takes, and suites running in parallel can hold the main actor for seconds.
/// The limit only decides how long a real failure takes to report.
func eventually(within limit: Duration = .seconds(60),
                isolation: isolated (any Actor)? = #isolation,
                _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

import Foundation

/// Foreground UI and queued/running actions share one app-local connection.
/// Queued actions own a lease too, so finishing one cannot release the next's link.
@MainActor
final class ControlSessionOwnership {
    private(set) var foregroundActive = false
    private var actions: Set<UUID> = []
    private let onIdle: () -> Void

    var hasDemand: Bool { foregroundActive || !actions.isEmpty }

    init(onIdle: @escaping () -> Void) { self.onIdle = onIdle }

    func setForegroundActive(_ active: Bool) {
        let hadDemand = hasDemand
        foregroundActive = active
        if hadDemand && !hasDemand { onIdle() }
    }

    func acquireAction() -> UUID {
        let token = UUID()
        actions.insert(token)
        return token
    }

    func releaseAction(_ token: UUID) {
        let hadDemand = hasDemand
        actions.remove(token)
        if hadDemand && !hasDemand { onIdle() }
    }
}

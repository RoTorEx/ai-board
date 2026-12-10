import Foundation

/// Owns `NotificationCenter` and `DistributedNotificationCenter` observer tokens and removes them on `deinit`.
/// Follows the Voxray leak-free lifecycle standard.
final class NotificationObserverBag: @unchecked Sendable {
    private var distributedTokens: [NSObjectProtocol] = []

    func addDistributed(
        name: Notification.Name,
        queue: OperationQueue? = .main,
        using block: @escaping @Sendable (Notification) -> Void
    ) {
        let token = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: queue,
            using: block
        )
        distributedTokens.append(token)
    }

    deinit {
        clear()
    }

    func clear() {
        for token in distributedTokens {
            DistributedNotificationCenter.default().removeObserver(token)
        }
        distributedTokens.removeAll()
    }
}

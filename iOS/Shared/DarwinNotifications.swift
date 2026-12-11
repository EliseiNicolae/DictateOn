import Foundation

enum DarwinNotifications {
    static func post(_ signal: KeyboardLink.Signal) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(signal.rawValue as CFString),
            nil, nil, true
        )
    }
}

/// Calls `handler` on the main actor whenever another process posts `signal`, until it is released.
final class DarwinObserver {
    private let handler: @MainActor () -> Void
    private let name: CFNotificationName

    init(_ signal: KeyboardLink.Signal, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        self.name = CFNotificationName(signal.rawValue as CFString)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let receiver = Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue()
                receiver.deliver()
            },
            signal.rawValue as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func deliver() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.handler() }
        } else {
            Task { @MainActor in self.handler() }
        }
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            self.name,
            nil
        )
    }
}

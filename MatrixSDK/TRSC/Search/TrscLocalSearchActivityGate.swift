//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class TrscLocalSearchActivityGate {
    private var isActive: Bool
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var observers: [NSObjectProtocol] = []
#if os(iOS)
    private let notificationCenter: NotificationCenter
#endif

    var waitingCount: Int { waiters.count }

    init(notificationCenter: NotificationCenter = .default, initiallyActive: Bool? = nil) {
#if os(iOS)
        self.notificationCenter = notificationCenter
        self.isActive = initiallyActive ?? (MXUIKitApplicationStateService().applicationState == .active)
        observers = [
            notificationCenter.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.setActive(true) }
            },
            notificationCenter.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.setActive(false) }
            },
        ]
#else
        _ = notificationCenter
        self.isActive = initiallyActive ?? true
#endif
    }

    deinit {
#if os(iOS)
        observers.forEach(notificationCenter.removeObserver)
#endif
    }

    func waitUntilActive() async -> Bool {
        guard !Task.isCancelled else { return false }
        if isActive { return true }
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if isActive {
                    continuation.resume(returning: true)
                } else {
                    waiters[id] = continuation
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in
                self?.waiters.removeValue(forKey: id)?.resume(returning: false)
            }
        })
    }

    private func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        guard active else { return }
        let pending = Array(waiters.values)
        waiters.removeAll()
        pending.forEach { $0.resume(returning: true) }
    }
}

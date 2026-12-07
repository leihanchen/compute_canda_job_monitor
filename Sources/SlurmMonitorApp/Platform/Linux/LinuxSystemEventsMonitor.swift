import CLinuxSystemEvents
import Foundation

private final class LinuxSystemEventHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingEvent: Task<Void, Never>?
    private var stopped = false
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func scheduleChange() {
        lock.withLock {
            guard !stopped else { return }
            pendingEvent?.cancel()
            pendingEvent = Task { [onChange] in
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                onChange()
            }
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            pendingEvent?.cancel()
            pendingEvent = nil
        }
    }
}

final class LinuxSystemEventsMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: LinuxSystemEventHandler
    private var events: OpaquePointer?

    init(onChange: @escaping @Sendable () -> Void) {
        handler = LinuxSystemEventHandler(onChange: onChange)
        events = sm_linux_system_events_start({ context in
            guard let context else { return }
            Unmanaged<LinuxSystemEventHandler>.fromOpaque(context).takeUnretainedValue().scheduleChange()
        }, Unmanaged.passUnretained(handler).toOpaque())
    }

    deinit {
        stop()
    }

    func setInhibitionRequested(_ requested: Bool) {
        lock.withLock {
            if let events {
                sm_linux_system_events_set_inhibition(events, requested ? 1 : 0)
            }
        }
    }

    func stop() {
        handler.stop()
        let active = lock.withLock {
            let active = events
            events = nil
            return active
        }
        if let active {
            sm_linux_system_events_stop(active)
        }
    }
}

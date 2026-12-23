import Carbon
import CoreGraphics
import Foundation

/// Runs a listen-only event tap on its own dedicated thread and run loop so
/// double-Esc always cancels active turns/actions even when MainActor or MLX is busy.
final class KillSwitchMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var running = false
    private var lastEscTime: TimeInterval = 0
    private var onKill: (@Sendable () -> Void)?

    private let doubleEscWindowSeconds: TimeInterval = 1.0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    @discardableResult
    func startIfTrusted(onKill: @escaping @Sendable () -> Void) -> Bool {
        guard AccessibilityPermissions.isTrusted else {
            return false
        }

        lock.lock()
        self.onKill = onKill
        if running {
            lock.unlock()
            return true
        }
        running = true
        lock.unlock()

        let worker = Thread { [weak self] in
            self?.runLoopEntry()
        }
        worker.name = "com.freefall.killswitch"
        worker.qualityOfService = .userInteractive
        lock.lock()
        thread = worker
        lock.unlock()
        worker.start()
        return true
    }

    func stop() {
        lock.lock()
        let tap = eventTap
        let rl = runLoop
        eventTap = nil
        runLoop = nil
        thread = nil
        running = false
        lastEscTime = 0
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    private func runLoopEntry() {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<KillSwitchMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            lock.lock()
            running = false
            thread = nil
            lock.unlock()
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0),
              let rl = CFRunLoopGetCurrent() else {
            CFMachPortInvalidate(tap)
            lock.lock()
            running = false
            thread = nil
            lock.unlock()
            return
        }

        lock.lock()
        eventTap = tap
        runLoop = rl
        lock.unlock()

        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()

        CFMachPortInvalidate(tap)
        lock.lock()
        eventTap = nil
        runLoop = nil
        running = false
        lock.unlock()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        guard type == .keyDown else { return }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == Int64(kVK_Escape) else {
            lock.lock()
            lastEscTime = 0
            lock.unlock()
            return
        }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        guard !isRepeat else { return }

        let now = ProcessInfo.processInfo.systemUptime
        var shouldTrigger = false
        var callback: (@Sendable () -> Void)?

        lock.lock()
        if lastEscTime > 0 && (now - lastEscTime) <= doubleEscWindowSeconds {
            lastEscTime = 0
            shouldTrigger = true
            callback = onKill
        } else {
            lastEscTime = now
        }
        lock.unlock()

        if shouldTrigger {
            callback?()
        }
    }
}

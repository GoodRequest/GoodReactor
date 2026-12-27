//
//  AsyncSemaphore.swift
//  GoodReactor
//
//  Created by Filip Šašala on 26/08/2024.
//

// Implementation of DispatchSemaphore using Swift Concurrency
// https://github.com/groue/Semaphore

import Foundation

/// An object that controls access to a resource across multiple execution
/// contexts through use of a traditional counting semaphore.
///
/// You increment a semaphore count by calling the ``signal()`` method, and
/// decrement a semaphore count by calling ``wait()`` or one of its variants.
///
/// ## Topics
///
/// ### Creating a Semaphore
///
/// - ``init(value:)``
///
/// ### Signaling the Semaphore
///
/// - ``signal()``
///
/// ### Waiting for the Semaphore
///
/// - ``wait()``
/// - ``waitUnlessCancelled()``
public final class AsyncSemaphore: @unchecked Sendable {
    /// `Suspension` is the state of a task waiting for a signal.
    ///
    /// It is a class because instance identity helps `waitUnlessCancelled()`
    /// deal with both early and late cancellation.
    ///
    /// We make it @unchecked Sendable in order to prevent compiler warnings:
    /// instances are always protected by the semaphore's lock.
    private class Suspension: @unchecked Sendable {
        enum State {
            /// Initial state. Next is suspendedUnlessCancelled, or cancelled.
            case pending

            /// Waiting for a signal, with support for cancellation.
            case suspendedUnlessCancelled(UnsafeContinuation<Void, Error>)

            /// Waiting for a signal, with no support for cancellation.
            case suspended(UnsafeContinuation<Void, Never>)

            /// Cancelled before we have started waiting.
            case cancelled
        }

        var state: State

        init(state: State) {
            self.state = state
        }
    }

    // MARK: - Internal State

    /// The semaphore value.
    private(set) public var value: Int

    /// As many elements as there are suspended tasks waiting for a signal.
    private var suspensions: [Suspension] = []

    /// The lock that protects `value` and `suspensions`.
    ///
    /// It is recursive in order to handle cancellation (see the implementation
    /// of ``waitUnlessCancelled()``).
    private let _lock = NSRecursiveLock()

    // MARK: - Creating a Semaphore

    /// Creates a semaphore.
    ///
    /// - parameter value: The starting value for the semaphore. Do not pass a
    ///   value less than zero.
    public init(value: Int) {
        precondition(value >= 0, "AsyncSemaphore requires a value equal or greater than zero")
        self.value = value
    }

    deinit {
        precondition(suspensions.isEmpty, "AsyncSemaphore is deallocated while some task(s) are suspended waiting for a signal.")
    }

    // MARK: - Locking

    // Let's hide the locking primitive in order to avoid a compiler warning:
    //
    // > Instance method 'lock' is unavailable from asynchronous contexts;
    // > Use async-safe scoped locking instead; this is an error in Swift 6.
    //
    // We're not sweeping bad stuff under the rug. We really need to protect
    // our inner state (`value` and `suspension`) across the calls to
    // `withUnsafeContinuation`. Unfortunately, this method introduces a
    // suspension point. So we need a lock.
    private func lock() { _lock.lock() }
    private func unlock() { _lock.unlock() }

    // MARK: - Waiting for the Semaphore

    /// Waits for, or decrements, a semaphore.
    ///
    /// Decrement the counting semaphore. If the resulting value is less than
    /// zero, this function suspends the current task until a signal occurs,
    /// without blocking the underlying thread. Otherwise, no suspension happens.
    public func wait() async {
        lock()

        value -= 1
        if value >= 0 {
            unlock()
            return
        }

        await withUnsafeContinuation { continuation in
            // Register the continuation that `signal` will resume.
            let suspension = Suspension(state: .suspended(continuation))
            suspensions.insert(suspension, at: 0) // FIFO
            unlock()
        }
    }

    /// Waits for, or decrements, a semaphore, with support for cancellation.
    ///
    /// Decrement the counting semaphore. If the resulting value is less than
    /// zero, this function suspends the current task until a signal occurs,
    /// without blocking the underlying thread. Otherwise, no suspension happens.
    ///
    /// If the task is canceled before a signal occurs, this function
    /// throws `CancellationError`.
    public func waitUnlessCancelled() async throws {
        lock()

        value -= 1
        if value >= 0 {
            defer { unlock() }

            do {
                // All code paths check for cancellation
                try Task.checkCancellation()
            } catch {
                // Cancellation is like a signal: we don't really "consume"
                // the semaphore, and restore the value.
                value += 1
                throw error
            }

            return
        }

        // Get ready for being suspended waiting for a continuation, or for
        // early cancellation.
        let suspension = Suspension(state: .pending)

        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<Void, Error>) in
                if case .cancelled = suspension.state {
                    // Early cancellation: waitUnlessCancelled() is called from
                    // a cancelled task, and the `onCancel` closure below
                    // has marked the suspension as cancelled.
                    // Resume with a CancellationError.
                    unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    // Current task is not cancelled: register the continuation
                    // that `signal` will resume.
                    suspension.state = .suspendedUnlessCancelled(continuation)
                    suspensions.insert(suspension, at: 0) // FIFO
                    unlock()
                }
            }
        } onCancel: {
            // withTaskCancellationHandler may immediately call this block (if
            // the current task is cancelled), or call it later (if the task is
            // cancelled later). In the first case, we're still holding the lock,
            // waiting for the continuation. In the second case, we do not hold
            // the lock. Being able to handle both situations is the reason why
            // we use a recursive lock.
            lock()

            if let index = suspensions.firstIndex(where: { $0 === suspension }) {
                // Still waiting: late cancellation. Leave the queue and give the slot back.
                suspensions.remove(at: index)
                value += 1
                if case let .suspendedUnlessCancelled(continuation) = suspension.state {
                    unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    unlock()
                }
            } else if case .pending = suspension.state {
                // Early cancellation: waitUnlessCancelled() is called from a cancelled task.
                value += 1
                suspension.state = .cancelled
                unlock()
            } else {
                // A signal already took this suspension and resumed it: never resume twice.
                unlock()
            }
        }
    }

    // MARK: - Signaling the Semaphore

    /// Signals (increments) a semaphore.
    ///
    /// Increment the counting semaphore. If the previous value was less than
    /// zero, this function resumes a task currently suspended in ``wait()``
    /// or ``waitUnlessCancelled()``.
    ///
    /// - returns: This function returns true if a suspended task is
    ///   resumed. Otherwise, the result is false, meaning that no task was
    ///   waiting for the semaphore.
    @discardableResult
    public func signal() -> Bool {
        lock()

        value += 1

        switch suspensions.popLast()?.state { // FIFO
        case let .suspendedUnlessCancelled(continuation):
            unlock()
            continuation.resume()
            return true
        case let .suspended(continuation):
            unlock()
            continuation.resume()
            return true
        default:
            unlock()
            return false
        }
    }
}

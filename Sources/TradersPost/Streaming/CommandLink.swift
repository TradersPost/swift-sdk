import Foundation

/// The commands of one connection, written one after the other and paced under what the gateway takes (20 at once, then 10 a second;
/// what is over that is refused). Every command counts against one allowance, full on a new connection; a `ping` is not counted and is
/// sent past this. Waiting for a turn holds up nothing that reads.
final class CommandLink: Sendable {
    static let burst = 15
    static let interval: TimeInterval = 0.125

    private struct Item: Sendable {
        /// Asked when the turn has come. None: nothing to write any more, and no turn is taken.
        let command: @Sendable () -> String?
        let done: AsyncStream<Bool>.Continuation

        func finish(_ written: Bool) {
            done.yield(written)
            done.finish()
        }
    }

    private struct State {
        var first: [Item] = []
        var rest: [Item] = []
        var writer: Task<Void, Never>?
        var writing = false
        /// The writer sleeps until the next turn.
        var waiting = false
        var ended = false
        var settling: [AsyncStream<Void>.Continuation] = []
        /// When the next command would go if every one before it had gone an `interval` apart.
        var next = Date.distantPast
    }

    private let connection: any StreamConnection
    private let clock: any StreamClock
    /// Raised when the connection is over: nothing waits for a turn from then on.
    private let over: Latch
    private let state = Locked(State())

    init(_ connection: any StreamConnection, clock: any StreamClock, over: Latch) {
        self.connection = connection
        self.clock = clock
        self.over = over
    }

    /// Queues `command`, ahead of the others when `first`, and does not wait. The answer yields whether it was written.
    @discardableResult
    func post(_ command: @escaping @Sendable () -> String?, first: Bool = false) -> AsyncStream<Bool> {
        let (written, done) = AsyncStream<Bool>.makeStream()
        let item = Item(command: command, done: done)

        state.update { state in
            guard !state.ended else { return item.finish(false) }

            if first { state.first.append(item) } else { state.rest.append(item) }

            if !state.writing {
                state.writing = true
                state.writer = Task { [self] in await write() }
            }
        }

        return written
    }

    /// Queues `command` and waits for its turn. False when the connection ended first, there was nothing to write or it failed.
    @discardableResult
    func send(_ command: @escaping @Sendable () -> String?, first: Bool = false) async -> Bool {
        await written(post(command, first: first))
    }

    /// Waits for what `post` answered. False as for `send`.
    func written(_ written: AsyncStream<Bool>) async -> Bool {
        return (try? await race({ await written.first { _ in true } ?? false }, stop: over)) ?? false
    }

    /// Returns once what can be written now is written.
    func settle() async {
        let (settled, done) = AsyncStream<Void>.makeStream()

        state.update { state in
            if state.writing, !state.waiting { state.settling.append(done) } else { done.finish() }
        }

        _ = try? await race({ for await _ in settled {} }, stop: over)
    }

    /// Drops what still waits and waits for the writer. Call with `over` raised.
    func end() async {
        let writer = state.update { state -> Task<Void, Never>? in
            state.ended = true

            return state.writer
        }

        writer?.cancel()
        await writer?.value
        drop()
    }

    private func write() async {
        while !over.isRaised {
            let wait = state.update { state -> TimeInterval? in
                guard !state.ended, !(state.first.isEmpty && state.rest.isEmpty) else { return nil }

                let now = clock.now
                let wait = max(state.next, now).timeIntervalSince(now) - Double(Self.burst - 1) * Self.interval

                // Less than a millisecond is the rounding of the dates.
                return wait < 0.001 ? 0 : wait
            }

            guard let wait else { break }

            if wait > 0 {
                state.update { $0.waiting = true }
                release()
                let slept: Void? = try? await race({ [clock] in try await clock.sleep(for: wait) }, stop: over)
                state.update { $0.waiting = false }

                if slept == nil { break }

                continue
            }

            let item = state.update { state in state.first.isEmpty ? state.rest.removeFirst() : state.first.removeFirst() }

            guard let text = item.command() else {
                item.finish(false)
                continue
            }

            state.update { state in state.next = max(state.next, clock.now).addingTimeInterval(Self.interval) }
            item.finish((try? await connection.send(text)) != nil)
        }

        if over.isRaised { drop() }

        state.update { state in
            state.writing = false
            // Queued between the last look and here.
            if !state.ended, !over.isRaised, !(state.first.isEmpty && state.rest.isEmpty) {
                state.writing = true
                state.writer = Task { [self] in await write() }
            }
        }
        release()
    }

    private func release() {
        let settling = state.update { state -> [AsyncStream<Void>.Continuation] in
            defer { state.settling = [] }

            return state.settling
        }

        for done in settling { done.finish() }
    }

    private func drop() {
        let dropped = state.update { state -> [Item] in
            defer { (state.first, state.rest) = ([], []) }

            return state.first + state.rest
        }

        for item in dropped { item.finish(false) }
    }
}

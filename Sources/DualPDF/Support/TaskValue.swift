extension Task where Success: Sendable {
    /// The value of a task that others may be waiting for too. A caller that is
    /// cancelled gets a CancellationError at once; the task itself goes on.
    func valueUnlessCancelled() async throws -> Success {
        let (results, sink) = AsyncThrowingStream<Success, Error>.makeStream()
        Task<Void, Never> {
            do { sink.yield(try await self.value); sink.finish() } catch { sink.finish(throwing: error) }
        }
        for try await value in results { return value }
        throw _Concurrency.CancellationError()       // the stream ends when the caller is cancelled
    }
}

import Foundation
import os
import RemoteKit

final class URLSessionRemoteTransport: RemoteHTTPTransport {
    static let shared = URLSessionRemoteTransport()

    private let session: URLSession
    private let requests = RemoteWorkLimiter(limit: 4)

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration)
    }

    func send(_ input: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        try await send(input, uploadProgress: nil)
    }

    func send(
        _ input: RemoteHTTPRequest, uploadProgress: RemoteUploadProgressHandler?
    ) async throws -> RemoteHTTPStreamedResponse {
        let permit = try await requests.acquire()
        // URLSession resets the per-request network idle timeout when new data arrives.
        var request = URLRequest(url: input.url, timeoutInterval: input.timeout)
        request.httpMethod = input.method
        request.httpBody = input.body
        request.httpShouldHandleCookies = false
        for (name, value) in input.headerFields where name != "cookie" {
            request.setValue(value, forHTTPHeaderField: name)
        }
        try Task.checkCancellation()
        let dataTask: URLSessionDataTask
        if let uploadFile = input.bodyFileURL {
            guard uploadFile.isFileURL else { throw RemoteLibraryError.invalidTemporaryFileURL }
            dataTask = session.uploadTask(with: request, fromFile: uploadFile)
        } else {
            dataTask = session.dataTask(with: request)
        }
        let transfer = Transfer(task: dataTask, requestURL: input.url, permit: permit, progress: uploadProgress)
        dataTask.delegate = transfer
        let streamed = try await transfer.awaitResponse()
        if Task.isCancelled {
            transfer.cancel()
            throw CancellationError()
        }
        return streamed
    }

    private static func response(_ http: HTTPURLResponse, url: URL) -> RemoteHTTPResponse {
        var fields: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let name = key as? String { fields[name] = String(describing: value) }
        }
        return RemoteHTTPResponse(statusCode: http.statusCode, url: url, headerFields: fields)
    }

    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let chunkSize = 64 * 1024
        private static let abandonmentTimeout: Duration = .seconds(30)

        private enum Completion {
            case eof
            case failure(Error)
        }

        private struct State: @unchecked Sendable {
            var permit: RemoteWorkLimiter.Permit?
            var responseContinuation: CheckedContinuation<RemoteHTTPStreamedResponse, Error>?
            var pullContinuation: CheckedContinuation<Data?, Error>?
            var rejectedResponse: HTTPURLResponse?
            var receivedResponse = false
            var accumulator = Data()
            var readyChunks: [Data] = []
            var isSuspended = false
            var cancelled = false
            var completion: Completion?
            var abandonmentTask: Task<Void, Never>?
            var abandonmentID: UUID?
        }

        /// Cancels the transfer immediately when the consumer drops the stream early.
        private final class StreamHandle: Sendable {
            let transfer: Transfer

            init(_ transfer: Transfer) {
                self.transfer = transfer
            }

            deinit {
                transfer.cancel()
            }
        }

        private let task: URLSessionDataTask
        private let requestURL: URL
        private let state: OSAllocatedUnfairLock<State>
        private let progress: RemoteUploadProgressHandler?

        init(
            task: URLSessionDataTask, requestURL: URL, permit: RemoteWorkLimiter.Permit,
            progress: RemoteUploadProgressHandler?
        ) {
            self.task = task
            self.requestURL = requestURL
            self.progress = progress
            var initial = State()
            initial.permit = permit
            initial.accumulator.reserveCapacity(Self.chunkSize)
            state = OSAllocatedUnfairLock(initialState: initial)
            super.init()
        }

        func awaitResponse() async throws -> RemoteHTTPStreamedResponse {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    let shouldStart = state.withLock { state -> Bool in
                        guard !state.cancelled else { return false }
                        state.responseContinuation = continuation
                        return true
                    }
                    if shouldStart {
                        task.resume()
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func cancel() {
            let (permit, responseCont, pullCont, abandonment) = state.withLock {
                state -> (
                    RemoteWorkLimiter.Permit?,
                    CheckedContinuation<RemoteHTTPStreamedResponse, Error>?,
                    CheckedContinuation<Data?, Error>?,
                    Task<Void, Never>?
                ) in
                guard !state.cancelled else { return (nil, nil, nil, nil) }
                state.cancelled = true
                if state.completion == nil {
                    state.completion = .failure(CancellationError())
                }
                state.readyChunks.removeAll()
                state.accumulator.removeAll(keepingCapacity: false)
                state.isSuspended = false
                let permit = state.permit
                state.permit = nil
                let responseCont = state.responseContinuation
                state.responseContinuation = nil
                let pullCont = state.pullContinuation
                state.pullContinuation = nil
                let abandonment = state.abandonmentTask
                state.abandonmentTask = nil
                state.abandonmentID = nil
                return (permit, responseCont, pullCont, abandonment)
            }
            abandonment?.cancel()
            if let permit {
                withExtendedLifetime(permit) { task.cancel() }
            } else {
                task.cancel()
            }
            responseCont?.resume(throwing: CancellationError())
            pullCont?.resume(throwing: CancellationError())
        }

        private func abandon(id: UUID) {
            let permit = state.withLock { state -> RemoteWorkLimiter.Permit? in
                guard state.abandonmentID == id,
                      !state.cancelled,
                      state.pullContinuation == nil,
                      !state.readyChunks.isEmpty,
                      state.completion == nil else {
                    return nil
                }
                state.abandonmentTask = nil
                state.abandonmentID = nil
                state.completion = .failure(RemoteLibraryError.connectionFailed(.timedOut))
                state.readyChunks.removeAll()
                state.accumulator.removeAll(keepingCapacity: false)
                state.isSuspended = false
                let permit = state.permit
                state.permit = nil
                return permit
            }
            guard let permit else { return }
            withExtendedLifetime(permit) { task.cancel() }
        }

        private func armAbandonmentLocked(_ state: inout State) {
            guard state.abandonmentTask == nil else { return }
            let id = UUID()
            let deadline = ContinuousClock.now + Self.abandonmentTimeout
            state.abandonmentID = id
            state.abandonmentTask = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                self?.abandon(id: id)
            }
        }

        private func nextChunk() async throws -> Data? {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    // withLock takes a @Sendable body, so results are returned instead of captured.
                    // resume() runs under the lock so it cannot overtake the delegate's suspend().
                    let (immediateResult, abandonmentToCancel) = state.withLock {
                        state -> (Result<Data?, Error>?, Task<Void, Never>?) in
                        if state.cancelled {
                            return (.failure(CancellationError()), nil)
                        }
                        if !state.readyChunks.isEmpty {
                            let chunk = state.readyChunks.removeFirst()
                            let abandonment = state.abandonmentTask
                            state.abandonmentTask = nil
                            state.abandonmentID = nil
                            if state.readyChunks.isEmpty, state.isSuspended, state.completion == nil {
                                state.isSuspended = false
                                self.task.resume()
                            } else if !state.readyChunks.isEmpty, state.completion == nil {
                                self.armAbandonmentLocked(&state)
                            }
                            return (.success(chunk), abandonment)
                        }
                        if let completion = state.completion {
                            let abandonment = state.abandonmentTask
                            state.abandonmentTask = nil
                            state.abandonmentID = nil
                            switch completion {
                            case .eof:
                                return (.success(nil), abandonment)
                            case .failure(let error):
                                return (.failure(error), abandonment)
                            }
                        }
                        if state.isSuspended {
                            state.isSuspended = false
                            self.task.resume()
                        }
                        state.pullContinuation = continuation
                        return (nil, nil)
                    }

                    abandonmentToCancel?.cancel()
                    if let immediateResult {
                        continuation.resume(with: immediateResult)
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64, totalBytesExpectedToSend: Int64
        ) {
            progress?(
                UInt64(clamping: totalBytesSent),
                totalBytesExpectedToSend > 0 ? UInt64(totalBytesExpectedToSend) : nil
            )
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // RemoteKit handles Location and decides whether Authorization may be reused.
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            // Reject automatic HTTP authentication so RemoteKit can handle the original 401.
            if let http = challenge.failureResponse as? HTTPURLResponse, http.statusCode == 401 {
                state.withLock { $0.rejectedResponse = http }
            }
            completionHandler(.rejectProtectionSpace, nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                let (permit, responseCont) = state.withLock {
                    state -> (RemoteWorkLimiter.Permit?, CheckedContinuation<RemoteHTTPStreamedResponse, Error>?) in
                    state.receivedResponse = true
                    state.completion = .failure(RemoteLibraryError.invalidResponse)
                    let permit = state.permit
                    state.permit = nil
                    let cont = state.responseContinuation
                    state.responseContinuation = nil
                    return (permit, cont)
                }
                completionHandler(.cancel)
                if let permit { withExtendedLifetime(permit) { dataTask.cancel() } }
                responseCont?.resume(throwing: RemoteLibraryError.invalidResponse)
                return
            }

            let responseCont = state.withLock { state -> CheckedContinuation<RemoteHTTPStreamedResponse, Error>? in
                guard !state.cancelled else { return nil }
                state.receivedResponse = true
                let cont = state.responseContinuation
                state.responseContinuation = nil
                return cont
            }

            guard let responseCont else {
                completionHandler(.cancel)
                return
            }

            let handle = StreamHandle(self)
            let body = AsyncThrowingStream<Data, Error>(unfolding: {
                try await handle.transfer.nextChunk()
            })
            let streamed = RemoteHTTPStreamedResponse(
                response: URLSessionRemoteTransport.response(http, url: requestURL),
                body: body
            )
            completionHandler(.allow)
            responseCont.resume(returning: streamed)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            let (pullCont, deliveredChunk, abandonmentToCancel) = state.withLock {
                state -> (CheckedContinuation<Data?, Error>?, Data?, Task<Void, Never>?) in
                guard !state.cancelled, state.completion == nil else { return (nil, nil, nil) }
                var offset = data.startIndex
                while offset < data.endIndex {
                    let needed = Self.chunkSize - state.accumulator.count
                    let available = data.distance(from: offset, to: data.endIndex)
                    let take = min(needed, available)
                    let next = data.index(offset, offsetBy: take)
                    if state.accumulator.isEmpty && take == Self.chunkSize {
                        state.readyChunks.append(Data(data[offset..<next]))
                    } else {
                        state.accumulator.append(data[offset..<next])
                        if state.accumulator.count == Self.chunkSize {
                            state.readyChunks.append(state.accumulator)
                            state.accumulator = Data()
                            state.accumulator.reserveCapacity(Self.chunkSize)
                        }
                    }
                    offset = next
                }

                var waitingPull: CheckedContinuation<Data?, Error>?
                var chunk: Data?
                var abandonment: Task<Void, Never>?
                if let waiting = state.pullContinuation, !state.readyChunks.isEmpty {
                    state.pullContinuation = nil
                    waitingPull = waiting
                    chunk = state.readyChunks.removeFirst()
                    abandonment = state.abandonmentTask
                    state.abandonmentTask = nil
                    state.abandonmentID = nil
                }

                if !state.readyChunks.isEmpty {
                    if !state.isSuspended {
                        state.isSuspended = true
                        // Suspend under the lock so a consumer's resume() is always ordered after it.
                        dataTask.suspend()
                    }
                    self.armAbandonmentLocked(&state)
                }
                return (waitingPull, chunk, abandonment)
            }

            abandonmentToCancel?.cancel()
            if let pullCont, let deliveredChunk {
                pullCont.resume(returning: deliveredChunk)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let actions = state.withLock { state -> CompletionActions in
                var actions = CompletionActions()
                actions.permit = state.permit
                state.permit = nil
                state.isSuspended = false
                actions.abandonment = state.abandonmentTask
                state.abandonmentTask = nil
                state.abandonmentID = nil

                if !state.receivedResponse {
                    let responseCont = state.responseContinuation
                    state.responseContinuation = nil
                    let responseResult: Result<RemoteHTTPStreamedResponse, Error>
                    if let error {
                        let failure = URLSessionRemoteTransport.map(
                            error, duringBody: false, cancelled: state.cancelled
                        )
                        // CFNetwork can surface rejection as an auth error instead of returning the 401.
                        if !state.cancelled, !(failure is CancellationError), let http = state.rejectedResponse {
                            responseResult = .success(RemoteHTTPStreamedResponse(
                                response: URLSessionRemoteTransport.response(http, url: requestURL),
                                body: AsyncThrowingStream { $0.finish() }
                            ))
                        } else {
                            responseResult = .failure(failure)
                        }
                    } else {
                        responseResult = .failure(RemoteLibraryError.invalidResponse)
                    }
                    actions.response = responseCont.map { ($0, responseResult) }
                    return actions
                }

                if state.completion == nil {
                    if let error {
                        let failure = URLSessionRemoteTransport.map(
                            error, duringBody: true, cancelled: state.cancelled
                        )
                        if failure is CancellationError {
                            state.accumulator.removeAll(keepingCapacity: false)
                            state.readyChunks.removeAll()
                        } else if !state.accumulator.isEmpty {
                            // Drain bytes already read before reporting interruption so Range resume can use them.
                            state.readyChunks.append(state.accumulator)
                            state.accumulator = Data()
                        }
                        state.completion = .failure(failure)
                    } else {
                        if !state.accumulator.isEmpty {
                            state.readyChunks.append(state.accumulator)
                            state.accumulator = Data()
                        }
                        state.completion = .eof
                    }
                }

                if let waiting = state.pullContinuation {
                    state.pullContinuation = nil
                    let pullResult: Result<Data?, Error>
                    if !state.readyChunks.isEmpty {
                        pullResult = .success(state.readyChunks.removeFirst())
                    } else if let completion = state.completion {
                        switch completion {
                        case .eof: pullResult = .success(nil)
                        case .failure(let err): pullResult = .failure(err)
                        }
                    } else {
                        pullResult = .success(nil)
                    }
                    actions.pull = (waiting, pullResult)
                }
                return actions
            }

            actions.abandonment?.cancel()
            withExtendedLifetime(actions.permit) {
                if case let (continuation, result)? = actions.response {
                    continuation.resume(with: result)
                }
                if case let (continuation, result)? = actions.pull {
                    continuation.resume(with: result)
                }
            }
        }

        /// Work collected under the lock and performed after releasing it.
        private struct CompletionActions: Sendable {
            var permit: RemoteWorkLimiter.Permit?
            var abandonment: Task<Void, Never>?
            var response: (CheckedContinuation<RemoteHTTPStreamedResponse, Error>, Result<RemoteHTTPStreamedResponse, Error>)?
            var pull: (CheckedContinuation<Data?, Error>, Result<Data?, Error>)?
        }
    }

    private static func map(_ error: Error, duringBody: Bool, cancelled: Bool = false) -> Error {
        if cancelled || Task.isCancelled || error is CancellationError { return CancellationError() }
        if let error = error as? RemoteLibraryError { return error }
        guard let urlError = error as? URLError else { return RemoteLibraryError.connectionFailed(.other) }
        let failure: RemoteConnectionFailure
        switch urlError.code {
        case .cancelled: return CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: failure = .offline
        case .timedOut: failure = .timedOut
        case .cannotFindHost, .dnsLookupFailed: failure = .cannotFindHost
        case .cannotConnectToHost: failure = .cannotConnect
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            failure = .secureConnectionFailed
        case .appTransportSecurityRequiresSecureConnection: failure = .insecureConnectionBlocked
        case .networkConnectionLost: failure = duringBody ? .interrupted : .other
        default: failure = .other
        }
        return RemoteLibraryError.connectionFailed(failure)
    }
}

/// A slot follows the work's lifetime (for HTTP, the body, not just the headers).
actor RemoteWorkLimiter {
    final class Permit: Sendable {
        private let owner: RemoteWorkLimiter

        fileprivate init(_ owner: RemoteWorkLimiter) { self.owner = owner }

        deinit {
            let owner = owner
            Task { await owner.release() }
        }
    }

    private var available: Int
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    init(limit: Int) { available = limit }

    func acquire() async throws -> Permit {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if available > 0 {
                available -= 1
            } else {
                try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
            }
            let permit = Permit(self)
            try Task.checkCancellation()
            return permit
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func release() {
        if waiters.isEmpty { available += 1 }
        else { waiters.removeFirst().1.resume() }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }
}

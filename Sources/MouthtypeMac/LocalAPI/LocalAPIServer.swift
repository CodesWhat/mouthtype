import Foundation
import Network

/// The socket layer: listens on 127.0.0.1, feeds bytes to the parsers, asks the router and runs one transcription at a
/// time. It logs nothing.
actor LocalAPIServer {
    struct Limits: Sendable {
        /// For the whole head, however it trickles in. A client on this Mac sends it at once, and it hasn't shown a key yet.
        var head = Duration.seconds(5)
        /// Without progress while receiving a body from a client that has shown the key.
        var idle = Duration.seconds(30)
        /// For a client to read its answer and close.
        var linger = Duration.seconds(2)
        var send = Duration.seconds(30)
        /// Requests that have shown the key, open at once.
        var connections = 8
        /// Connections that haven't shown it, or are being turned away. A full set drops one to take the next, so it
        /// is large: a web page can open a few thousand a second, and a real client needs a moment to send its headers.
        var strangers = 1_024
        /// How long a connection may send nothing, once it's being read, before it's dropped ahead of older ones. A real
        /// client sends at once.
        var silence = Duration.milliseconds(250)
    }

    struct PortUnavailable: Error {}

    private enum Standing { case unproven, turnedAway, admitted }

    private struct Client {
        let connection: LocalAPIConnection
        let task: Task<Void, Never>
        var standing = Standing.unproven
    }

    /// Yields if the listener stops listening without being told to.
    nonisolated let failures: AsyncStream<Void>
    private nonisolated let failure: AsyncStream<Void>.Continuation

    private let router: LocalAPIRouter
    private let transcribe: LocalAPITranscriber
    private let folder: URL
    nonisolated let limits: Limits
    /// Where every connection's work ends up, so a test can stall it as a busy Mac would. Nil is the system's own.
    private let connectionTarget: DispatchQueue?
    private var listener: NWListener?
    /// Finishes once the listening socket is closed.
    private var closed: AsyncStream<Void>?
    private var port: UInt16 = 0
    private var stopped = false
    /// Keyed by order of arrival.
    private var clients: [Int: Client] = [:]
    private var arrivals = 0
    /// How many of them are `admitted`. The rest are strangers.
    private var admitted = 0
    /// Strangers in the orders they'd be dropped in: those answered, those yet to send anything, and all not yet answered.
    private var answered = LocalAPILine()
    private var silent = LocalAPILine()
    private var unproven = LocalAPILine()
    /// The end of the transcription queue.
    private var last: Task<Void, Never>?

    init(
        router: LocalAPIRouter, folder: URL, limits: Limits = Limits(), connectionTarget: DispatchQueue? = nil,
        transcribe: @escaping LocalAPITranscriber
    ) {
        self.connectionTarget = connectionTarget
        self.router = router
        self.folder = folder
        self.limits = limits
        self.transcribe = transcribe
        (failures, failure) = AsyncStream.makeStream(of: Void.self)
    }

    var openConnections: Int { clients.count }
    var arrivedConnections: Int { arrivals }
    var admittedConnections: Int { admitted }
    var queuedNumbers: Int { answered.stored + silent.stored + unproven.stored }
    var heardConnections: Int { clients.values.filter(\.connection.hasSentSomething).count }

    /// Anything but `ready` means nothing is listening.
    nonisolated func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .waiting, .failed, .cancelled: failure.yield()
        default: break
        }
    }

    /// Listens on 127.0.0.1 and returns the port, which is the one asked for unless that was 0.
    func start(port requested: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        // The socket is bound to loopback itself, so nothing off this Mac can reach it. There is no other address to choose.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: requested) ?? .any)
        let listener = try NWListener(using: parameters)
        let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
        let (closing, close) = AsyncStream.makeStream(of: Void.self)
        listener.stateUpdateHandler = { [weak self] next in
            state.yield(next)
            self?.listenerChanged(next)
            if case .cancelled = next { close.finish() }
        }
        closed = closing
        listener.newConnectionHandler = { [weak self] connection in
            Task {
                guard let self else { return connection.cancel() }
                await self.accept(connection)
            }
        }
        self.listener = listener
        // A client can arrive before `ready` is handled here, and its Host is checked against this.
        port = requested
        listener.start(queue: DispatchQueue(label: "mouthtype.local-api.listener"))
        for await next in states {
            switch next {
            case .ready:
                guard let bound = listener.port?.rawValue else { break }
                port = bound
                return bound
            case .failed, .waiting, .cancelled:
                listener.cancel()
                throw PortUnavailable()
            default:
                break
            }
        }
        throw PortUnavailable()
    }

    /// Stops accepting, drops every connection and cancels its work. It doesn't wait for an engine that is slow to stop.
    func stop() async {
        stopped = true
        if let listener, let closed {
            self.listener = nil
            listener.cancel()
            for await _ in closed {}
        }
        let tasks = clients.values.map(\.task)
        clients.values.forEach { $0.connection.close() }
        for task in tasks { await task.value }
    }

    private func accept(_ incoming: NWConnection) {
        guard !stopped else { return incoming.cancel() }
        makeRoom()
        sweepLines()
        let connection = LocalAPIConnection(incoming, target: connectionTarget)
        arrivals += 1
        let id = arrivals
        let task = Task {
            await handle(id, connection)
            connection.close()
            forget(id)
        }
        clients[id] = Client(connection: connection, task: task)
        silent.add(id)
        unproven.add(id)
    }

    @discardableResult
    private func forget(_ id: Int) -> Client? {
        let client = clients.removeValue(forKey: id)
        if client?.standing == .admitted { admitted -= 1 }
        return client
    }

    /// A new connection is never turned away before it can show the key, so something opening sockets non-stop can't
    /// keep a real client out. The one dropped is, in order: one already answered, the oldest that has sent nothing for
    /// a while, then the oldest. It's forgotten here and now, so a flood can't make anything here grow.
    private func makeRoom() {
        guard clients.count - admitted >= limits.strangers else { return }
        var next = answered.first { clients[$0]?.standing == .turnedAway }
        if next == nil, let quiet = silent.first(where: isSilent), let since = clients[quiet]?.connection.listeningSince,
            since <= .now - limits.silence
        {
            next = quiet
        }
        guard let next = next ?? unproven.first(where: { clients[$0]?.standing == .unproven }) else { return }
        forget(next)?.connection.close()
    }

    private func isSilent(_ id: Int) -> Bool {
        guard let client = clients[id], client.standing == .unproven else { return false }
        return !client.connection.hasSentSomething
    }

    /// A number whose connection has gone stays until it reaches the front, which it only does once the places are full.
    private func sweepLines() {
        let most = 2 * clients.count + 128
        if answered.stored > most { answered.sweep { clients[$0]?.standing == .turnedAway } }
        if silent.stored > most { silent.sweep(keeping: isSilent) }
        if unproven.stored > most { unproven.sweep { clients[$0]?.standing == .unproven } }
    }

    private func handle(_ id: Int, _ connection: LocalAPIConnection) async {
        var parser = HTTPHeadParser()
        let clock = ContinuousClock()
        let deadline = clock.now + limits.head
        let head: HTTPRequestHead
        let rest: Data
        while true {
            let remaining = deadline - clock.now
            switch remaining > .zero ? await connection.read(timeout: remaining) : .timedOut {
            case .data(let data):
                do {
                    guard let parsed = try parser.append(data) else { continue }
                    (head, rest) = parsed
                } catch let error as HTTPParseError {
                    return await turnAway(id, connection, .error(error.status, error.message))
                } catch {
                    return
                }
            case .timedOut:
                return await turnAway(id, connection, .error(408, "The request took too long."))
            case .ended:
                return
            }
            break
        }
        // It may have been dropped to make room while this was waiting to run.
        guard clients[id]?.standing == .unproven else { return }
        let includingBody = head.method != "HEAD"
        if let refusal = router.turnAway(head, port: port) {
            return await turnAway(id, connection, refusal, includingBody: includingBody)
        }
        // The client has shown the key, so what it's still sending is taken before closing.
        let unread = max(0, (head.contentLength ?? 0) - rest.count)
        guard admittedConnections < limits.connections else {
            return await turnAway(id, connection, .error(503, "Too many connections. Try again."), includingBody: includingBody, unread: unread)
        }
        clients[id]?.standing = .admitted
        admitted += 1
        switch router.admit(head, port: port) {
        case .respond(let response):
            await answer(connection, response, includingBody: includingBody, unread: unread)
        case .upload(let length, let boundary):
            if !head.values("expect").isEmpty { connection.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
            await receive(connection, length: length, boundary: boundary, first: rest)
        }
    }

    private func turnAway(
        _ id: Int, _ connection: LocalAPIConnection, _ response: LocalAPIResponse, includingBody: Bool = true, unread: Int = 0
    ) async {
        guard clients[id]?.standing == .unproven else { return }
        clients[id]?.standing = .turnedAway
        answered.add(id)
        await answer(connection, response, includingBody: includingBody, unread: unread)
    }

    /// Answers without keeping anything more, and discards what's still arriving so the answer gets through. That lasts a
    /// moment, except that a client that has shown the key may first finish the `unread` bytes of its upload.
    private func answer(_ connection: LocalAPIConnection, _ response: LocalAPIResponse, includingBody: Bool = true, unread: Int = 0) async {
        await connection.finish(with: response.serialized(includingBody: includingBody), timeout: limits.linger)
        var unread = unread
        // Closing on a client that is still sending can lose it the answer.
        while unread > 0, case .data(let data) = await connection.read(timeout: limits.idle) { unread -= data.count }
        connection.close(after: limits.linger)
        while case .data = await connection.read(timeout: nil) {}
    }

    private func receive(_ connection: LocalAPIConnection, length: Int, boundary: String, first: Data) async {
        var parser = MultipartParser(boundary: boundary)
        let upload = LocalAPIUpload(folder: folder, maximumFileBytes: router.maximumFileBytes)
        // Success, refusal, disconnect and shutdown all leave through here.
        defer { upload.discard() }
        var remaining = length
        var chunk = first.prefix(remaining)
        let request: LocalAPITranscriptionRequest
        do {
            while true {
                remaining -= chunk.count
                if !chunk.isEmpty { try parser.append(chunk) { try upload.receive($0) } }
                if remaining == 0 { break }
                switch await connection.read(timeout: limits.idle) {
                case .data(let data): chunk = data.prefix(remaining)
                case .timedOut:
                    // Nothing is coming, so there is nothing to wait for.
                    remaining = 0
                    throw LocalAPIResponse.error(408, "The upload stalled.")
                case .ended: return
                }
            }
            try parser.finish()
            request = try router.request(from: upload.form())
        } catch {
            let response: LocalAPIResponse =
                switch error {
                case let refusal as LocalAPIResponse: refusal
                case let failure as MultipartParser.Failure: .error(400, failure.message)
                default: .error(500, "Could not save the upload.")
                }
            upload.discard()
            return await answer(connection, response, unread: remaining)
        }
        await run(request, for: connection, upload: upload)
    }

    private func run(_ request: LocalAPITranscriptionRequest, for connection: LocalAPIConnection, upload: LocalAPIUpload) async {
        let (answers, answer) = AsyncStream.makeStream(of: LocalAPIResponse?.self)
        let previous = last
        let router = router
        let transcribe = transcribe
        let job = Task<Void, Never> {
            await previous?.value
            guard !Task.isCancelled else { return }
            answer.yield(await router.respond(to: request, transcribe: transcribe))
        }
        // A job cancelled while it waits still holds its place until the one ahead is done.
        last = Task {
            await previous?.value
            await job.value
        }
        // The only reader from here on. It ends when the client goes away, which cancels that client's own job.
        let watcher = Task {
            while case .data = await connection.read(timeout: nil) {}
            answer.yield(nil)
        }
        var iterator = answers.makeAsyncIterator()
        guard let next = await iterator.next(), let response = next else {
            job.cancel()
            return
        }
        upload.discard()
        await connection.finish(with: response.serialized(), timeout: limits.send)
        connection.close(after: limits.linger)
        await watcher.value
    }
}

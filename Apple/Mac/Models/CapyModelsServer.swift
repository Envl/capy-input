import Darwin
import Foundation

/// Serializes native model inference and tracks feature flags + proposal caching
/// for incoming Squirrel IPC requests.
actor CapyModelsEngine {
    static let shared = CapyModelsEngine()

    private let teacher: NativeContextualTeacher
    private let recovery: ChineseKeyRecovery

    private var decoder: ExactSentenceDecoder?

    private var contextRerankingEnabled = false
    private var typoRecoveryEnabled = false

    private struct ProposalKey: Hashable {
        let layout: ChineseKeyRecovery.Layout
        let raw: String
    }

    private var proposalCache: [ProposalKey: ChineseKeyRecovery.Proposals] = [:]
    private var proposalOrder: [ProposalKey] = []
    private let maxCachedProposals = 32

    init(
        teacher: NativeContextualTeacher = .shared,
        recovery: ChineseKeyRecovery = .shared
    ) {
        self.teacher = teacher
        self.recovery = recovery
    }

    func configure(contextReranking: Bool, typoRecovery: Bool) async {
        contextRerankingEnabled = contextReranking
        typoRecoveryEnabled = typoRecovery

        if contextReranking || typoRecovery {
            if decoder == nil, let folder = Bundle.main.resourceURL?.appendingPathComponent("Models") {
                decoder = ExactSentenceDecoder(folder: folder)
            }
        } else {
            decoder = nil
        }

        if typoRecovery {
            await recovery.prewarm()
            await teacher.prewarm()
        } else {
            proposalCache.removeAll(keepingCapacity: false)
            proposalOrder.removeAll(keepingCapacity: false)
            await recovery.evict()
            if contextReranking {
                await teacher.prewarm()
            } else {
                await teacher.evict()
            }
            capy_release_unused_heap_memory()
        }
    }

    func evictAll() async {
        decoder = nil
        contextRerankingEnabled = false
        typoRecoveryEnabled = false
        proposalCache.removeAll(keepingCapacity: false)
        proposalOrder.removeAll(keepingCapacity: false)
        await recovery.evict()
        await teacher.evict()
        capy_release_unused_heap_memory()
    }

    func handle(line: String) async -> String {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard let kind = fields.first else { return "OK" }
        switch kind {
        case "P", "P2":
            return await handlePropose(fields: fields)
        case "E", "E2":
            return await handleEvaluate(fields: fields)
        default:
            return "OK"
        }
    }

    private func handlePropose(fields: [Substring]) async -> String {
        guard typoRecoveryEnabled, fields.count >= 3, let layout = ChineseKeyRecovery.Layout(field: fields[1]) else { return "OK" }
        let raw = String(fields[2])
        guard let proposals = await cachedProposals(raw: raw, layout: layout),
              !proposals.codes.isEmpty else {
            return "OK"
        }
        return "OK\t" + proposals.codes.joined(separator: "\t")
    }

    private func handleEvaluate(fields: [Substring]) async -> String {
        guard fields.count >= 5, let modeRaw = Int32(fields[1]), (0...6).contains(modeRaw) else { return "OK\t0\t\t\t" }
        let layout = ChineseKeyRecovery.Layout(rawValue: modeRaw)
        let doublePinyin = DoublePinyinConverter.Scheme(rawValue: modeRaw)
        let raw = String(fields[2])
        let rawBefore = String(fields[3])
        let nativeTitles = fields[4].isEmpty
            ? []
            : fields[4].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        let previewField = fields.count >= 6 ? fields[5] : Substring("")

        // The optional coverage mask comes from the Rime segment. Older filters omit it.
        let exact = decoder?.candidates(
            raw: raw, doublePinyin: doublePinyin, before: rawBefore,
            nativeTitles: nativeTitles, coverage: fields.count >= 7 ? fields[6] : ""
        ) ?? (nativeRanks: [], sentence: "")

        var promotedRecoveryTitle = ""
        var promotedRecoveryCode = ""
        var extraEntries: [String] = []

        if typoRecoveryEnabled, let layout, !previewField.isEmpty,
           let proposals = await cachedProposals(raw: raw, layout: layout),
           !proposals.codes.isEmpty {
            var previewsByCode: [String: [String]] = [:]
            for group in previewField.split(separator: "\u{1F}", omittingEmptySubsequences: true) {
                let parts = group.split(separator: "\u{1E}", omittingEmptySubsequences: false)
                guard let codePart = parts.first, !codePart.isEmpty else { continue }
                let titles = parts.dropFirst().prefix(3).map(String.init).filter { !$0.isEmpty }
                previewsByCode[String(codePart)] = titles
            }
            let alignedPreviews = proposals.codes.map { previewsByCode[$0] ?? [] }
            let leadTitle = nativeTitles.first ?? ""
            if let decision = await recovery.rank(
                raw: raw,
                layout: layout,
                proposals: proposals,
                leadTitle: leadTitle,
                previews: alignedPreviews,
                nativeTitles: nativeTitles
            ) {
                if let promoted = decision.promoted {
                    promotedRecoveryTitle = Self.sanitize(promoted.title)
                    promotedRecoveryCode = Self.sanitize(promoted.code)
                }
                let extras = decision.promoted != nil ? Array(decision.extras.dropFirst()) : decision.extras
                for offer in extras {
                    let title = Self.sanitize(offer.title)
                    let code = Self.sanitize(offer.code)
                    if !title.isEmpty {
                        extraEntries.append(title + "\u{1E}" + code)
                    }
                }
            }
        }

        var promotedNativeOneBased = 0
        var nativeRanks = exact.nativeRanks
        if contextRerankingEnabled, promotedRecoveryTitle.isEmpty, nativeTitles.count >= 2 {
            let before = ChineseInputContext.paragraphSuffix(rawBefore, limit: 64)
            if !before.isEmpty {
                let offers = Self.contextOffers(from: nativeTitles)
                if nativeRanks.isEmpty && exact.sentence.isEmpty {
                    if nativeTitles.first?.unicodeScalars.count == 1, let decoder {
                        if let winner = decoder.singleCharacterWinner(
                            before: before, raw: raw, doublePinyin: doublePinyin, nativeTitles: nativeTitles
                        ) {
                            promotedNativeOneBased = winner + 1
                        }
                    } else if let winner = await teacher.promotedIndex(before: before, offers: offers) {
                        promotedNativeOneBased = winner + 1
                    }
                } else if fields.count >= 8 {
                    nativeRanks = await rankWordAlternatives(before: before, offers: offers, ranks: nativeRanks,
                                                             ordinaryMask: fields[7])
                }
            }
        }

        let protectedRanks = nativeRanks.map(String.init).joined(separator: ",")
        let extrasPayload = extraEntries.joined(separator: "\u{1F}")
        return "OK\t\(promotedNativeOneBased)\t\(promotedRecoveryTitle)\t\(promotedRecoveryCode)\t\(extrasPayload)\t\(protectedRanks)\t\(exact.sentence)"
    }

    /// Only move a known, exact dictionary word into the second position. Learned choices
    /// and full-span custom entries keep their precedence in the Lua filter.
    private func rankWordAlternatives(before: String, offers: [NativeContextualTeacher.Offer],
                                      ranks: [Int], ordinaryMask: Substring) async -> [Int] {
        guard ranks.count >= 3, ranks.first == 1, let lead = offers.first, let decoder,
              decoder.isKnownWord(lead.title) else { return ranks }
        let ordinary = Array(ordinaryMask)
        guard ordinary.first == "1", ordinary.count >= (ranks.max() ?? 0) else { return ranks }
        let words = offers.filter { offer in
            ranks.contains(offer.nativeRank + 1) && ordinary[offer.nativeRank] == "1" && decoder.isKnownWord(offer.title)
        }
        // The training and development replay selected a two-point margin over the native lead.
        guard let winner = await teacher.promotedIndex(before: before, offers: words, minimumMargin: 2),
              let index = ranks.firstIndex(of: winner + 1), index > 1 else { return ranks }
        let comparableRanks = Set(words.map { $0.nativeRank + 1 })
        guard ranks[1..<index].allSatisfy(comparableRanks.contains) else { return ranks }
        var ordered = ranks
        ordered.insert(ordered.remove(at: index), at: 1)
        return ordered
    }

    private func cachedProposals(raw: String, layout: ChineseKeyRecovery.Layout) async -> ChineseKeyRecovery.Proposals? {
        let key = ProposalKey(layout: layout, raw: raw)
        if let cached = proposalCache[key] { return cached }
        guard let computed = await recovery.propose(raw: raw, layout: layout) else { return nil }
        if proposalCache.count >= maxCachedProposals, let oldest = proposalOrder.first {
            proposalOrder.removeFirst()
            proposalCache.removeValue(forKey: oldest)
        }
        proposalCache[key] = computed
        proposalOrder.append(key)
        return computed
    }

    private static func contextOffers(from nativeTitles: [String]) -> [NativeContextualTeacher.Offer] {
        guard let leader = nativeTitles.first else { return [] }
        let leaderLength = leader.unicodeScalars.count
        guard (1...32).contains(leaderLength),
              leader.unicodeScalars.contains(where: ChineseInputContext.isHan) else {
            return []
        }
        var seen: Set<String> = [leader]
        var offers: [NativeContextualTeacher.Offer] = [.init(nativeRank: 0, title: leader)]
        for (index, title) in nativeTitles.enumerated().dropFirst() {
            guard offers.count < 8 else { break }
            guard title.unicodeScalars.count == leaderLength,
                  title.unicodeScalars.contains(where: ChineseInputContext.isHan),
                  seen.insert(title).inserted else { continue }
            offers.append(.init(nativeRank: index, title: title))
        }
        return offers
    }

    private static func sanitize(_ value: String) -> String {
        value.replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\u{1E}", with: "")
            .replacingOccurrences(of: "\u{1F}", with: "")
    }
}

/// Non-blocking Unix domain socket server hosting `CapyModelsEngine` for Squirrel's
/// `capy_models.lua` filter.
final class CapyModelsServer {
    private let socketURL: URL
    private let engine: CapyModelsEngine
    private let queue = DispatchQueue(label: "com.capyinput.companion.models.ipc", qos: .userInteractive)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [ObjectIdentifier: ClientConnection] = [:]

    init(socketURL: URL, engine: CapyModelsEngine = .shared) {
        self.socketURL = socketURL
        self.engine = engine
    }

    deinit {
        stop()
    }

    func start() throws {
        var startError: Error?
        queue.sync {
            guard listenFD < 0 else { return }
            do {
                try startLocked()
            } catch {
                startError = error
            }
        }
        if let startError { throw startError }
    }

    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func startLocked() throws {
        let dir = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let bytes = Array(path.utf8)
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }

        chmod(path, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        source.setCancelHandler {
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    private func stopLocked() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        for client in clients.values {
            client.closeNow()
        }
        clients.removeAll()
        unlink(socketURL.path)
    }

    private func acceptPendingClients() {
        guard listenFD >= 0 else { return }
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let connection = ClientConnection(fd: clientFD, queue: queue, engine: engine) { [weak self] conn in
                self?.clients.removeValue(forKey: ObjectIdentifier(conn))
            }
            clients[ObjectIdentifier(connection)] = connection
            connection.start()
        }
    }
}

private final class ClientConnection: @unchecked Sendable {
    private static let maxLineBytes = 16_384

    private let fd: Int32
    private let queue: DispatchQueue
    private let engine: CapyModelsEngine
    private let onClose: (ClientConnection) -> Void
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var pendingLines: [String] = []
    private var processing = false
    private var closed = false

    init(fd: Int32, queue: DispatchQueue, engine: CapyModelsEngine, onClose: @escaping (ClientConnection) -> Void) {
        self.fd = fd
        self.queue = queue
        self.engine = engine
        self.onClose = onClose
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.readAvailable()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        readSource = source
        source.resume()
    }

    func closeNow() {
        guard !closed else { return }
        closed = true
        pendingLines.removeAll()
        buffer.removeAll()
        readSource?.cancel()
        readSource = nil
        onClose(self)
    }

    private func readAvailable() {
        guard !closed else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                buffer.append(chunk, count: n)
                if buffer.count > Self.maxLineBytes * 4 {
                    closeNow()
                    return
                }
            } else if n == 0 {
                closeNow()
                return
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                closeNow()
                return
            }
        }

        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if lineData.count <= Self.maxLineBytes,
               let line = String(data: lineData, encoding: .utf8) {
                pendingLines.append(line)
            }
        }

        drainQueue()
    }

    private func drainQueue() {
        guard !closed, !processing, !pendingLines.isEmpty else { return }
        processing = true
        let line = pendingLines.removeFirst()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let response = await self.engine.handle(line: line) + "\n"
            self.queue.async {
                guard !self.closed else { return }
                let ok = self.writeAll(response)
                self.processing = false
                if ok {
                    self.drainQueue()
                } else {
                    self.closeNow()
                }
            }
        }
    }

    private func writeAll(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { raw in
                send(fd, raw.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if n > 0 {
                sent += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = poll(&pfd, 1, 50)
                if pr > 0 { continue }
            }
            return false
        }
        return true
    }
}

import Foundation
import Darwin

public enum EngineError: LocalizedError {
    case unavailable, stopped, timedOut, invalidResponse, transcriberUnavailable, inference(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Model atau mesin lokal belum ditemukan. Pilih lokasinya di Pengaturan."
        case .stopped: return "Mesin lokal berhenti. Coba muat ulang model melalui Pengaturan."
        case .timedOut: return "Model membutuhkan waktu terlalu lama. Coba lagi dengan menutup aplikasi berat lainnya."
        case .invalidResponse: return "Mesin lokal menghasilkan embedding yang tidak valid."
        case .transcriberUnavailable: return "Model transkripsi Whisper belum ditemukan di Mac ini."
        case .inference(let message): return message
        }
    }
}

public enum RequestPriority: Int, Sendable {
    case background = 0
    case interactive = 1
}

/// Event-driven, non-blocking stdout line reader using kqueue (`DispatchSourceRead`).
/// Eliminates polling sleep jitter while supporting instant cancellation, timeouts, and EOF detection.
private final class PipeLineReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "id.carfo.engine-pipe", qos: .userInitiated)
    private let lock = NSLock()
    private var handle: FileHandle?
    private var source: DispatchSourceRead?
    private var pending = Data()
    private var closed = false
    private var waiterID: UUID?
    private var waiter: CheckedContinuation<Data?, Error>?
    private var timeoutWork: DispatchWorkItem?
    private let maxPendingBytes = 4_000_000

    init(fileHandle: FileHandle) {
        self.handle = fileHandle
        let fd = fileHandle.fileDescriptor
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.drainAvailable()
        }
        readSource.setCancelHandler {
            try? fileHandle.close()
        }
        self.source = readSource
        readSource.resume()
    }

    deinit {
        close()
    }

    func close() {
        var cont: CheckedContinuation<Data?, Error>?
        var src: DispatchSourceRead?
        lock.lock()
        if !closed {
            closed = true
            timeoutWork?.cancel()
            timeoutWork = nil
            cont = waiter
            waiter = nil
            waiterID = nil
            src = source
            source = nil
            handle = nil
            pending.removeAll()
        }
        lock.unlock()
        src?.cancel()
        cont?.resume(returning: nil)
    }

    private func drainAvailable() {
        var lineToDeliver: Data?
        var deliverEOF = false
        var contToResume: CheckedContinuation<Data?, Error>?
        var shouldCancelSource: DispatchSourceRead?

        lock.lock()
        guard !closed, let fd = handle?.fileDescriptor else {
            lock.unlock()
            return
        }
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count > 0 {
                pending.append(contentsOf: chunk.prefix(count))
                if pending.count > maxPendingBytes {
                    closed = true
                    shouldCancelSource = source
                    source = nil
                    handle = nil
                    pending.removeAll()
                    deliverEOF = true
                    break
                }
            } else if count == 0 {
                closed = true
                shouldCancelSource = source
                source = nil
                handle = nil
                deliverEOF = true
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { break }
                closed = true
                shouldCancelSource = source
                source = nil
                handle = nil
                deliverEOF = true
                break
            }
        }

        if let nl = pending.firstIndex(of: 10), let cont = waiter {
            let line = Data(pending.prefix(upTo: nl))
            pending.removeSubrange(...nl)
            lineToDeliver = line
            contToResume = cont
            waiter = nil
            waiterID = nil
            timeoutWork?.cancel()
            timeoutWork = nil
        } else if deliverEOF, let cont = waiter {
            contToResume = cont
            waiter = nil
            waiterID = nil
            timeoutWork?.cancel()
            timeoutWork = nil
        }
        lock.unlock()

        shouldCancelSource?.cancel()
        if let cont = contToResume {
            if let line = lineToDeliver {
                cont.resume(returning: line)
            } else {
                cont.resume(returning: nil)
            }
        }
    }

    private func cancelWaiter(id: UUID, error: Error) {
        var cont: CheckedContinuation<Data?, Error>?
        lock.lock()
        if waiterID == id {
            cont = waiter
            waiter = nil
            waiterID = nil
            timeoutWork?.cancel()
            timeoutWork = nil
        }
        lock.unlock()
        cont?.resume(throwing: error)
    }

    private func popBufferedLine() -> (done: Bool, line: Data?) {
        lock.withLock {
            if let nl = pending.firstIndex(of: 10) {
                let line = Data(pending.prefix(upTo: nl))
                pending.removeSubrange(...nl)
                return (true, line)
            }
            if closed {
                return (true, nil)
            }
            return (false, nil)
        }
    }

    func nextLine(deadline: Date) async throws -> Data? {
        try Task.checkCancellation()
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw EngineError.timedOut }

        // Fast path: line already buffered in memory
        let immediate = popBufferedLine()
        if immediate.done {
            return immediate.line
        }

        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let nl = pending.firstIndex(of: 10) {
                        let line = Data(pending.prefix(upTo: nl))
                        pending.removeSubrange(...nl)
                        continuation.resume(returning: line)
                        return
                    }
                    if closed {
                        continuation.resume(returning: nil)
                        return
                    }
                    waiterID = id
                    waiter = continuation
                    let timer = DispatchWorkItem { [weak self] in
                        self?.cancelWaiter(id: id, error: EngineError.timedOut)
                    }
                    timeoutWork = timer
                    queue.asyncAfter(deadline: .now() + remaining, execute: timer)
                }
            }
        } onCancel: {
            self.cancelWaiter(id: id, error: CancellationError())
        }
    }
}

public actor LocalEngine {
    private struct Waiter {
        let id: UUID
        let priority: RequestPriority
        let continuation: CheckedContinuation<Void, Error>
    }
    private var process: Process?
    private var input: FileHandle?
    private var reader: PipeLineReader?
    private var idleTask: Task<Void, Never>?
    private var installation: LocalModelInstallation
    private let script: URL
    private let logDirectory: URL
    private var nextRequestId: UInt64 = 1
    private var requestOwner: UUID?
    private var waiters: [Waiter] = []
    private var pendingWaiterIDs = Set<UUID>()
    private var cancelledWaiters = Set<UUID>()
    private var abandonedResponses = 0
    private let maxAbandonedResponses = 4
    private var supportsImageBatch = true
    private var supportsAudioBatch = true
    public let idleSeconds: TimeInterval

    public init(installation: LocalModelInstallation, script: URL, logDirectory: URL, idleSeconds: TimeInterval = 300) {
        self.installation = installation; self.script = script; self.logDirectory = logDirectory
        self.idleSeconds = idleSeconds
    }
    deinit {
        idleTask?.cancel()
        reader?.close()
        if process?.isRunning == true { process?.terminate() }
    }
    public func configure(_ value: LocalModelInstallation) {
        stop(); installation = value
    }
    private func terminateProcess() {
        abandonedResponses = 0
        if process?.isRunning == true { process?.terminate() }
        try? input?.close()
        reader?.close()
        process = nil; input = nil; reader = nil
    }
    public func stop() {
        idleTask?.cancel(); idleTask = nil
        requestOwner = nil
        terminateProcess()
        wakeNextWaiter()
    }
    public func purge() async {
        guard process?.isRunning == true else { return }
        _ = try? await request(["op": "purge"], timeout: 10, priority: .background, terminateOnCancel: false)
    }
    /// Asynchronously pre-warms the worker and loads model weights when idle so the first query is warm.
    public func warmUp() async {
        guard installation.isAvailable, process?.isRunning != true, requestOwner == nil else { return }
        _ = try? await request(["op": "verify"], timeout: 60, priority: .background, terminateOnCancel: false)
    }
    private func acquireSlot(priority: RequestPriority) async throws -> UUID {
        try Task.checkCancellation()
        if requestOwner == nil {
            let owner = UUID()
            requestOwner = owner
            return owner
        }
        let waiterID = UUID()
        pendingWaiterIDs.insert(waiterID)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                pendingWaiterIDs.remove(waiterID)
                if Task.isCancelled || cancelledWaiters.remove(waiterID) != nil {
                    continuation.resume(throwing: CancellationError())
                } else if requestOwner == nil {
                    requestOwner = waiterID
                    continuation.resume()
                } else {
                    waiters.append(Waiter(id: waiterID, priority: priority, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
        cancelledWaiters.remove(waiterID)
        if Task.isCancelled {
            if requestOwner == waiterID { releaseSlot(owner: waiterID) }
            throw CancellationError()
        }
        return waiterID
    }
    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else if pendingWaiterIDs.contains(id) {
            cancelledWaiters.insert(id)
        }
    }
    private func releaseSlot(owner: UUID) {
        guard requestOwner == owner else { return }
        requestOwner = nil
        wakeNextWaiter()
    }
    private func wakeNextWaiter() {
        guard requestOwner == nil else { return }
        guard !waiters.isEmpty else {
            if process?.isRunning == true { resetIdleTimer() }
            return
        }
        var bestIndex = 0
        for index in 1..<waiters.count {
            if waiters[index].priority.rawValue > waiters[bestIndex].priority.rawValue {
                bestIndex = index
            }
        }
        let next = waiters.remove(at: bestIndex)
        requestOwner = next.id
        next.continuation.resume()
    }
    private func resetIdleTimer() {
        idleTask?.cancel()
        let seconds = idleSeconds
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.stop()
        }
    }
    public func verify(timeout: TimeInterval = 180) async throws -> String {
        let response = try await request(["op": "verify"], timeout: timeout, priority: .interactive, terminateOnCancel: false)
        return response["backend"] as? String ?? "MLX"
    }
    public func embed(query: String, mode: SearchMode) async throws -> [Float] {
        try vector(await request(["op": "text", "text": mode.queryText(query)], priority: .interactive, terminateOnCancel: false))
    }
    public func embed(frames: [URL], maxSoftTokens: Int? = nil) async throws -> [Float] {
        var payload: [String: Any] = ["op": "images", "paths": frames.map(\.path)]
        if let maxSoftTokens { payload["max_soft_tokens"] = maxSoftTokens }
        return try vector(await request(payload, priority: .background, terminateOnCancel: true))
    }
    /// Embeds multiple image/video segments in a single batched GPU forward pass.
    /// Gracefully falls back to individual calls if talking to a legacy/mock worker.
    public func embedImageBatch(items: [[URL]], maxSoftTokens: Int? = nil) async throws -> [[Float]] {
        guard !items.isEmpty else { return [] }
        if items.count == 1 {
            return [try await embed(frames: items[0], maxSoftTokens: maxSoftTokens)]
        }
        if supportsImageBatch {
            var payload: [String: Any] = ["op": "images_batch", "items": items.map { $0.map(\.path) }]
            if let maxSoftTokens { payload["max_soft_tokens"] = maxSoftTokens }
            do {
                let response = try await request(payload, priority: .background, terminateOnCancel: true)
                return try vectors(response, expectedCount: items.count)
            } catch EngineError.invalidResponse {
                supportsImageBatch = false
            } catch EngineError.inference(let msg) where msg.contains("tidak dikenali") {
                supportsImageBatch = false
            }
        }
        var results: [[Float]] = []
        results.reserveCapacity(items.count)
        for frames in items {
            try Task.checkCancellation()
            results.append(try await embed(frames: frames, maxSoftTokens: maxSoftTokens))
        }
        return results
    }
    public func embed(audio: URL, offset: Double? = nil, duration: Double? = nil) async throws -> [Float] {
        var payload: [String: Any] = ["op": "audio", "path": audio.path]
        if let offset { payload["offset"] = offset }
        if let duration { payload["duration"] = duration }
        return try vector(await request(payload, priority: .background, terminateOnCancel: true))
    }
    /// Embeds multiple audio segments from the same WAV file in a single batched GPU forward pass.
    public func embedAudioBatch(audio: URL, segments: [(offset: Double, duration: Double)]) async throws -> [[Float]] {
        guard !segments.isEmpty else { return [] }
        if segments.count == 1 {
            return [try await embed(audio: audio, offset: segments[0].offset, duration: segments[0].duration)]
        }
        if supportsAudioBatch {
            let segPayloads: [[String: Any]] = segments.map { ["offset": $0.offset, "duration": $0.duration] }
            let payload: [String: Any] = ["op": "audio_batch", "path": audio.path, "segments": segPayloads]
            do {
                let response = try await request(payload, priority: .background, terminateOnCancel: true)
                return try vectors(response, expectedCount: segments.count)
            } catch EngineError.invalidResponse {
                supportsAudioBatch = false
            } catch EngineError.inference(let msg) where msg.contains("tidak dikenali") {
                supportsAudioBatch = false
            }
        }
        var results: [[Float]] = []
        results.reserveCapacity(segments.count)
        for seg in segments {
            try Task.checkCancellation()
            results.append(try await embed(audio: audio, offset: seg.offset, duration: seg.duration))
        }
        return results
    }
    /// Embeds transcript lines as retrieval documents, in batches up to 64.
    public func embed(documents: [String]) async throws -> [[Float]] {
        var output: [[Float]] = []
        output.reserveCapacity(documents.count)
        for start in stride(from: 0, to: documents.count, by: 64) {
            try Task.checkCancellation()
            let batch = Array(documents[start..<min(documents.count, start + 64)]).map { "title: none | text: \($0)" }
            let response = try await request(["op": "texts", "texts": batch], priority: .background, terminateOnCancel: true)
            output += try vectors(response, expectedCount: batch.count)
        }
        return output
    }
    /// Transcribes a 16 kHz mono WAV with Whisper and returns sentence-level cues in seconds.
    /// Long audio is chunked into units (default 60s) to allow prompt cancellation.
    public func transcribe(audio: URL, duration: Double, chunkSize: Double = 60, language: String? = nil) async throws -> [TranscriptCue] {
        guard installation.whisperDirectory != nil else { throw EngineError.transcriberUnavailable }
        if duration <= chunkSize {
            var payload: [String: Any] = ["op": "transcribe", "path": audio.path]
            if let language { payload["language"] = language }
            let response = try await request(payload, timeout: max(300, duration * 3), priority: .background, terminateOnCancel: true)
            return try parseCues(response)
        }
        var allCues: [TranscriptCue] = []
        var offset: Double = 0
        while offset < duration {
            try Task.checkCancellation()
            let chunkDuration = min(chunkSize, duration - offset)
            var payload: [String: Any] = [
                "op": "transcribe",
                "path": audio.path,
                "offset": offset,
                "duration": chunkDuration
            ]
            if let language { payload["language"] = language }
            let response = try await request(payload, timeout: max(60, chunkDuration * 3), priority: .background, terminateOnCancel: true)
            allCues += try parseCues(response)
            offset += chunkSize
        }
        return allCues
    }
    private func parseCues(_ response: [String: Any]) throws -> [TranscriptCue] {
        guard let rows = response["cues"] as? [[String: Any]] else { throw EngineError.invalidResponse }
        return rows.compactMap { row in
            guard let start = (row["start"] as? NSNumber)?.doubleValue, let end = (row["end"] as? NSNumber)?.doubleValue,
                  let text = row["text"] as? String, start.isFinite, end > start else { return nil }
            return TranscriptCue(start: start, end: end, text: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    private func decodeFloat32Base64(_ b64: String, expectedFloats: Int) throws -> [Float] {
        guard let data = Data(base64Encoded: b64), data.count == expectedFloats * MemoryLayout<Float>.size else {
            throw EngineError.invalidResponse
        }
        return [Float](unsafeUninitializedCapacity: expectedFloats) { buf, initialized in
            _ = data.withUnsafeBytes { raw in
                memcpy(buf.baseAddress!, raw.baseAddress!, data.count)
            }
            initialized = expectedFloats
        }
    }
    private func vector(_ response: [String: Any]) throws -> [Float] {
        if let b64 = response["embedding_f32"] as? String {
            let floats = try decodeFloat32Base64(b64, expectedFloats: 768)
            guard let normalized = VectorMath.normalized(floats) else { throw EngineError.invalidResponse }
            return normalized
        }
        guard let values = response["embedding"] as? [NSNumber], values.count == 768,
              let normalized = VectorMath.normalized(values.map(\.floatValue)) else { throw EngineError.invalidResponse }
        return normalized
    }
    private func vectors(_ response: [String: Any], expectedCount: Int) throws -> [[Float]] {
        if let b64 = response["embeddings_f32"] as? String {
            let flat = try decodeFloat32Base64(b64, expectedFloats: expectedCount * 768)
            var out: [[Float]] = []
            out.reserveCapacity(expectedCount)
            for i in 0..<expectedCount {
                let slice = Array(flat[(i * 768)..<((i + 1) * 768)])
                guard let normalized = VectorMath.normalized(slice) else { throw EngineError.invalidResponse }
                out.append(normalized)
            }
            return out
        }
        guard let rows = response["embeddings"] as? [[NSNumber]], rows.count == expectedCount else {
            throw EngineError.invalidResponse
        }
        return try rows.map { try vector(["embedding": $0]) }
    }
    private func start() throws {
        if process?.isRunning == true, reader != nil { return }
        terminateProcess()
        guard let python = installation.pythonExecutable, let model = installation.modelDirectory else { throw EngineError.unavailable }
        let worker = Process()
        worker.executableURL = python
        worker.arguments = ["-I", "-B", "-u", script.path, "--model", model.path] + (installation.whisperDirectory.map { ["--whisper", $0.path] } ?? [])
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_OFFLINE"] = "1"; environment["TRANSFORMERS_OFFLINE"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"; environment["DO_NOT_TRACK"] = "1"
        environment["TOKENIZERS_PARALLELISM"] = "false"; environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment.removeValue(forKey: "PYTHONPATH"); environment.removeValue(forKey: "PYTHONHOME")
        environment["PYTHONNOUSERSITE"] = "1"
        worker.environment = environment
        let incoming = Pipe(), outgoing = Pipe()
        worker.standardInput = incoming; worker.standardOutput = outgoing
        let log = logDirectory.appendingPathComponent("engine.log")
        _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        let errorLog = try FileHandle(forWritingTo: log)
        defer { try? errorLog.close() }
        worker.standardError = errorLog
        try worker.run()
        process = worker
        input = incoming.fileHandleForWriting
        reader = PipeLineReader(fileHandle: outgoing.fileHandleForReading)
        abandonedResponses = 0
        supportsImageBatch = true
        supportsAudioBatch = true
    }
    public func request(
        _ payload: [String: Any],
        timeout: TimeInterval = 180,
        priority: RequestPriority = .interactive,
        terminateOnCancel: Bool = false
    ) async throws -> sending [String: Any] {
        try Task.checkCancellation()
        idleTask?.cancel(); idleTask = nil

        let owner = try await acquireSlot(priority: priority)
        defer {
            releaseSlot(owner: owner)
        }
        idleTask?.cancel(); idleTask = nil

        try Task.checkCancellation()
        if abandonedResponses >= maxAbandonedResponses {
            terminateProcess()
        }
        try start()
        guard let input, let currentReader = reader else { throw EngineError.stopped }

        let reqId = nextRequestId
        nextRequestId += 1
        var payloadWithId = payload
        payloadWithId["id"] = reqId

        var bytes = try JSONSerialization.data(withJSONObject: payloadWithId)
        bytes.append(10)
        do {
            try input.write(contentsOf: bytes)
        } catch {
            terminateProcess()
            throw EngineError.stopped
        }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            guard requestOwner == owner else { throw EngineError.stopped }
            if Task.isCancelled {
                if terminateOnCancel { terminateProcess() }
                else { abandonedResponses += 1 }
                throw CancellationError()
            }

            let line: Data?
            do {
                line = try await currentReader.nextLine(deadline: deadline)
            } catch is CancellationError {
                if requestOwner == owner {
                    if terminateOnCancel { terminateProcess() }
                    else { abandonedResponses += 1 }
                }
                throw CancellationError()
            } catch EngineError.timedOut {
                if requestOwner == owner { terminateProcess() }
                throw EngineError.timedOut
            }

            guard requestOwner == owner else { throw EngineError.stopped }
            guard let line else {
                terminateProcess()
                throw EngineError.stopped
            }

            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                terminateProcess()
                throw EngineError.invalidResponse
            }
            if let resId = (object["id"] as? NSNumber)?.uint64Value ?? (object["id"] as? UInt64) {
                if resId != reqId {
                    if abandonedResponses > 0 { abandonedResponses -= 1 }
                    continue
                }
            } else if abandonedResponses > 0 {
                abandonedResponses -= 1
                continue
            }
            if object["ok"] as? Bool == false {
                throw EngineError.inference(object["error"] as? String ?? "Model tidak dapat memproses media ini.")
            }
            return object
        }
    }
}

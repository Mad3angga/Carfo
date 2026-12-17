import Foundation
import Accelerate

private struct SendableF16Ptr: @unchecked Sendable {
    let ptr: UnsafePointer<SIMD8<Float16>>
}

private struct SendableFloatPtr: @unchecked Sendable {
    let ptr: UnsafePointer<Float>
}

private struct SendableMutFloatPtr: @unchecked Sendable {
    let ptr: UnsafeMutablePointer<Float>
}

private struct SendableInt32Ptr: @unchecked Sendable {
    let ptr: UnsafePointer<Int32>
}

/// Contiguous vector matrix storage holding either Float16 (for high-dim real embeddings like 768-d,
/// giving 2x lower RAM/bandwidth and native ARM64 NEON SIMD8<Float16> FMLA) or Float32 (for small/arbitrary dims).
/// Supports zero-copy memory-mapped file slices at startup.
final class VectorMatrixStorage: @unchecked Sendable {
    let isFloat16: Bool
    let count: Int // number of scalar elements (rows * dim)
    private let f16Array: ContiguousArray<Float16>?
    private let f32Array: ContiguousArray<Float>?
    private let mappedData: Data?
    private let byteOffset: Int

    init(f16: ContiguousArray<Float16>) {
        self.isFloat16 = true
        self.count = f16.count
        self.f16Array = f16
        self.f32Array = nil
        self.mappedData = nil
        self.byteOffset = 0
    }

    init(f32: ContiguousArray<Float>) {
        self.isFloat16 = false
        self.count = f32.count
        self.f16Array = nil
        self.f32Array = f32
        self.mappedData = nil
        self.byteOffset = 0
    }

    init(mappedData: Data, byteOffset: Int, elementCount: Int, isFloat16: Bool) {
        self.isFloat16 = isFloat16
        self.count = elementCount
        self.f16Array = nil
        self.f32Array = nil
        self.mappedData = mappedData
        self.byteOffset = byteOffset
    }

    var isEmpty: Bool { count == 0 }

    func withF16Pointer<R>(_ body: (UnsafePointer<Float16>) -> R) -> R {
        if let f16Array {
            return f16Array.withUnsafeBufferPointer { body($0.baseAddress!) }
        }
        return mappedData!.withUnsafeBytes { raw in
            body(raw.baseAddress!.advanced(by: byteOffset).assumingMemoryBound(to: Float16.self))
        }
    }

    func withF32Pointer<R>(_ body: (UnsafePointer<Float>) -> R) -> R {
        if let f32Array {
            return f32Array.withUnsafeBufferPointer { body($0.baseAddress!) }
        }
        return mappedData!.withUnsafeBytes { raw in
            body(raw.baseAddress!.advanced(by: byteOffset).assumingMemoryBound(to: Float.self))
        }
    }

    func copyBytes(into data: inout Data) {
        guard count > 0 else { return }
        if isFloat16 {
            withF16Pointer { ptr in
                data.append(UnsafeBufferPointer(start: ptr, count: count))
            }
        } else {
            withF32Pointer { ptr in
                data.append(UnsafeBufferPointer(start: ptr, count: count))
            }
        }
    }
}

/// Read-only flat array backed either by an in-memory array or an aligned mmap slice.
final class MappedScalarArray<T>: @unchecked Sendable {
    private let array: [T]?
    private let mappedData: Data?
    private let byteOffset: Int
    let count: Int

    init(_ array: [T]) {
        self.array = array
        self.mappedData = nil
        self.byteOffset = 0
        self.count = array.count
    }

    init(mappedData: Data, byteOffset: Int, count: Int) {
        self.array = nil
        self.mappedData = mappedData
        self.byteOffset = byteOffset
        self.count = count
    }

    @inline(__always)
    func withPointer<R>(_ body: (UnsafePointer<T>) -> R) -> R {
        if let array {
            return array.withUnsafeBufferPointer { body($0.baseAddress!) }
        }
        return mappedData!.withUnsafeBytes { raw in
            body(raw.baseAddress!.advanced(by: byteOffset).assumingMemoryBound(to: T.self))
        }
    }

    func copyBytes(into data: inout Data) {
        guard count > 0 else { return }
        withPointer { ptr in
            data.append(UnsafeBufferPointer(start: ptr, count: count))
        }
    }
}

/// Reusable, read-optimized in-memory search index combining:
/// 1. Pre-normalized filenames/stems/cues with inverted exact, 3-char prefix, and numeric posting lists.
/// 2. Contiguous SoA unit-normalized FP16/FP32 matrices scored via 16-block ARM64 NEON SIMD8<Float16> FMLA.
/// 3. Pre-computed alphabetical tie-break ranks (eliminating ICU localizedStandardCompare inside Top-K heaps).
/// 4. Zero-copy mmap binary sidecar (`CFV2`) for sub-3 ms vector loading at startup.
public final class SearchIndex: @unchecked Sendable {
    struct ClipLexical {
        let folderID: UUID
        let mediaType: MediaType
        let hasAudio: Bool
        let isTranscribed: Bool
        let normTextPadded: String
        let normText: String
        let normStem: String
        let words: [String]
        let name: String
    }

    struct CueLexical {
        let clipIdx: Int32
        let localIdx: Int32
        let start: Double
        let normTextPadded: String
        let normText: String
        let words: [String]
        let cue: TranscriptCue
    }

    public let clips: [FootageClip]
    let clipLexical: [ClipLexical]

    // Lazy cached natural-sort rank per clip (avoids thousands of ICU localizedStandardCompare calls during score ties)
    private let rankLock = NSLock()
    private var cachedNameRank: [Int32]?

    // Optional mmap segment time spans when loaded from binary cache without allocating VideoSegment UUIDs
    let cachedSegOffsets: MappedScalarArray<Int32>?
    let cachedSegStarts: MappedScalarArray<Double>?
    let cachedSegEnds: MappedScalarArray<Double>?

    // Dialogue cues
    let sortedClipCues: [[TranscriptCue]]
    let cues: [CueLexical]
    let hasTranscribedDialogueClips: Bool

    // Clip filename inverted index
    let clipExactWord: [String: [Int32]]
    let clipPrefix3: [String: [Int32]]
    let clipNumericChar: [UInt8: [Int32]]
    let clipNumericBigram: [UInt16: [Int32]]
    let clipHasDigits: [Int32]

    // Dialogue cue inverted index
    let cueExactWord: [String: [Int32]]
    let cuePrefix3: [String: [Int32]]
    let cueNumericChar: [UInt8: [Int32]]
    let cueNumericBigram: [UInt16: [Int32]]
    let cueHasDigits: [Int32]

    // Visual layout: [0 ..< videoVisualCount] = .video, [videoVisualCount ..< totalVisualCount] = .image
    let visualDim: Int
    let videoVisualCount: Int
    let totalVisualCount: Int
    let visualMatrix: VectorMatrixStorage
    let visualClipIdx: MappedScalarArray<Int32>
    let visualSegIdx: MappedScalarArray<Int32>
    let visualPartnerAudioRow: MappedScalarArray<Int32>

    // Audio layout: [0 ..< videoAudioCount] = .video with audio, [videoAudioCount ..< totalAudioCount] = .audio
    let audioDim: Int
    let videoAudioCount: Int
    let totalAudioCount: Int
    let audioMatrix: VectorMatrixStorage
    let audioClipIdx: MappedScalarArray<Int32>
    let audioSegIdx: MappedScalarArray<Int32>
    let audioHasVisualPartner: MappedScalarArray<UInt8>
    let hasUnpairedVideoAudio: Bool

    // Cue embeddings layout
    let cueDim: Int
    let cueVecCount: Int
    let cueMatrix: VectorMatrixStorage
    let cueVecFlatIdx: MappedScalarArray<Int32>

    public var videoVectorCount: Int { videoVisualCount + videoAudioCount }
    public var imageVectorCount: Int { totalVisualCount - videoVisualCount }
    public var soundVectorCount: Int { totalAudioCount }
    public var dialogueVectorCount: Int { totalAudioCount + cueVecCount }

    public func hasVectors(for mode: SearchMode) -> Bool {
        switch mode {
        case .video: return videoVisualCount > 0 || videoAudioCount > 0
        case .visual: return totalVisualCount > videoVisualCount
        case .sound: return totalAudioCount > 0
        case .dialogue: return totalAudioCount > 0 || cueVecCount > 0
        }
    }

    @inline(__always)
    private static func usesFloat16(dim: Int) -> Bool {
        dim >= 32 && (dim & 31) == 0
    }

    private func nameRanks() -> [Int32] {
        rankLock.withLock {
            if let cached = cachedNameRank { return cached }
            var order = Array(clipLexical.indices)
            order.sort { clipLexical[$0].name.localizedStandardCompare(clipLexical[$1].name) == .orderedAscending }
            var ranks = [Int32](repeating: 0, count: clipLexical.count)
            for (rank, clipIdx) in order.enumerated() {
                ranks[clipIdx] = Int32(rank)
            }
            cachedNameRank = ranks
            return ranks
        }
    }

    public init(clips: [FootageClip]) {
        self.clips = clips
        self.cachedSegOffsets = nil
        self.cachedSegStarts = nil
        self.cachedSegEnds = nil

        let lexBuild = Self.buildLexicalIndex(clips: clips)
        self.clipLexical = lexBuild.lexical
        self.sortedClipCues = lexBuild.sortedCues
        self.cues = lexBuild.cues
        self.hasTranscribedDialogueClips = lexBuild.hasTranscribed
        self.clipExactWord = lexBuild.clipExactWord
        self.clipPrefix3 = lexBuild.clipPrefix3
        self.clipNumericChar = lexBuild.clipNumericChar
        self.clipNumericBigram = lexBuild.clipNumericBigram
        self.clipHasDigits = lexBuild.clipHasDigits
        self.cueExactWord = lexBuild.cueExactWord
        self.cuePrefix3 = lexBuild.cuePrefix3
        self.cueNumericChar = lexBuild.cueNumericChar
        self.cueNumericBigram = lexBuild.cueNumericBigram
        self.cueHasDigits = lexBuild.cueHasDigits

        // Discover vector dimensions & counts
        var vDim = 0, aDim = 0, cDim = 0
        var vidVisCount = 0, imgVisCount = 0, vidAudCount = 0, audOnlyCount = 0, cueVecTotal = 0

        for clip in clips {
            switch clip.mediaType {
            case .video:
                for seg in clip.segments {
                    if let v = seg.visualEmbedding, !v.isEmpty {
                        if vDim == 0 { vDim = v.count }
                        if v.count == vDim { vidVisCount += 1 }
                    }
                    if let a = seg.audioEmbedding, !a.isEmpty {
                        if aDim == 0 { aDim = a.count }
                        if a.count == aDim { vidAudCount += 1 }
                    }
                }
            case .image:
                for seg in clip.segments {
                    if let v = seg.visualEmbedding, !v.isEmpty {
                        if vDim == 0 { vDim = v.count }
                        if v.count == vDim { imgVisCount += 1 }
                    }
                }
            case .audio:
                for seg in clip.segments {
                    if let a = seg.audioEmbedding, !a.isEmpty {
                        if aDim == 0 { aDim = a.count }
                        if a.count == aDim { audOnlyCount += 1 }
                    }
                }
            }
        }
        for cueItem in lexBuild.cues {
            if let emb = cueItem.cue.embedding, !emb.isEmpty {
                if cDim == 0 { cDim = emb.count }
                if emb.count == cDim { cueVecTotal += 1 }
            }
        }

        let visF16 = Self.usesFloat16(dim: vDim)
        let audF16 = Self.usesFloat16(dim: aDim)
        let cueF16 = Self.usesFloat16(dim: cDim)

        var visFlat16 = ContiguousArray<Float16>()
        var visFlat32 = ContiguousArray<Float>()
        if visF16 { visFlat16.reserveCapacity((vidVisCount + imgVisCount) * vDim) }
        else { visFlat32.reserveCapacity((vidVisCount + imgVisCount) * vDim) }
        var visClip: [Int32] = []; visClip.reserveCapacity(vidVisCount + imgVisCount)
        var visSeg: [Int32] = []; visSeg.reserveCapacity(vidVisCount + imgVisCount)
        var visPartner: [Int32] = []; visPartner.reserveCapacity(vidVisCount + imgVisCount)

        var audFlat16 = ContiguousArray<Float16>()
        var audFlat32 = ContiguousArray<Float>()
        if audF16 { audFlat16.reserveCapacity((vidAudCount + audOnlyCount) * aDim) }
        else { audFlat32.reserveCapacity((vidAudCount + audOnlyCount) * aDim) }
        var audClip: [Int32] = []; audClip.reserveCapacity(vidAudCount + audOnlyCount)
        var audSeg: [Int32] = []; audSeg.reserveCapacity(vidAudCount + audOnlyCount)
        var audHasVis: [UInt8] = []; audHasVis.reserveCapacity(vidAudCount + audOnlyCount)

        var actualVideoVis = 0
        var actualVideoAud = 0
        var scratchV = [Float](repeating: 0, count: vDim)
        var scratchA = [Float](repeating: 0, count: aDim)

        @inline(__always)
        func appendVis(_ src: [Float]) {
            if visF16 {
                let start = visFlat16.count
                visFlat16.append(contentsOf: repeatElement(Float16(0), count: vDim))
                visFlat16.withUnsafeMutableBufferPointer { dst in
                    src.withUnsafeBufferPointer { s in
                        for i in 0..<vDim { dst[start + i] = Float16(s[i]) }
                    }
                }
            } else {
                visFlat32.append(contentsOf: src)
            }
        }
        @inline(__always)
        func appendAud(_ src: [Float]) {
            if audF16 {
                let start = audFlat16.count
                audFlat16.append(contentsOf: repeatElement(Float16(0), count: aDim))
                audFlat16.withUnsafeMutableBufferPointer { dst in
                    src.withUnsafeBufferPointer { s in
                        for i in 0..<aDim { dst[start + i] = Float16(s[i]) }
                    }
                }
            } else {
                audFlat32.append(contentsOf: src)
            }
        }

        // Video segments first
        for (index, clip) in clips.enumerated() where clip.mediaType == .video {
            let idx32 = Int32(index)
            for (segIndex, seg) in clip.segments.enumerated() {
                var aRow: Int32 = -1
                if aDim > 0, let a = seg.audioEmbedding, a.count == aDim, Self.normalizeInto(a, dest: &scratchA) {
                    aRow = Int32(actualVideoAud)
                    appendAud(scratchA)
                    audClip.append(idx32)
                    audSeg.append(Int32(segIndex))
                    audHasVis.append(0)
                    actualVideoAud += 1
                }
                if vDim > 0, let v = seg.visualEmbedding, v.count == vDim, Self.normalizeInto(v, dest: &scratchV) {
                    appendVis(scratchV)
                    visClip.append(idx32)
                    visSeg.append(Int32(segIndex))
                    visPartner.append(aRow)
                    if aRow >= 0 { audHasVis[Int(aRow)] = 1 }
                    actualVideoVis += 1
                }
            }
        }
        // Image segments
        for (index, clip) in clips.enumerated() where clip.mediaType == .image {
            let idx32 = Int32(index)
            for (segIndex, seg) in clip.segments.enumerated() {
                if vDim > 0, let v = seg.visualEmbedding, v.count == vDim, Self.normalizeInto(v, dest: &scratchV) {
                    appendVis(scratchV)
                    visClip.append(idx32)
                    visSeg.append(Int32(segIndex))
                    visPartner.append(-1)
                }
            }
        }
        // Audio-only segments
        for (index, clip) in clips.enumerated() where clip.mediaType == .audio {
            let idx32 = Int32(index)
            for (segIndex, seg) in clip.segments.enumerated() {
                if aDim > 0, let a = seg.audioEmbedding, a.count == aDim, Self.normalizeInto(a, dest: &scratchA) {
                    appendAud(scratchA)
                    audClip.append(idx32)
                    audSeg.append(Int32(segIndex))
                    audHasVis.append(0)
                }
            }
        }

        // Cue embeddings
        var cueFlat16 = ContiguousArray<Float16>()
        var cueFlat32 = ContiguousArray<Float>()
        if cueF16 { cueFlat16.reserveCapacity(cueVecTotal * cDim) }
        else { cueFlat32.reserveCapacity(cueVecTotal * cDim) }
        var cueVecIdx: [Int32] = []; cueVecIdx.reserveCapacity(cueVecTotal)
        var scratchC = [Float](repeating: 0, count: cDim)
        if cDim > 0 {
            for (flatIndex, cueItem) in lexBuild.cues.enumerated() {
                if let emb = cueItem.cue.embedding, emb.count == cDim, Self.normalizeInto(emb, dest: &scratchC) {
                    if cueF16 {
                        let start = cueFlat16.count
                        cueFlat16.append(contentsOf: repeatElement(Float16(0), count: cDim))
                        cueFlat16.withUnsafeMutableBufferPointer { dst in
                            scratchC.withUnsafeBufferPointer { s in
                                for i in 0..<cDim { dst[start + i] = Float16(s[i]) }
                            }
                        }
                    } else {
                        cueFlat32.append(contentsOf: scratchC)
                    }
                    cueVecIdx.append(Int32(flatIndex))
                }
            }
        }

        self.visualDim = vDim
        self.videoVisualCount = actualVideoVis
        self.totalVisualCount = visClip.count
        self.visualMatrix = visF16 ? VectorMatrixStorage(f16: visFlat16) : VectorMatrixStorage(f32: visFlat32)
        self.visualClipIdx = MappedScalarArray(visClip)
        self.visualSegIdx = MappedScalarArray(visSeg)
        self.visualPartnerAudioRow = MappedScalarArray(visPartner)

        self.audioDim = aDim
        self.videoAudioCount = actualVideoAud
        self.totalAudioCount = audClip.count
        self.audioMatrix = audF16 ? VectorMatrixStorage(f16: audFlat16) : VectorMatrixStorage(f32: audFlat32)
        self.audioClipIdx = MappedScalarArray(audClip)
        self.audioSegIdx = MappedScalarArray(audSeg)
        self.audioHasVisualPartner = MappedScalarArray(audHasVis)
        var unpaired = false
        for i in 0..<actualVideoAud where audHasVis[i] == 0 { unpaired = true; break }
        self.hasUnpairedVideoAudio = unpaired

        self.cueDim = cDim
        self.cueVecCount = cueVecIdx.count
        self.cueMatrix = cueF16 ? VectorMatrixStorage(f16: cueFlat16) : VectorMatrixStorage(f32: cueFlat32)
        self.cueVecFlatIdx = MappedScalarArray(cueVecIdx)
    }

    private init(
        clips: [FootageClip],
        lexBuild: LexicalBuildResult,
        segOffsets: MappedScalarArray<Int32>?,
        segStarts: MappedScalarArray<Double>?,
        segEnds: MappedScalarArray<Double>?,
        visualDim: Int,
        videoVisualCount: Int,
        totalVisualCount: Int,
        visualMatrix: VectorMatrixStorage,
        visualClipIdx: MappedScalarArray<Int32>,
        visualSegIdx: MappedScalarArray<Int32>,
        visualPartnerAudioRow: MappedScalarArray<Int32>,
        audioDim: Int,
        videoAudioCount: Int,
        totalAudioCount: Int,
        audioMatrix: VectorMatrixStorage,
        audioClipIdx: MappedScalarArray<Int32>,
        audioSegIdx: MappedScalarArray<Int32>,
        audioHasVisualPartner: MappedScalarArray<UInt8>,
        cueDim: Int,
        cueVecCount: Int,
        cueMatrix: VectorMatrixStorage,
        cueVecFlatIdx: MappedScalarArray<Int32>
    ) {
        self.clips = clips
        self.clipLexical = lexBuild.lexical
        self.cachedSegOffsets = segOffsets
        self.cachedSegStarts = segStarts
        self.cachedSegEnds = segEnds
        self.sortedClipCues = lexBuild.sortedCues
        self.cues = lexBuild.cues
        self.hasTranscribedDialogueClips = lexBuild.hasTranscribed
        self.clipExactWord = lexBuild.clipExactWord
        self.clipPrefix3 = lexBuild.clipPrefix3
        self.clipNumericChar = lexBuild.clipNumericChar
        self.clipNumericBigram = lexBuild.clipNumericBigram
        self.clipHasDigits = lexBuild.clipHasDigits
        self.cueExactWord = lexBuild.cueExactWord
        self.cuePrefix3 = lexBuild.cuePrefix3
        self.cueNumericChar = lexBuild.cueNumericChar
        self.cueNumericBigram = lexBuild.cueNumericBigram
        self.cueHasDigits = lexBuild.cueHasDigits
        self.visualDim = visualDim
        self.videoVisualCount = videoVisualCount
        self.totalVisualCount = totalVisualCount
        self.visualMatrix = visualMatrix
        self.visualClipIdx = visualClipIdx
        self.visualSegIdx = visualSegIdx
        self.visualPartnerAudioRow = visualPartnerAudioRow
        self.audioDim = audioDim
        self.videoAudioCount = videoAudioCount
        self.totalAudioCount = totalAudioCount
        self.audioMatrix = audioMatrix
        self.audioClipIdx = audioClipIdx
        self.audioSegIdx = audioSegIdx
        self.audioHasVisualPartner = audioHasVisualPartner
        self.hasUnpairedVideoAudio = audioHasVisualPartner.withPointer { ptr in
            for i in 0..<videoAudioCount where ptr[i] == 0 { return true }
            return false
        }
        self.cueDim = cueDim
        self.cueVecCount = cueVecCount
        self.cueMatrix = cueMatrix
        self.cueVecFlatIdx = cueVecFlatIdx
    }

    // MARK: - Zero-Copy MMAP Vector Sidecar Cache (CFV3: FP16/FP32 + Canonical Clip Order + Zero-UUID Segment Spans)

    private static let cacheMagic: UInt32 = 0x43465633 // "CFV3"

    private static func isCanonicalOrder(_ a: FootageClip, _ b: FootageClip) -> Bool {
        if a.path != b.path {
            return a.path.utf8.lexicographicallyPrecedes(b.path.utf8)
        }
        return a.id.uuidString.utf8.lexicographicallyPrecedes(b.id.uuidString.utf8)
    }

    private static func clipOrderHash(_ clips: [FootageClip]) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for clip in clips {
            withUnsafeBytes(of: clip.id.uuid) { bytes in
                for b in bytes {
                    h ^= UInt64(b)
                    h &*= 1099511628211
                }
            }
        }
        return h
    }

    public func writeBinaryCache(to url: URL, generation: Int64) throws {
        // Canonicalize to SQLite's `ORDER BY path ASC, id ASC` (UTF-8 binary collation) so
        // loadManifest(metadataOnly: true) always matches indices even after unsorted scans.
        var alreadyCanonical = true
        if clips.count > 1 {
            for i in 1..<clips.count {
                if !Self.isCanonicalOrder(clips[i - 1], clips[i]) {
                    alreadyCanonical = false
                    break
                }
            }
        }

        let canonicalIndices: [Int]
        let oldToCanonical: [Int32]
        let orderHash: UInt64
        if alreadyCanonical {
            canonicalIndices = Array(0..<clips.count)
            oldToCanonical = []
            orderHash = Self.clipOrderHash(clips)
        } else {
            canonicalIndices = Array(0..<clips.count).sorted { Self.isCanonicalOrder(clips[$0], clips[$1]) }
            var map = [Int32](repeating: 0, count: clips.count)
            for (newIdx, oldIdx) in canonicalIndices.enumerated() {
                map[oldIdx] = Int32(newIdx)
            }
            oldToCanonical = map
            var h: UInt64 = 14695981039346656037
            for oldIdx in canonicalIndices {
                withUnsafeBytes(of: clips[oldIdx].id.uuid) { bytes in
                    for b in bytes {
                        h ^= UInt64(b)
                        h &*= 1099511628211
                    }
                }
            }
            orderHash = h
        }

        var segOffsets: [Int32] = []
        segOffsets.reserveCapacity(clips.count + 1)
        var totalSegs = 0
        for clip in clips { totalSegs += clip.segments.count }
        var segStarts: [Double] = []
        var segEnds: [Double] = []
        segStarts.reserveCapacity(totalSegs)
        segEnds.reserveCapacity(totalSegs)
        for oldIdx in canonicalIndices {
            let clip = clips[oldIdx]
            segOffsets.append(Int32(segStarts.count))
            for seg in clip.segments {
                segStarts.append(seg.start)
                segEnds.append(seg.end)
            }
        }
        segOffsets.append(Int32(segStarts.count))

        let vElemBytes = visualMatrix.isFloat16 ? 2 : 4
        let aElemBytes = audioMatrix.isFloat16 ? 2 : 4
        let cElemBytes = cueMatrix.isFloat16 ? 2 : 4

        var data = Data()
        data.reserveCapacity(256 + totalSegs * 16 + totalVisualCount * (visualDim * vElemBytes + 12) + totalAudioCount * (audioDim * aElemBytes + 9) + cueVecCount * (cueDim * cElemBytes + 4))

        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func align16() {
            let rem = data.count & 15
            if rem != 0 { data.append(contentsOf: repeatElement(UInt8(0), count: 16 - rem)) }
        }

        appendLE(Self.cacheMagic)
        appendLE(UInt32(3))
        appendLE(generation)
        appendLE(orderHash)
        appendLE(Int64(clips.count))
        appendLE(Int32(totalSegs))
        appendLE(Int32(visualDim))
        appendLE(Int32(videoVisualCount))
        appendLE(Int32(totalVisualCount))
        appendLE(Int32(visualMatrix.isFloat16 ? 1 : 0))
        appendLE(Int32(audioDim))
        appendLE(Int32(videoAudioCount))
        appendLE(Int32(totalAudioCount))
        appendLE(Int32(audioMatrix.isFloat16 ? 1 : 0))
        appendLE(Int32(cueDim))
        appendLE(Int32(cueVecCount))
        appendLE(Int32(cueMatrix.isFloat16 ? 1 : 0))
        appendLE(Int32(cues.count))

        align16()
        segOffsets.withUnsafeBytes { data.append(contentsOf: $0) }
        align16()
        segStarts.withUnsafeBytes { data.append(contentsOf: $0) }
        align16()
        segEnds.withUnsafeBytes { data.append(contentsOf: $0) }

        align16()
        if alreadyCanonical {
            visualClipIdx.copyBytes(into: &data)
        } else {
            var remapped = [Int32](repeating: 0, count: totalVisualCount)
            visualClipIdx.withPointer { ptr in
                for i in 0..<totalVisualCount { remapped[i] = oldToCanonical[Int(ptr[i])] }
            }
            remapped.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        align16()
        visualSegIdx.copyBytes(into: &data)
        align16()
        visualPartnerAudioRow.copyBytes(into: &data)
        align16()
        visualMatrix.copyBytes(into: &data)

        align16()
        if alreadyCanonical {
            audioClipIdx.copyBytes(into: &data)
        } else {
            var remapped = [Int32](repeating: 0, count: totalAudioCount)
            audioClipIdx.withPointer { ptr in
                for i in 0..<totalAudioCount { remapped[i] = oldToCanonical[Int(ptr[i])] }
            }
            remapped.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        align16()
        audioSegIdx.copyBytes(into: &data)
        align16()
        audioHasVisualPartner.copyBytes(into: &data)
        align16()
        audioMatrix.copyBytes(into: &data)

        align16()
        if alreadyCanonical || cueVecCount == 0 {
            cueVecFlatIdx.copyBytes(into: &data)
        } else {
            var newCueBase = [Int32](repeating: 0, count: clips.count)
            var running: Int32 = 0
            for oldIdx in canonicalIndices {
                newCueBase[oldIdx] = running
                running += Int32(sortedClipCues[oldIdx].count)
            }
            var remapped = [Int32](repeating: 0, count: cueVecCount)
            cueVecFlatIdx.withPointer { ptr in
                for i in 0..<cueVecCount {
                    let cueInfo = cues[Int(ptr[i])]
                    remapped[i] = newCueBase[Int(cueInfo.clipIdx)] + cueInfo.localIdx
                }
            }
            remapped.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        align16()
        cueMatrix.copyBytes(into: &data)

        try data.write(to: url, options: .atomic)
    }

    /// Zero-copy mmap load: maps all vectors, row tables, and segment spans directly from virtual memory
    /// without allocating 10,000+ VideoSegment structs or UUIDs.
    public static func loadBinaryCache(from url: URL, expectedGeneration: Int64, metadataClips: [FootageClip]) -> SearchIndex? {
        guard let mapped = try? Data(contentsOf: url, options: [.mappedIfSafe]), mapped.count >= 88 else {
            return nil
        }
        var cursor = 0
        func readInt<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= mapped.count else { return nil }
            var value: T = 0
            _ = withUnsafeMutableBytes(of: &value) { dst in
                mapped.copyBytes(to: dst, from: cursor..<(cursor + size))
            }
            cursor += size
            return T(littleEndian: value)
        }
        func align16() {
            let rem = cursor & 15
            if rem != 0 { cursor += 16 - rem }
        }
        func mapArray<T>(_ type: T.Type, count: Int) -> MappedScalarArray<T>? {
            align16()
            guard count >= 0 else { return nil }
            let bytes = count * MemoryLayout<T>.size
            guard cursor + bytes <= mapped.count else { return nil }
            let out = MappedScalarArray<T>(mappedData: mapped, byteOffset: cursor, count: count)
            cursor += bytes
            return out
        }

        guard readInt(UInt32.self) == cacheMagic,
              readInt(UInt32.self) == 3,
              readInt(Int64.self) == expectedGeneration,
              let savedOrderHash = readInt(UInt64.self), savedOrderHash == Self.clipOrderHash(metadataClips),
              let clipCount = readInt(Int64.self), Int(clipCount) == metadataClips.count,
              let totalSegs = readInt(Int32.self).map(Int.init),
              let vDim = readInt(Int32.self).map(Int.init),
              let vidVis = readInt(Int32.self).map(Int.init),
              let totVis = readInt(Int32.self).map(Int.init),
              let vIsF16 = readInt(Int32.self),
              let aDim = readInt(Int32.self).map(Int.init),
              let vidAud = readInt(Int32.self).map(Int.init),
              let totAud = readInt(Int32.self).map(Int.init),
              let aIsF16 = readInt(Int32.self),
              let cDim = readInt(Int32.self).map(Int.init),
              let cVecCount = readInt(Int32.self).map(Int.init),
              let cIsF16 = readInt(Int32.self),
              let expectedCuesCount = readInt(Int32.self).map(Int.init) else {
            return nil
        }

        if expectedCuesCount > 0 {
            let existingCues = metadataClips.reduce(0) { $0 + $1.transcripts.count }
            if existingCues != expectedCuesCount { return nil }
        }

        guard let segOffsets = mapArray(Int32.self, count: metadataClips.count + 1),
              let segStarts = mapArray(Double.self, count: totalSegs),
              let segEnds = mapArray(Double.self, count: totalSegs),
              let vClip = mapArray(Int32.self, count: totVis),
              let vSeg = mapArray(Int32.self, count: totVis),
              let vPartner = mapArray(Int32.self, count: totVis) else { return nil }

        align16()
        let vFloats = totVis * vDim
        let vBytes = vFloats * (vIsF16 != 0 ? 2 : 4)
        guard cursor + vBytes <= mapped.count else { return nil }
        let vStorage = VectorMatrixStorage(mappedData: mapped, byteOffset: cursor, elementCount: vFloats, isFloat16: vIsF16 != 0)
        cursor += vBytes

        guard let aClip = mapArray(Int32.self, count: totAud),
              let aSeg = mapArray(Int32.self, count: totAud),
              let aHasVis = mapArray(UInt8.self, count: totAud) else { return nil }

        align16()
        let aFloats = totAud * aDim
        let aBytes = aFloats * (aIsF16 != 0 ? 2 : 4)
        guard cursor + aBytes <= mapped.count else { return nil }
        let aStorage = VectorMatrixStorage(mappedData: mapped, byteOffset: cursor, elementCount: aFloats, isFloat16: aIsF16 != 0)
        cursor += aBytes

        guard let cVecIdx = mapArray(Int32.self, count: cVecCount) else { return nil }
        align16()
        let cFloats = cVecCount * cDim
        let cBytes = cFloats * (cIsF16 != 0 ? 2 : 4)
        guard cursor + cBytes <= mapped.count else { return nil }
        let cStorage = VectorMatrixStorage(mappedData: mapped, byteOffset: cursor, elementCount: cFloats, isFloat16: cIsF16 != 0)

        let lexBuild = buildLexicalIndex(clips: metadataClips)
        return SearchIndex(
            clips: metadataClips,
            lexBuild: lexBuild,
            segOffsets: segOffsets,
            segStarts: segStarts,
            segEnds: segEnds,
            visualDim: vDim,
            videoVisualCount: vidVis,
            totalVisualCount: totVis,
            visualMatrix: vStorage,
            visualClipIdx: vClip,
            visualSegIdx: vSeg,
            visualPartnerAudioRow: vPartner,
            audioDim: aDim,
            videoAudioCount: vidAud,
            totalAudioCount: totAud,
            audioMatrix: aStorage,
            audioClipIdx: aClip,
            audioSegIdx: aSeg,
            audioHasVisualPartner: aHasVis,
            cueDim: cDim,
            cueVecCount: cVecCount,
            cueMatrix: cStorage,
            cueVecFlatIdx: cVecIdx
        )
    }

    private func resolveSegment(clipIdx: Int, segIdx: Int) -> VideoSegment? {
        guard segIdx >= 0 else { return nil }
        let clip = clips[clipIdx]
        if segIdx < clip.segments.count {
            return clip.segments[segIdx]
        }
        if let offsets = cachedSegOffsets, let starts = cachedSegStarts, let ends = cachedSegEnds {
            return offsets.withPointer { offPtr in
                let base = Int(offPtr[clipIdx])
                let next = Int(offPtr[clipIdx + 1])
                guard base + segIdx < next else { return nil }
                let s = starts.withPointer { $0[base + segIdx] }
                let e = ends.withPointer { $0[base + segIdx] }
                return VideoSegment(start: s, end: e)
            }
        }
        return nil
    }

    // MARK: - Search Entrypoint

    public func search(
        query: String,
        mode: SearchMode = .video,
        folderID: UUID? = nil,
        embedding: [Float]? = nil,
        textEmbedding: [Float]? = nil,
        limit: Int = 40
    ) -> [SearchResult] {
        guard limit > 0 else { return [] }
        let normQuery = SearchEngine.normalized(query)
        let tokens = Self.splitASCIIWords(normQuery)
        let phrase = normQuery
        let paddedPhrase = tokens.count > 1 ? (" " + phrase + " ") : ""

        let queryVector = embedding.flatMap { VectorMath.normalized($0) }
        let textQueryVector = textEmbedding.flatMap { VectorMath.normalized($0) }
        let effectiveVector = mode == .dialogue ? (textQueryVector ?? queryVector) : queryVector

        if mode == .dialogue {
            return searchDialogue(
                tokens: tokens,
                phrase: phrase,
                paddedPhrase: paddedPhrase,
                folderID: folderID,
                audioQuery: effectiveVector,
                textQuery: textQueryVector,
                limit: limit
            )
        }

        if tokens.isEmpty {
            let ranks = nameRanks()
            var matching: [Int] = []
            matching.reserveCapacity(clips.count)
            for i in clipLexical.indices where matchesModeAndFolder(clipLexical[i], mode: mode, folderID: folderID) {
                matching.append(i)
            }
            matching.sort { ranks[$0] < ranks[$1] }
            return matching.prefix(limit).map { SearchResult(clip: clips[$0]) }
        }

        // 1. Inverted-index lexical filename scoring (O(|smallest posting|))
        let filenameScores = scoreClipFilenames(
            tokens: tokens,
            phrase: phrase,
            paddedPhrase: paddedPhrase,
            mode: mode,
            folderID: folderID,
            exactWeight: 1.25,
            phraseWeight: 0.65,
            allTokensWeight: 0.35
        )

        // Fast path: lexical-only search (no query embedding)
        guard let activeVector = effectiveVector else {
            guard !filenameScores.isEmpty else { return [] }
            let top = topKClipResults(scores: filenameScores, bestSegs: nil, limit: limit)
            return top.map { SearchResult(clip: clips[Int($0.clipIdx)], score: $0.score) }
        }

        // 2. Contiguous ARM64 SIMD8<Float16> / FP32 GEMV vector scoring
        let clipCount = clips.count
        var bestScore = [Float](repeating: -Float.infinity, count: clipCount)
        var bestSeg = [Int32](repeating: -1, count: clipCount)
        var touchedClips: [Int32] = []
        touchedClips.reserveCapacity(min(clipCount, 256))

        let floor = SearchEngine.semanticFloor

        switch mode {
        case .video:
            let hasVis = videoVisualCount > 0 && activeVector.count == visualDim
            let hasAud = videoAudioCount > 0 && activeVector.count == audioDim

            if hasVis && hasAud {
                if visualMatrix.isFloat16 && audioMatrix.isFloat16 && visualDim == audioDim && (visualDim & 31) == 0 && videoVisualCount >= 256 && !hasUnpairedVideoAudio {
                    // Single-pass fused FP16 NEON SIMD kernel across 16 work-stealing blocks:
                    // computes visual dot + paired audio dot + dual-signal boost in one barrier with zero extra audio pass.
                    var fusedScores = [Float](repeating: -Float.infinity, count: videoVisualCount)
                    var qF16 = [Float16](repeating: 0, count: visualDim)
                    for i in 0..<visualDim { qF16[i] = Float16(activeVector[i]) }
                    let chunks = visualDim >> 3
                    let blocks = videoVisualCount >= 2048 ? 16 : 8
                    let rowsPerBlock = (videoVisualCount + blocks - 1) / blocks

                    visualMatrix.withF16Pointer { vBase in
                        audioMatrix.withF16Pointer { aBase in
                            visualPartnerAudioRow.withPointer { partnerPtr in
                                qF16.withUnsafeBytes { qRaw in
                                    fusedScores.withUnsafeMutableBufferPointer { outBuf in
                                        let vBox = SendableF16Ptr(ptr: UnsafeRawPointer(vBase).assumingMemoryBound(to: SIMD8<Float16>.self))
                                        let aBox = SendableF16Ptr(ptr: UnsafeRawPointer(aBase).assumingMemoryBound(to: SIMD8<Float16>.self))
                                        let qBox = SendableF16Ptr(ptr: qRaw.bindMemory(to: SIMD8<Float16>.self).baseAddress!)
                                        let oBox = SendableMutFloatPtr(ptr: outBuf.baseAddress!)
                                        let pBox = SendableInt32Ptr(ptr: partnerPtr)
                                        let vCount = videoVisualCount

                                        DispatchQueue.concurrentPerform(iterations: blocks) { b in
                                            let r0 = b * rowsPerBlock
                                            let r1 = min(vCount, r0 + rowsPerBlock)
                                            guard r0 < r1 else { return }
                                            let vp = vBox.ptr
                                            let ap = aBox.ptr
                                            let qp = qBox.ptr
                                            let op = oBox.ptr
                                            let pp = pBox.ptr
                                            for r in r0..<r1 {
                                                let vRow = vp + r * chunks
                                                var va0 = SIMD8<Float16>.zero, va1 = SIMD8<Float16>.zero
                                                var va2 = SIMD8<Float16>.zero, va3 = SIMD8<Float16>.zero
                                                let partner = Int(pp[r])
                                                if partner >= 0 {
                                                    let aRow = ap + partner * chunks
                                                    var aa0 = SIMD8<Float16>.zero, aa1 = SIMD8<Float16>.zero
                                                    var aa2 = SIMD8<Float16>.zero, aa3 = SIMD8<Float16>.zero
                                                    var c = 0
                                                    while c < chunks {
                                                        let q0 = qp[c], q1 = qp[c + 1], q2 = qp[c + 2], q3 = qp[c + 3]
                                                        va0.addProduct(vRow[c], q0); aa0.addProduct(aRow[c], q0)
                                                        va1.addProduct(vRow[c + 1], q1); aa1.addProduct(aRow[c + 1], q1)
                                                        va2.addProduct(vRow[c + 2], q2); aa2.addProduct(aRow[c + 2], q2)
                                                        va3.addProduct(vRow[c + 3], q3); aa3.addProduct(aRow[c + 3], q3)
                                                        c += 4
                                                    }
                                                    let vScore = Float(((va0 + va1) + (va2 + va3)).sum())
                                                    let aScore = Float(((aa0 + aa1) + (aa2 + aa3)).sum())
                                                    let primary = max(vScore, aScore)
                                                    let secondary = min(vScore, aScore)
                                                    op[r] = secondary > 0.3 ? (primary + (secondary - 0.3) * 0.25) : primary
                                                } else {
                                                    var c = 0
                                                    while c < chunks {
                                                        va0.addProduct(vRow[c], qp[c])
                                                        va1.addProduct(vRow[c + 1], qp[c + 1])
                                                        va2.addProduct(vRow[c + 2], qp[c + 2])
                                                        va3.addProduct(vRow[c + 3], qp[c + 3])
                                                        c += 4
                                                    }
                                                    op[r] = Float(((va0 + va1) + (va2 + va3)).sum())
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    visualClipIdx.withPointer { vClipPtr in
                        visualSegIdx.withPointer { vSegPtr in
                            for row in 0..<videoVisualCount {
                                let score = fusedScores[row]
                                guard score >= floor else { continue }
                                let cIdx = Int(vClipPtr[row])
                                if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                                if bestScore[cIdx] == -Float.infinity {
                                    touchedClips.append(Int32(cIdx))
                                    bestScore[cIdx] = score
                                    bestSeg[cIdx] = vSegPtr[row]
                                } else if score > bestScore[cIdx] {
                                    bestScore[cIdx] = score
                                    bestSeg[cIdx] = vSegPtr[row]
                                }
                            }
                        }
                    }
                } else {
                    var visScores = [Float](repeating: 0, count: videoVisualCount)
                    var audScores = [Float](repeating: 0, count: videoAudioCount)
                    Self.gemv(storage: visualMatrix, rowStart: 0, rows: videoVisualCount, cols: visualDim, query: activeVector, out: &visScores)
                    Self.gemv(storage: audioMatrix, rowStart: 0, rows: videoAudioCount, cols: audioDim, query: activeVector, out: &audScores)

                    visualClipIdx.withPointer { vClipPtr in
                        visualSegIdx.withPointer { vSegPtr in
                            visualPartnerAudioRow.withPointer { partnerPtr in
                                for row in 0..<videoVisualCount {
                                    let cIdx = Int(vClipPtr[row])
                                    if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                                    let vScore = visScores[row]
                                    let partner = Int(partnerPtr[row])
                                    let score: Float
                                    if partner >= 0 {
                                        let aScore = audScores[partner]
                                        let primary = max(vScore, aScore)
                                        let secondary = min(vScore, aScore)
                                        score = secondary > 0.3 ? (primary + (secondary - 0.3) * 0.25) : primary
                                    } else {
                                        score = vScore
                                    }
                                    guard score >= floor else { continue }
                                    if bestScore[cIdx] == -Float.infinity {
                                        touchedClips.append(Int32(cIdx))
                                        bestScore[cIdx] = score
                                        bestSeg[cIdx] = vSegPtr[row]
                                    } else if score > bestScore[cIdx] {
                                        bestScore[cIdx] = score
                                        bestSeg[cIdx] = vSegPtr[row]
                                    }
                                }
                            }
                        }
                    }
                    if hasUnpairedVideoAudio {
                        audioHasVisualPartner.withPointer { hasVisPtr in
                            audioClipIdx.withPointer { aClipPtr in
                                audioSegIdx.withPointer { aSegPtr in
                                    for row in 0..<videoAudioCount where hasVisPtr[row] == 0 {
                                        let score = audScores[row]
                                        guard score >= floor else { continue }
                                        let cIdx = Int(aClipPtr[row])
                                        if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                                        if bestScore[cIdx] == -Float.infinity {
                                            touchedClips.append(Int32(cIdx))
                                            bestScore[cIdx] = score
                                            bestSeg[cIdx] = aSegPtr[row]
                                        } else if score > bestScore[cIdx] {
                                            bestScore[cIdx] = score
                                            bestSeg[cIdx] = aSegPtr[row]
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else if hasVis {
                var visScores = [Float](repeating: 0, count: videoVisualCount)
                Self.gemv(storage: visualMatrix, rowStart: 0, rows: videoVisualCount, cols: visualDim, query: activeVector, out: &visScores)
                visualClipIdx.withPointer { vClipPtr in
                    visualSegIdx.withPointer { vSegPtr in
                        for row in 0..<videoVisualCount {
                            let score = visScores[row]
                            guard score >= floor else { continue }
                            let cIdx = Int(vClipPtr[row])
                            if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                            if bestScore[cIdx] == -Float.infinity {
                                touchedClips.append(Int32(cIdx))
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = vSegPtr[row]
                            } else if score > bestScore[cIdx] {
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = vSegPtr[row]
                            }
                        }
                    }
                }
            } else if hasAud {
                var audScores = [Float](repeating: 0, count: videoAudioCount)
                Self.gemv(storage: audioMatrix, rowStart: 0, rows: videoAudioCount, cols: audioDim, query: activeVector, out: &audScores)
                audioClipIdx.withPointer { aClipPtr in
                    audioSegIdx.withPointer { aSegPtr in
                        for row in 0..<videoAudioCount {
                            let score = audScores[row]
                            guard score >= floor else { continue }
                            let cIdx = Int(aClipPtr[row])
                            if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                            if bestScore[cIdx] == -Float.infinity {
                                touchedClips.append(Int32(cIdx))
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = aSegPtr[row]
                            } else if score > bestScore[cIdx] {
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = aSegPtr[row]
                            }
                        }
                    }
                }
            }

        case .visual:
            let imgCount = totalVisualCount - videoVisualCount
            if imgCount > 0 && activeVector.count == visualDim {
                var scores = [Float](repeating: 0, count: imgCount)
                Self.gemv(storage: visualMatrix, rowStart: videoVisualCount, rows: imgCount, cols: visualDim, query: activeVector, out: &scores)
                visualClipIdx.withPointer { vClipPtr in
                    visualSegIdx.withPointer { vSegPtr in
                        for localRow in 0..<imgCount {
                            let score = scores[localRow]
                            guard score >= floor else { continue }
                            let row = videoVisualCount + localRow
                            let cIdx = Int(vClipPtr[row])
                            if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                            if bestScore[cIdx] == -Float.infinity {
                                touchedClips.append(Int32(cIdx))
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = vSegPtr[row]
                            } else if score > bestScore[cIdx] {
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = vSegPtr[row]
                            }
                        }
                    }
                }
            }

        case .sound:
            if totalAudioCount > 0 && activeVector.count == audioDim {
                var scores = [Float](repeating: 0, count: totalAudioCount)
                Self.gemv(storage: audioMatrix, rowStart: 0, rows: totalAudioCount, cols: audioDim, query: activeVector, out: &scores)
                audioClipIdx.withPointer { aClipPtr in
                    audioSegIdx.withPointer { aSegPtr in
                        for row in 0..<totalAudioCount {
                            let score = scores[row]
                            guard score >= floor else { continue }
                            let cIdx = Int(aClipPtr[row])
                            if let folderID, clipLexical[cIdx].folderID != folderID { continue }
                            if !clipLexical[cIdx].hasAudio && clipLexical[cIdx].mediaType == .video { continue }
                            if bestScore[cIdx] == -Float.infinity {
                                touchedClips.append(Int32(cIdx))
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = aSegPtr[row]
                            } else if score > bestScore[cIdx] {
                                bestScore[cIdx] = score
                                bestSeg[cIdx] = aSegPtr[row]
                            }
                        }
                    }
                }
            }

        case .dialogue:
            break
        }

        // 3. Fuse filename boost with semantic scores
        for (cIdx32, fScore) in filenameScores {
            let cIdx = Int(cIdx32)
            if bestScore[cIdx] == -Float.infinity {
                touchedClips.append(cIdx32)
                bestScore[cIdx] = fScore
                bestSeg[cIdx] = -1
            } else {
                bestScore[cIdx] += fScore
            }
        }

        guard !touchedClips.isEmpty else { return [] }

        // 4. Top-K min-heap selection with O(1) integer tie-breaking (zero ICU collation inside heap)
        let ranks = nameRanks()
        var heap: [ScoredClip] = []
        heap.reserveCapacity(limit + 1)

        for cIdx32 in touchedClips {
            let cIdx = Int(cIdx32)
            let cand = ScoredClip(clipIdx: cIdx32, segIdx: bestSeg[cIdx], score: bestScore[cIdx], nameRank: ranks[cIdx])
            if heap.count < limit {
                Self.heapPush(&heap, cand)
            } else if Self.isBetterClip(cand, than: heap[0]) {
                heap[0] = cand
                Self.heapSiftDown(&heap, 0)
            }
        }

        heap.sort { Self.isBetterClip($0, than: $1) }
        return heap.map { item in
            let clipIdx = Int(item.clipIdx)
            let seg = resolveSegment(clipIdx: clipIdx, segIdx: Int(item.segIdx))
            return SearchResult(clip: clips[clipIdx], segment: seg, score: item.score)
        }
    }

    // MARK: - Dialogue Mode Search

    private func searchDialogue(
        tokens: [String],
        phrase: String,
        paddedPhrase: String,
        folderID: UUID?,
        audioQuery: [Float]?,
        textQuery: [Float]?,
        limit: Int
    ) -> [SearchResult] {
        let hasTranscribedInScope: Bool
        if !hasTranscribedDialogueClips {
            hasTranscribedInScope = false
        } else if let folderID {
            hasTranscribedInScope = clipLexical.contains { $0.isTranscribed && $0.folderID == folderID }
        } else {
            hasTranscribedInScope = true
        }

        if hasTranscribedInScope {
            guard !tokens.isEmpty else { return [] }

            var cueCandidateFlags = [UInt8](repeating: 0, count: cues.count)
            var candidateCueIDs: [Int32] = []

            for token in tokens {
                guard let postings = lookupTokenPostings(
                    token: token,
                    exact: cueExactWord,
                    prefix3: cuePrefix3,
                    numChar: cueNumericChar,
                    numBigram: cueNumericBigram,
                    hasDigits: cueHasDigits
                ) else { continue }
                for cueID in postings {
                    let i = Int(cueID)
                    if cueCandidateFlags[i] == 0 {
                        cueCandidateFlags[i] = 1
                        candidateCueIDs.append(cueID)
                    }
                }
            }

            var cueSimMap: [Int32: Float] = [:]
            if let textQuery, cueVecCount > 0, textQuery.count == cueDim {
                var cueSimScores = [Float](repeating: 0, count: cueVecCount)
                Self.gemv(storage: cueMatrix, rowStart: 0, rows: cueVecCount, cols: cueDim, query: textQuery, out: &cueSimScores)
                cueSimMap.reserveCapacity(min(cueVecCount, 256))
                cueVecFlatIdx.withPointer { cFlatPtr in
                    for row in 0..<cueVecCount {
                        let flatID = cFlatPtr[row]
                        let sim = cueSimScores[row]
                        if sim >= SearchEngine.dialogueSemanticFloor {
                            cueSimMap[flatID] = sim
                            let i = Int(flatID)
                            if cueCandidateFlags[i] == 0 {
                                cueCandidateFlags[i] = 1
                                candidateCueIDs.append(flatID)
                            }
                        } else if cueCandidateFlags[Int(flatID)] != 0 && sim > 0 {
                            cueSimMap[flatID] = sim
                        }
                    }
                }
            }

            var clipFilenameBoostCache: [Int32: Float] = [:]
            var matchedClipFlags = [UInt8](repeating: 0, count: clips.count)

            struct ScoredDialogue {
                let score: Float
                let sortStart: Double
                let clipIdx: Int32
                let segIdx: Int32
                let cueFlatIdx: Int32
            }
            var scored: [ScoredDialogue] = []
            scored.reserveCapacity(candidateCueIDs.count + 16)

            for flatID in candidateCueIDs {
                let cueInfo = cues[Int(flatID)]
                let cIdx = Int(cueInfo.clipIdx)
                let lex = clipLexical[cIdx]
                if let folderID, lex.folderID != folderID { continue }

                let matched = tokens.reduce(0) { count, token in
                    count + (Self.tokenMatchesFast(words: cueInfo.words, rawText: cueInfo.normText, token: token) ? 1 : 0)
                }
                let fraction = Float(matched) / Float(tokens.count)
                let isPhrase = Self.containsExactPhraseFast(padded: cueInfo.normTextPadded, raw: cueInfo.normText, phrase: phrase, paddedPhrase: paddedPhrase, multiWord: tokens.count > 1)
                let lexical: Float = isPhrase ? 1.0 : matched == tokens.count ? 0.8 : fraction >= 0.5 ? 0.5 * fraction : 0

                let similarity = cueSimMap[flatID]
                let semantic = similarity.map { $0 >= SearchEngine.dialogueSemanticFloor } ?? false
                guard lexical > 0 || semantic else { continue }

                let filenameBoost: Float
                if let cached = clipFilenameBoostCache[cueInfo.clipIdx] {
                    filenameBoost = cached
                } else {
                    let b = Self.singleClipFilenameScore(lex: lex, tokens: tokens, phrase: phrase, paddedPhrase: paddedPhrase, exactWeight: 0.70, phraseWeight: 0.50, allTokensWeight: 0.35)
                    clipFilenameBoostCache[cueInfo.clipIdx] = b
                    filenameBoost = b
                }

                matchedClipFlags[cIdx] = 1
                scored.append(ScoredDialogue(
                    score: lexical + max(0, similarity ?? 0) + filenameBoost,
                    sortStart: cueInfo.start,
                    clipIdx: cueInfo.clipIdx,
                    segIdx: -1,
                    cueFlatIdx: flatID
                ))
            }

            let fallbackFilenameScores = scoreClipFilenames(
                tokens: tokens,
                phrase: phrase,
                paddedPhrase: paddedPhrase,
                mode: .dialogue,
                folderID: folderID,
                exactWeight: 1.25,
                phraseWeight: 0.85,
                allTokensWeight: 0.70
            )
            var filenameMatchedFallback = [UInt8](repeating: 0, count: clips.count)
            for (cIdx32, fScore) in fallbackFilenameScores {
                let cIdx = Int(cIdx32)
                guard matchedClipFlags[cIdx] == 0 else { continue }
                filenameMatchedFallback[cIdx] = 1
                scored.append(ScoredDialogue(score: fScore, sortStart: 0, clipIdx: cIdx32, segIdx: -1, cueFlatIdx: -1))
            }

            if let audioQuery, totalAudioCount > 0, audioQuery.count == audioDim {
                var aScores = [Float](repeating: 0, count: totalAudioCount)
                Self.gemv(storage: audioMatrix, rowStart: 0, rows: totalAudioCount, cols: audioDim, query: audioQuery, out: &aScores)

                var bestAudioScore = [Float](repeating: 0, count: clips.count)
                var bestAudioSeg = [Int32](repeating: -1, count: clips.count)
                var audioMatchedClips: [Int32] = []

                audioClipIdx.withPointer { aClipPtr in
                    audioSegIdx.withPointer { aSegPtr in
                        for row in 0..<totalAudioCount {
                            let s = aScores[row]
                            guard s >= SearchEngine.dialogueSemanticFloor else { continue }
                            let cIdx = Int(aClipPtr[row])
                            guard matchedClipFlags[cIdx] == 0 && filenameMatchedFallback[cIdx] == 0 else { continue }
                            let lex = clipLexical[cIdx]
                            if !lex.hasAudio { continue }
                            if let folderID, lex.folderID != folderID { continue }
                            if s > bestAudioScore[cIdx] {
                                if bestAudioSeg[cIdx] == -1 { audioMatchedClips.append(Int32(cIdx)) }
                                bestAudioScore[cIdx] = s
                                bestAudioSeg[cIdx] = aSegPtr[row]
                            }
                        }
                    }
                }
                for cIdx32 in audioMatchedClips {
                    let cIdx = Int(cIdx32)
                    scored.append(ScoredDialogue(score: bestAudioScore[cIdx], sortStart: 0, clipIdx: cIdx32, segIdx: bestAudioSeg[cIdx], cueFlatIdx: -1))
                }
            }

            scored.sort { a, b in
                if a.score == b.score { return a.sortStart < b.sortStart }
                return a.score > b.score
            }

            return scored.prefix(limit).map { item in
                let clipIdx = Int(item.clipIdx)
                let clip = clips[clipIdx]
                if item.cueFlatIdx >= 0 {
                    let cueInfo = cues[Int(item.cueFlatIdx)]
                    let sorted = sortedClipCues[clipIdx]
                    let local = Int(cueInfo.localIdx)
                    var context: [TranscriptCue] = []
                    context.reserveCapacity(3)
                    if local > 0 { context.append(sorted[local - 1]) }
                    context.append(cueInfo.cue)
                    if local + 1 < sorted.count { context.append(sorted[local + 1]) }
                    return SearchResult(
                        clip: clip,
                        segment: VideoSegment(start: cueInfo.cue.start, end: cueInfo.cue.end),
                        score: item.score,
                        matchedCue: cueInfo.cue,
                        contextCues: context
                    )
                } else if item.segIdx >= 0 {
                    return SearchResult(clip: clip, segment: resolveSegment(clipIdx: clipIdx, segIdx: Int(item.segIdx)), score: item.score)
                } else {
                    return SearchResult(clip: clip, score: item.score)
                }
            }
        }

        if clips.isEmpty {
            let samples = SampleDialogue.sampleResults
            guard !tokens.isEmpty else { return Array(samples.prefix(limit)) }
            return samples.filter { item in
                let cueNorm = SearchEngine.normalized(item.matchedCue?.text ?? "")
                let cueWords = Self.splitASCIIWords(cueNorm)
                return tokens.contains { Self.tokenMatchesFast(words: cueWords, rawText: cueNorm, token: $0) }
            }
        }

        if tokens.isEmpty {
            let ranks = nameRanks()
            var matching: [Int] = []
            for i in clipLexical.indices where matchesModeAndFolder(clipLexical[i], mode: .dialogue, folderID: folderID) {
                matching.append(i)
            }
            matching.sort { ranks[$0] < ranks[$1] }
            return matching.prefix(limit).map { SearchResult(clip: clips[$0]) }
        }

        let filenameScores = scoreClipFilenames(
            tokens: tokens,
            phrase: phrase,
            paddedPhrase: paddedPhrase,
            mode: .dialogue,
            folderID: folderID,
            exactWeight: 1.25,
            phraseWeight: 0.65,
            allTokensWeight: 0.35
        )
        guard let audioQuery, totalAudioCount > 0, audioQuery.count == audioDim else {
            let top = topKClipResults(scores: filenameScores, bestSegs: nil, limit: limit)
            return top.map { SearchResult(clip: clips[Int($0.clipIdx)], score: $0.score) }
        }

        var scores = [Float](repeating: 0, count: totalAudioCount)
        Self.gemv(storage: audioMatrix, rowStart: 0, rows: totalAudioCount, cols: audioDim, query: audioQuery, out: &scores)

        var bestScore = [Float](repeating: -Float.infinity, count: clips.count)
        var bestSeg = [Int32](repeating: -1, count: clips.count)
        var touched: [Int32] = []

        audioClipIdx.withPointer { aClipPtr in
            audioSegIdx.withPointer { aSegPtr in
                for row in 0..<totalAudioCount {
                    let s = scores[row]
                    guard s >= SearchEngine.dialogueSemanticFloor else { continue }
                    let cIdx = Int(aClipPtr[row])
                    let lex = clipLexical[cIdx]
                    if !lex.hasAudio { continue }
                    if let folderID, lex.folderID != folderID { continue }
                    if bestScore[cIdx] == -Float.infinity {
                        touched.append(Int32(cIdx))
                        bestScore[cIdx] = s
                        bestSeg[cIdx] = aSegPtr[row]
                    } else if s > bestScore[cIdx] {
                        bestScore[cIdx] = s
                        bestSeg[cIdx] = aSegPtr[row]
                    }
                }
            }
        }
        for (cIdx32, fScore) in filenameScores {
            let cIdx = Int(cIdx32)
            if bestScore[cIdx] == -Float.infinity {
                touched.append(cIdx32)
                bestScore[cIdx] = fScore
                bestSeg[cIdx] = -1
            } else {
                bestScore[cIdx] += fScore
            }
        }

        let ranks = nameRanks()
        var heap: [ScoredClip] = []
        heap.reserveCapacity(limit + 1)
        for cIdx32 in touched {
            let cIdx = Int(cIdx32)
            let cand = ScoredClip(clipIdx: cIdx32, segIdx: bestSeg[cIdx], score: bestScore[cIdx], nameRank: ranks[cIdx])
            if heap.count < limit {
                Self.heapPush(&heap, cand)
            } else if Self.isBetterClip(cand, than: heap[0]) {
                heap[0] = cand
                Self.heapSiftDown(&heap, 0)
            }
        }
        heap.sort { Self.isBetterClip($0, than: $1) }
        return heap.map { item in
            let clipIdx = Int(item.clipIdx)
            return SearchResult(clip: clips[clipIdx], segment: resolveSegment(clipIdx: clipIdx, segIdx: Int(item.segIdx)), score: item.score)
        }
    }

    // MARK: - High-Throughput ARM64 SIMD8<Float16> & BLAS GEMV Kernels

    private static func gemv(
        storage: VectorMatrixStorage,
        rowStart: Int,
        rows: Int,
        cols: Int,
        query: [Float],
        out: inout [Float]
    ) {
        guard rows > 0, cols > 0 else { return }
        if storage.isFloat16 && (cols & 31) == 0 {
            var qF16 = [Float16](repeating: 0, count: cols)
            for i in 0..<cols { qF16[i] = Float16(query[i]) }
            let chunks = cols >> 3
            storage.withF16Pointer { base in
                qF16.withUnsafeBytes { qRaw in
                    out.withUnsafeMutableBufferPointer { oBuf in
                        let mStart = UnsafeRawPointer(base.advanced(by: rowStart * cols)).assumingMemoryBound(to: SIMD8<Float16>.self)
                        let qPtr = qRaw.bindMemory(to: SIMD8<Float16>.self).baseAddress!
                        let oPtr = oBuf.baseAddress!

                        if rows < 256 {
                            for r in 0..<rows {
                                let rowPtr = mStart + r * chunks
                                var acc0 = SIMD8<Float16>.zero
                                var acc1 = SIMD8<Float16>.zero
                                var acc2 = SIMD8<Float16>.zero
                                var acc3 = SIMD8<Float16>.zero
                                var c = 0
                                while c < chunks {
                                    acc0.addProduct(rowPtr[c], qPtr[c])
                                    acc1.addProduct(rowPtr[c + 1], qPtr[c + 1])
                                    acc2.addProduct(rowPtr[c + 2], qPtr[c + 2])
                                    acc3.addProduct(rowPtr[c + 3], qPtr[c + 3])
                                    c += 4
                                }
                                let sum = (acc0 + acc1) + (acc2 + acc3)
                                oPtr[r] = Float(sum.sum())
                            }
                        } else {
                            // 16 work-stealing blocks balance P-cores and E-cores on Apple Silicon
                            let blocks = rows >= 2048 ? 16 : 8
                            let rowsPerBlock = (rows + blocks - 1) / blocks
                            let mBox = SendableF16Ptr(ptr: mStart)
                            let qBox = SendableF16Ptr(ptr: qPtr)
                            let oBox = SendableMutFloatPtr(ptr: oPtr)
                            DispatchQueue.concurrentPerform(iterations: blocks) { b in
                                let r0 = b * rowsPerBlock
                                let r1 = min(rows, r0 + rowsPerBlock)
                                guard r0 < r1 else { return }
                                let mp = mBox.ptr
                                let qp = qBox.ptr
                                let op = oBox.ptr
                                for r in r0..<r1 {
                                    let rowPtr = mp + r * chunks
                                    var acc0 = SIMD8<Float16>.zero
                                    var acc1 = SIMD8<Float16>.zero
                                    var acc2 = SIMD8<Float16>.zero
                                    var acc3 = SIMD8<Float16>.zero
                                    var c = 0
                                    while c < chunks {
                                        acc0.addProduct(rowPtr[c], qp[c])
                                        acc1.addProduct(rowPtr[c + 1], qp[c + 1])
                                        acc2.addProduct(rowPtr[c + 2], qp[c + 2])
                                        acc3.addProduct(rowPtr[c + 3], qp[c + 3])
                                        c += 4
                                    }
                                    let sum = (acc0 + acc1) + (acc2 + acc3)
                                    op[r] = Float(sum.sum())
                                }
                            }
                        }
                    }
                }
            }
            return
        }

        // Exact FP32 BLAS fallback (used for small/non-multiple-of-32 dims such as 2-d test vectors)
        storage.withF32Pointer { base in
            query.withUnsafeBufferPointer { qBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    let matrixPtr = base.advanced(by: rowStart * cols)
                    let slices = rows >= 4096 ? 4 : 1
                    if slices == 1 {
                        cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(rows), Int32(cols), 1.0, matrixPtr, Int32(cols), qBuf.baseAddress!, 1, 0.0, oBuf.baseAddress!, 1)
                    } else {
                        let rowsPer = (rows + slices - 1) / slices
                        let matBox = SendableFloatPtr(ptr: matrixPtr)
                        let qBox = SendableFloatPtr(ptr: qBuf.baseAddress!)
                        let oBox = SendableMutFloatPtr(ptr: oBuf.baseAddress!)
                        DispatchQueue.concurrentPerform(iterations: slices) { s in
                            let r0 = s * rowsPer
                            let r1 = min(rows, r0 + rowsPer)
                            guard r0 < r1 else { return }
                            cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(r1 - r0), Int32(cols), 1.0, matBox.ptr.advanced(by: r0 * cols), Int32(cols), qBox.ptr, 1, 0.0, oBox.ptr.advanced(by: r0), 1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Inverted Index Query Helpers

    private func scoreClipFilenames(
        tokens: [String],
        phrase: String,
        paddedPhrase: String,
        mode: SearchMode,
        folderID: UUID?,
        exactWeight: Float,
        phraseWeight: Float,
        allTokensWeight: Float
    ) -> [(Int32, Float)] {
        guard !tokens.isEmpty else { return [] }

        var smallestPostings: [Int32]?
        for token in tokens {
            guard let postings = lookupTokenPostings(
                token: token,
                exact: clipExactWord,
                prefix3: clipPrefix3,
                numChar: clipNumericChar,
                numBigram: clipNumericBigram,
                hasDigits: clipHasDigits
            ), !postings.isEmpty else {
                return []
            }
            if smallestPostings == nil || postings.count < smallestPostings!.count {
                smallestPostings = postings
            }
        }

        guard let candidates = smallestPostings else { return [] }
        var out: [(Int32, Float)] = []
        out.reserveCapacity(min(candidates.count, 64))
        let multiWord = tokens.count > 1

        for cIdx32 in candidates {
            let lex = clipLexical[Int(cIdx32)]
            guard matchesModeAndFolder(lex, mode: mode, folderID: folderID) else { continue }
            var allMatch = true
            for token in tokens {
                if !Self.tokenMatchesFast(words: lex.words, rawText: lex.normText, token: token) {
                    allMatch = false
                    break
                }
            }
            guard allMatch else { continue }
            if lex.normStem == phrase {
                out.append((cIdx32, exactWeight))
            } else if multiWord && lex.normTextPadded.contains(paddedPhrase) {
                out.append((cIdx32, phraseWeight))
            } else {
                out.append((cIdx32, allTokensWeight))
            }
        }
        return out
    }

    private func lookupTokenPostings(
        token: String,
        exact: [String: [Int32]],
        prefix3: [String: [Int32]],
        numChar: [UInt8: [Int32]],
        numBigram: [UInt16: [Int32]],
        hasDigits: [Int32]
    ) -> [Int32]? {
        var hasDigit = false
        var digitBytePos = -1
        var isASCII = true
        let utf8 = token.utf8
        var pos = 0
        for b in utf8 {
            if b >= 128 { isASCII = false; break }
            if b >= 48 && b <= 57 {
                hasDigit = true
                if digitBytePos < 0 { digitBytePos = pos }
            }
            pos += 1
        }
        if !isASCII && token.contains(where: \.isNumber) {
            return hasDigits
        }

        if hasDigit {
            if utf8.count == 1, let b = utf8.first {
                return numChar[b]
            }
            let startOffset = min(digitBytePos, utf8.count - 2)
            let i0 = utf8.index(utf8.startIndex, offsetBy: startOffset)
            let i1 = utf8.index(after: i0)
            let key = (UInt16(utf8[i0]) << 8) | UInt16(utf8[i1])
            return numBigram[key]
        }

        if token.count >= 3 {
            let p3 = String(token.prefix(3))
            return prefix3[p3]
        }
        return exact[token]
    }

    @inline(__always)
    private func matchesModeAndFolder(_ lex: ClipLexical, mode: SearchMode, folderID: UUID?) -> Bool {
        if let folderID, lex.folderID != folderID { return false }
        switch mode {
        case .video: return lex.mediaType == .video
        case .visual: return lex.mediaType == .image
        case .sound: return lex.mediaType == .audio || (lex.mediaType == .video && lex.hasAudio)
        case .dialogue: return lex.hasAudio
        }
    }

    // MARK: - Top-K Min-Heap (Zero ICU Calls)

    private struct ScoredClip {
        let clipIdx: Int32
        let segIdx: Int32
        let score: Float
        let nameRank: Int32
    }

    @inline(__always)
    private static func isBetterClip(_ a: ScoredClip, than b: ScoredClip) -> Bool {
        if a.score != b.score { return a.score > b.score }
        return a.nameRank < b.nameRank
    }

    private static func heapPush(_ heap: inout [ScoredClip], _ item: ScoredClip) {
        heap.append(item)
        var i = heap.count - 1
        while i > 0 {
            let parent = (i - 1) >> 1
            if isBetterClip(heap[parent], than: heap[i]) {
                heap.swapAt(parent, i)
                i = parent
            } else {
                break
            }
        }
    }

    private static func heapSiftDown(_ heap: inout [ScoredClip], _ start: Int) {
        var i = start
        let count = heap.count
        while true {
            let left = (i << 1) + 1
            if left >= count { break }
            let right = left + 1
            var worst = left
            if right < count && isBetterClip(heap[left], than: heap[right]) {
                worst = right
            }
            if isBetterClip(heap[i], than: heap[worst]) {
                heap.swapAt(i, worst)
                i = worst
            } else {
                break
            }
        }
    }

    private func topKClipResults(scores: [(Int32, Float)], bestSegs: [Int32]?, limit: Int) -> [ScoredClip] {
        guard !scores.isEmpty else { return [] }
        if scores.count == 1 {
            let (cIdx32, s) = scores[0]
            return [ScoredClip(clipIdx: cIdx32, segIdx: bestSegs?[Int(cIdx32)] ?? -1, score: s, nameRank: 0)]
        }
        let ranks = nameRanks()
        var heap: [ScoredClip] = []
        heap.reserveCapacity(min(scores.count, limit) + 1)
        for (cIdx32, s) in scores {
            let seg = bestSegs?[Int(cIdx32)] ?? -1
            let cand = ScoredClip(clipIdx: cIdx32, segIdx: seg, score: s, nameRank: ranks[Int(cIdx32)])
            if heap.count < limit {
                Self.heapPush(&heap, cand)
            } else if Self.isBetterClip(cand, than: heap[0]) {
                heap[0] = cand
                Self.heapSiftDown(&heap, 0)
            }
        }
        heap.sort { Self.isBetterClip($0, than: $1) }
        return heap
    }

    // MARK: - Lexical Index Builder (Zero Intermediate Array Allocations)

    private struct LexicalBuildResult {
        let lexical: [ClipLexical]
        let sortedCues: [[TranscriptCue]]
        let cues: [CueLexical]
        let hasTranscribed: Bool
        let clipExactWord: [String: [Int32]]
        let clipPrefix3: [String: [Int32]]
        let clipNumericChar: [UInt8: [Int32]]
        let clipNumericBigram: [UInt16: [Int32]]
        let clipHasDigits: [Int32]
        let cueExactWord: [String: [Int32]]
        let cuePrefix3: [String: [Int32]]
        let cueNumericChar: [UInt8: [Int32]]
        let cueNumericBigram: [UInt16: [Int32]]
        let cueHasDigits: [Int32]
    }

    private static func buildLexicalIndex(clips: [FootageClip]) -> LexicalBuildResult {
        var lexical: [ClipLexical] = []
        lexical.reserveCapacity(clips.count)

        var exactWord: [String: [Int32]] = [:]; exactWord.reserveCapacity(clips.count * 2)
        var prefix3: [String: [Int32]] = [:]; prefix3.reserveCapacity(clips.count)
        var numChar: [UInt8: [Int32]] = [:]; numChar.reserveCapacity(10)
        var numBigram: [UInt16: [Int32]] = [:]; numBigram.reserveCapacity(256)
        var hasDigits: [Int32] = []

        var allSortedCues: [[TranscriptCue]] = []
        allSortedCues.reserveCapacity(clips.count)
        var flatCues: [CueLexical] = []

        var cExactWord: [String: [Int32]] = [:]
        var cPrefix3: [String: [Int32]] = [:]
        var cNumChar: [UInt8: [Int32]] = [:]
        var cNumBigram: [UInt16: [Int32]] = [:]
        var cHasDigits: [Int32] = []
        var anyTranscribed = false

        for (index, clip) in clips.enumerated() {
            let idx32 = Int32(index)
            let name = lastPathComponentFast(clip.path)
            let (stem, ext) = splitStemExtFast(name)
            let normStem = SearchEngine.normalized(stem)
            let normText: String
            if clip.relativePath.isEmpty {
                if ext.isEmpty {
                    normText = normStem
                } else {
                    let normExt = SearchEngine.normalized(ext)
                    normText = normStem.isEmpty ? normExt : (normExt.isEmpty ? normStem : (normStem + " " + normExt))
                }
            } else {
                normText = SearchEngine.normalized(name + " " + clip.relativePath)
            }
            let words = splitASCIIWords(normText)
            let isTranscribed = clip.hasAudio && (clip.transcribedAt != nil || !clip.transcripts.isEmpty)
            if isTranscribed { anyTranscribed = true }

            lexical.append(ClipLexical(
                folderID: clip.folderID,
                mediaType: clip.mediaType,
                hasAudio: clip.hasAudio,
                isTranscribed: isTranscribed,
                normTextPadded: " " + normText + " ",
                normText: normText,
                normStem: normStem,
                words: words,
                name: name
            ))

            indexDocument(docID: idx32, words: words, exact: &exactWord, prefix3: &prefix3, numChar: &numChar, numBigram: &numBigram, hasDigits: &hasDigits)

            if isTranscribed && !clip.transcripts.isEmpty {
                let isSorted = zip(clip.transcripts, clip.transcripts.dropFirst()).allSatisfy { $0.start <= $1.start }
                let sorted = isSorted ? clip.transcripts : clip.transcripts.sorted { $0.start < $1.start }
                allSortedCues.append(sorted)
                for (localIndex, cue) in sorted.enumerated() {
                    let flatID = Int32(flatCues.count)
                    let cNorm = SearchEngine.normalized(cue.text)
                    let cWords = splitASCIIWords(cNorm)
                    flatCues.append(CueLexical(
                        clipIdx: idx32,
                        localIdx: Int32(localIndex),
                        start: cue.start,
                        normTextPadded: " " + cNorm + " ",
                        normText: cNorm,
                        words: cWords,
                        cue: cue
                    ))
                    indexDocument(docID: flatID, words: cWords, exact: &cExactWord, prefix3: &cPrefix3, numChar: &cNumChar, numBigram: &cNumBigram, hasDigits: &cHasDigits)
                }
            } else {
                allSortedCues.append([])
            }
        }

        return LexicalBuildResult(
            lexical: lexical,
            sortedCues: allSortedCues,
            cues: flatCues,
            hasTranscribed: anyTranscribed,
            clipExactWord: exactWord,
            clipPrefix3: prefix3,
            clipNumericChar: numChar,
            clipNumericBigram: numBigram,
            clipHasDigits: hasDigits,
            cueExactWord: cExactWord,
            cuePrefix3: cPrefix3,
            cueNumericChar: cNumChar,
            cueNumericBigram: cNumBigram,
            cueHasDigits: cHasDigits
        )
    }

    private static func normalizeInto(_ vector: [Float], dest: inout [Float]) -> Bool {
        guard vector.count == dest.count, !vector.isEmpty else { return false }
        for v in vector where !v.isFinite { return false }
        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, vDSP_Length(vector.count))
        guard sumSquares > 0, sumSquares.isFinite else { return false }
        if abs(sumSquares - 1.0) < 1e-5 {
            for i in 0..<vector.count { dest[i] = vector[i] }
            return true
        }
        var magnitude = sqrt(sumSquares)
        vDSP_vsdiv(vector, 1, &magnitude, &dest, 1, vDSP_Length(vector.count))
        return true
    }

    private static func indexDocument(
        docID: Int32,
        words: [String],
        exact: inout [String: [Int32]],
        prefix3: inout [String: [Int32]],
        numChar: inout [UInt8: [Int32]],
        numBigram: inout [UInt16: [Int32]],
        hasDigits: inout [Int32]
    ) {
        var docHasDigit = false
        for word in words {
            appendUnique(&exact[word, default: []], docID)
            if word.count >= 3 {
                let p3 = String(word.prefix(3))
                appendUnique(&prefix3[p3, default: []], docID)
            }
            var wordHasDigit = false
            var hasNonASCII = false
            let utf8 = word.utf8
            for b in utf8 {
                if b >= 48 && b <= 57 {
                    wordHasDigit = true
                    appendUnique(&numChar[b, default: []], docID)
                } else if b >= 128 {
                    hasNonASCII = true
                }
            }
            if !wordHasDigit && hasNonASCII && word.contains(where: \.isNumber) {
                wordHasDigit = true
            }
            if wordHasDigit {
                docHasDigit = true
                if !hasNonASCII && utf8.count >= 2 {
                    var prev: UInt8 = 0
                    var first = true
                    for b in utf8 {
                        if first {
                            prev = b
                            first = false
                        } else {
                            let key = (UInt16(prev) << 8) | UInt16(b)
                            appendUnique(&numBigram[key, default: []], docID)
                            prev = b
                        }
                    }
                }
            }
        }
        if docHasDigit {
            hasDigits.append(docID)
        }
    }

    @inline(__always)
    private static func appendUnique(_ list: inout [Int32], _ id: Int32) {
        if list.last != id { list.append(id) }
    }

    @inline(__always)
    private static func singleClipFilenameScore(
        lex: ClipLexical,
        tokens: [String],
        phrase: String,
        paddedPhrase: String,
        exactWeight: Float,
        phraseWeight: Float,
        allTokensWeight: Float
    ) -> Float {
        if lex.normStem == phrase { return exactWeight }
        if tokens.count > 1 && lex.normTextPadded.contains(paddedPhrase) { return phraseWeight }
        for token in tokens {
            if !tokenMatchesFast(words: lex.words, rawText: lex.normText, token: token) {
                return 0
            }
        }
        return allTokensWeight
    }

    @inline(__always)
    private static func containsExactPhraseFast(padded: String, raw: String, phrase: String, paddedPhrase: String, multiWord: Bool) -> Bool {
        guard !phrase.isEmpty else { return false }
        if multiWord { return padded.contains(paddedPhrase) }
        return raw == phrase || padded.contains(" " + phrase + " ")
    }

    @inline(__always)
    private static func tokenMatchesFast(words: [String], rawText: String, token: String) -> Bool {
        for w in words {
            if w == token { return true }
        }
        if token.count >= 3 {
            for w in words where w.hasPrefix(token) { return true }
        }
        var hasNum = false
        for b in token.utf8 where b >= 48 && b <= 57 { hasNum = true; break }
        if (hasNum || token.contains(where: \.isNumber)) && rawText.contains(token) {
            return true
        }
        return false
    }

    static func splitASCIIWords(_ normalized: String) -> [String] {
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: " ").map(String.init)
    }

    private static func lastPathComponentFast(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var end = path.endIndex
        while end > path.startIndex {
            let prev = path.index(before: end)
            if path[prev] == "/" { end = prev } else { break }
        }
        if end == path.startIndex { return "/" }
        if let slash = path[..<end].lastIndex(of: "/") {
            return String(path[path.index(after: slash)..<end])
        }
        return String(path[..<end])
    }

    private static func splitStemExtFast(_ filename: String) -> (String, String) {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return (filename, "")
        }
        return (String(filename[..<dot]), String(filename[filename.index(after: dot)...]))
    }
}

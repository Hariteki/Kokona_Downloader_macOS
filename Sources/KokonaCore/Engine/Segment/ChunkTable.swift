import Foundation

/// 分段表：一条记录对应一个 HTTP 区间请求，nextID = -1 表示链尾。
/// 新连接到来时把「正在下载且剩余最多」的段的剩余区间对半切开；所有读写由内部锁保护。
public final class ChunkTable {
    public struct Segment: Codable, Sendable {
        public var id: Int
        public var start: Int64
        /// 区间结束（不含）；会被截短，worker 每轮重读。
        public var end: Int64
        public var written: Int64
        public var nextId: Int
        public var owned: Bool

        public init(id: Int, start: Int64, end: Int64, written: Int64 = 0,
                    nextId: Int = -1, owned: Bool = false) {
            self.id = id
            self.start = start
            self.end = end
            self.written = written
            self.nextId = nextId
            self.owned = owned
        }

        public var length: Int64 { end - start }
        public var remaining: Int64 { length - written }
        public var isComplete: Bool { remaining <= 0 }
    }

    private var segments: [Int: Segment] = [:]
    private var nextId: Int = 0
    private var headId: Int = 0
    private var totalLength: Int64 = 0
    private let lock = NSLock()

    public init() {}

    public var headIdValue: Int {
        lock.lock(); defer { lock.unlock() }
        return headId
    }
    public var totalLengthValue: Int64 {
        lock.lock(); defer { lock.unlock() }
        return totalLength
    }
    public var completedLength: Int64 {
        lock.lock(); defer { lock.unlock() }
        return segments.values.reduce(Int64(0)) { acc, s in acc + min(s.written, s.length) }
    }
    public var remaining: Int64 {
        lock.lock(); defer { lock.unlock() }
        return totalLength - segments.values.reduce(Int64(0)) { acc, s in acc + min(s.written, s.length) }
    }
    public var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return segments.values.filter { $0.owned && !$0.isComplete }.count
    }
    public var isComplete: Bool {
        lock.lock(); defer { lock.unlock() }
        return !segments.isEmpty && segments.values.allSatisfy { $0.isComplete }
    }

    /// 初始化为单段（整个文件）。
    public func initialize(totalLength: Int64) {
        initialize(totalLength: totalLength, parts: 1)
    }

    /// 起步均分：把文件均分成 parts 段；直接按连接数均分，避免逐次对半切导致爬坡慢。
    public func initialize(totalLength: Int64, parts: Int) {
        lock.lock(); defer { lock.unlock() }
        segments.removeAll()
        self.totalLength = totalLength
        guard totalLength > 0 else {
            headId = -1
            nextId = 0
            return
        }
        let n = max(1, min(parts, Int(min(totalLength, Int64(Int32.max)))))
        var start: Int64 = 0
        for i in 0..<n {
            let end = i == n - 1 ? totalLength : (totalLength * Int64(i + 1)) / Int64(n)
            segments[i] = Segment(id: i, start: start, end: end, written: 0,
                                  nextId: i == n - 1 ? -1 : i + 1)
            start = end
        }
        headId = 0
        nextId = n
    }

    /// 恢复已有分段（续传）。
    public func restore(totalLength: Int64, segments input: [Segment]) {
        lock.lock(); defer { lock.unlock() }
        segments.removeAll()
        self.totalLength = totalLength
        for var s in input {
            s.owned = false
            segments[s.id] = s
        }
        headId = segments.isEmpty ? -1 : segments.keys.min()!
        nextId = segments.isEmpty ? 0 : segments.keys.max()! + 1
    }

    /// 挑一个可切的段：正在下载、剩余最多、且尾部够长。
    public func pickSplittable(minTailBytes: Int64) -> Segment? {
        lock.lock(); defer { lock.unlock() }
        var best: Segment?
        for s in segments.values {
            guard s.owned, !s.isComplete else { continue }
            guard s.written > 0 else { continue }
            let pos = s.start + s.written
            let tail = s.end - pos
            guard tail >= max(minTailBytes, 64 * 1024) else { continue }
            if best == nil || s.remaining > best!.remaining { best = s }
        }
        return best
    }

    /// 在 pos 处切开一个段，返回新尾段（给新连接）；原段截断到 pos。
    public func split(segmentId: Int, pos: Int64) -> Segment? {
        lock.lock(); defer { lock.unlock() }
        guard var seg = segments[segmentId] else { return nil }
        guard pos > seg.start, pos < seg.end else { return nil }
        let tail = Segment(id: nextId, start: pos, end: seg.end, written: 0, nextId: seg.nextId)
        nextId += 1
        seg.end = pos
        seg.nextId = tail.id
        segments[segmentId] = seg
        segments[tail.id] = tail
        return tail
    }

    /// 把没下完的段标为未领取，供之后的连接接手。
    public func release(_ segmentId: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var s = segments[segmentId] else { return }
        s.owned = false
        segments[segmentId] = s
    }

    public func claim(_ segmentId: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var s = segments[segmentId] else { return }
        s.owned = true
        segments[segmentId] = s
    }

    public func claimNextUnfinished() -> Segment? {
        lock.lock(); defer { lock.unlock() }
        let ordered = segments.values.sorted { $0.start < $1.start }
        for s in ordered where !s.isComplete && !s.owned {
            var copy = s
            copy.owned = true
            segments[s.id] = copy
            return copy
        }
        return nil
    }

    public func segment(_ id: Int) -> Segment? {
        lock.lock(); defer { lock.unlock() }
        return segments[id]
    }

    public func advance(_ id: Int, by bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard var s = segments[id] else { return }
        s.written += bytes
        segments[id] = s
    }

    /// 按 start 排序的快照，用于状态文件。
    public func snapshot() -> [Segment] {
        lock.lock(); defer { lock.unlock() }
        return segments.values.sorted { $0.start < $1.start }.map { s in
            Segment(id: s.id, start: s.start, end: s.end, written: s.written, nextId: s.nextId)
        }
    }

    /// 校验分段是否正好铺满 [0, totalLength)。
    public static func validateSegments(_ segs: [Segment], totalLength: Int64) -> Bool {
        guard totalLength > 0, !segs.isEmpty else { return false }
        var covered: Int64 = 0
        for s in segs {
            guard s.start >= 0, s.end > s.start, s.end <= totalLength else { return false }
            guard s.written >= 0, s.written <= s.end - s.start else { return false }
            covered += s.end - s.start
        }
        return covered == totalLength
    }
}

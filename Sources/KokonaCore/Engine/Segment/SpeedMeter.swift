import Foundation

/// 滑动时间窗测速：按 (时间, 累计字节) 采样，速度 = 窗口内净增字节 / 实际时间跨度。
/// 限速/低速滴流时窗口能平滑突发；没有新字节时随窗口滑出自然衰减为 0，不会长期停在旧峰值。
public struct SpeedMeter: Sendable {
    public struct Sample: Sendable {
        public var time: UInt64
        public var bytes: Int64
        public init(time: UInt64, bytes: Int64) {
            self.time = time
            self.bytes = bytes
        }
    }

    private var samples: [Sample] = []
    private var total: Int64 = 0
    private let windowNanos: UInt64
    private let minSpanNanos: UInt64
    private let sampleIntervalNanos: UInt64

    /// - Parameters:
    ///   - windowSeconds: 统计窗口长度（默认 3 秒）。
    ///   - minSpanSeconds: 至少积累了这么久的样本才出速度，避免开头瞬时的尖峰。
    public init(windowSeconds: Double = 3.0, minSpanSeconds: Double = 0.5) {
        self.windowNanos = UInt64(max(0.2, windowSeconds) * 1_000_000_000)
        self.minSpanNanos = UInt64(max(0, minSpanSeconds) * 1_000_000_000)
        self.sampleIntervalNanos = 100_000_000
    }

    /// 清空并重新设定累计字节基线（开始 / 恢复 / 远端变化重下时调用）。
    public mutating func reset(total: Int64 = 0, now: UInt64) {
        self.total = total
        samples = [Sample(time: now, bytes: total)]
    }

    /// 记账：调用方只在真正新增字节时调用。
    public mutating func add(bytes: Int64) {
        guard bytes > 0 else { return }
        total += bytes
    }

    /// 追加一次采样点；距离上次采样太近就跳过，避免样本过密。
    public mutating func record(now: UInt64) {
        if let last = samples.last {
            if now < last.time { return }
            if now - last.time < sampleIntervalNanos && samples.count > 1 { return }
        }
        samples.append(Sample(time: now, bytes: total))
        let cutoff = now > windowNanos ? now - windowNanos : 0
        prune(now: now, keepingAnchorBefore: cutoff)
    }

    /// 当前速度（字节/秒）。没有足够跨度或窗口内无新增字节时返回 0。
    public func speed(now: UInt64) -> Int64 {
        guard let last = samples.last else { return 0 }
        // 最新采样太旧（调用方停止 tick）也按空闲处理
        if now > last.time, now - last.time > windowNanos { return 0 }
        let cutoff = now > windowNanos ? now - windowNanos : 0
        // 选窗口起点之前的最后一个采样点作锚点；没有就取最早的样本
        var anchorIndex = 0
        for (i, s) in samples.enumerated() where s.time <= cutoff {
            anchorIndex = i
        }
        let anchor = samples[anchorIndex]
        // 尾部改用当前 total（record 可能略晚于真实进度）
        let latestTime = max(last.time, anchor.time)
        let span = latestTime &- anchor.time
        guard span >= minSpanNanos else { return 0 }
        let delta = total - anchor.bytes
        guard delta > 0 else { return 0 }
        let speed = Double(delta) * 1_000_000_000.0 / Double(span)
        return max(0, Int64(speed.rounded()))
    }

    private mutating func prune(now: UInt64, keepingAnchorBefore cutoff: UInt64) {
        guard samples.count > 2 else { return }
        // 保留 cutoff 之前最后一个样本作为锚点，删除更早的样本
        var keepFrom = 0
        for (i, s) in samples.enumerated() where s.time <= cutoff {
            keepFrom = i
        }
        if keepFrom > 0 {
            samples.removeFirst(keepFrom)
        }
        // 防御性上限：窗口内最多保留 ~ window / interval + 2 个点
        let maxSamples = Int(windowNanos / sampleIntervalNanos) + 8
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
    }
}

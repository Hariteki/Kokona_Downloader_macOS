import Foundation

/// 任务级令牌桶：多个连接共享同一个速率。
/// 按「已发送字节与允许字节的差额」决定睡多久，比固定 sleep 更贴近真实速率。
public final class AsyncRateLimiter {
    private var bytesPerSecond: Int64
    private var startNanos: UInt64
    private var sent: Int64 = 0
    private let lock = NSLock()
    private var nowNanos: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    private var sleepNanos: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }

    public init(bytesPerSecond: Int64) {
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.startNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// 测试用：注入时钟与休眠实现。
    init(bytesPerSecond: Int64,
         nowNanos: @escaping @Sendable () -> UInt64,
         sleepNanos: @escaping @Sendable (UInt64) async -> Void) {
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.nowNanos = nowNanos
        self.sleepNanos = sleepNanos
        self.startNanos = nowNanos()
    }

    public var enabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return bytesPerSecond > 0
    }

    /// 更新速率（字节/秒，0 = 不限速）；速率变了就重置计时基线。
    public func updateRate(_ bytesPerSecond: Int64) {
        let next = max(0, bytesPerSecond)
        lock.lock()
        defer { lock.unlock() }
        let prev = self.bytesPerSecond
        self.bytesPerSecond = next
        if prev == next { return }
        sent = 0
        startNanos = nowNanos()
    }

    /// 记账并按需等待。分小段循环休眠、每段重算：低速率下不会放行过头，也能及时响应取消。
    public func throttle(_ bytes: Int, ct: CancellationToken = CancellationToken()) async {
        guard enabled, bytes > 0 else { return }
        var delay = computeDelay(bytes: bytes)
        while delay > 0 {
            if ct.isCancellationRequested { return }
            let slice = min(delay, 0.5)
            await sleepNanos(UInt64(slice * 1_000_000_000))
            delay = computeDelay(bytes: 0)
        }
    }

    /// 同步记账并算出还要等多久（锁只在同步函数内持有，不能跨 await）。
    private func computeDelay(bytes: Int) -> Double {
        lock.lock()
        defer { lock.unlock() }
        sent += Int64(bytes)
        let elapsed = Double(nowNanos() - startNanos) / 1_000_000_000
        let allowed = Double(bytesPerSecond) * elapsed
        let excess = Double(sent) - allowed
        if excess > 0, bytesPerSecond > 0 {
            return excess / Double(bytesPerSecond)
        }
        return 0
    }
}

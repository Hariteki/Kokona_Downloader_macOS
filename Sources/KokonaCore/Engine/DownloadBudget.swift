/// 用户的总额度。分段任务池持锁读写，aria2 的占用只在收到有效快照后更新。
struct DownloadBudget {
    struct AriaLimits: Equatable, Sendable {
        let concurrent: Int
        let bytesPerSecond: Int64
    }

    var concurrent: Int
    var bytesPerSecond: Int64 = 0
    var ariaActive = 0

    var segmentSlots: Int { max(0, concurrent - ariaActive) }

    func allocation(segmentActive: Int) -> (perSegment: Int64, aria: AriaLimits) {
        // aria2 的并发最小为 1。若它占用最后一个名额，分段侧可以退到 0。
        let running = min(segmentSlots, segmentActive)
        let slots = max(1, concurrent - running)
        let share: Int64
        let ariaRate: Int64
        if running > 0 && ariaActive > 0 && bytesPerSecond > 0 {
            // 分段任务平分后，余数一并交给 aria2。两边的正限额都不能舍入为 0（不限速）。
            share = max(1, bytesPerSecond / Int64(running + ariaActive))
            ariaRate = max(1, bytesPerSecond - share * Int64(running))
        } else {
            share = bytesPerSecond > 0 ? max(1, bytesPerSecond / Int64(max(1, running))) : 0
            ariaRate = bytesPerSecond
        }
        return (share, AriaLimits(concurrent: slots, bytesPerSecond: ariaRate))
    }
}

/// 轮询和设置热更新可以并发触发，同一时刻只发送一条全局配置请求。
actor AriaBudgetWriter {
    private var applied: DownloadBudget.AriaLimits?
    private var writing = false
    private var generation = 0

    func reset() {
        generation += 1
        applied = nil
    }

    func sync(_ segments: SegmentTaskManager, client: Aria2RpcClient) async {
        guard !writing else { return }
        writing = true
        defer { writing = false }
        while !Task.isCancelled {
            let target = segments.ariaLimits()
            guard target != applied else { return }
            let process = generation
            do {
                try await client.changeGlobalOption([
                    "max-concurrent-downloads": String(target.concurrent),
                    "max-overall-download-limit": String(target.bytesPerSecond)
                ])
            } catch {
                // 即使用户改回旧值，也不能确定上一条在途请求是否生效。
                applied = nil
                return
            }
            if process == generation { applied = target }
            // 请求期间额度可能又被调整，重新读取最新值，避免旧结果覆盖新设置。
        }
    }
}

import XCTest
import Darwin
@testable import KokonaCore

/// aria2 输出管道的 handler 在 EOF、stop、启动失败时都要清理，且不能强引用 Aria2Process。
final class Aria2ProcessOutputTests: XCTestCase {

    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    private func makeTempDir() throws -> String {
        let dir = "/tmp/kokona_c31_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeScript(_ body: String, in dir: String) throws -> String {
        let path = dir + "/fake-aria2.sh"
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private func makeConfig(aria2Path: String, root: String) -> EngineConfig {
        var cfg = EngineConfig(aria2Path: aria2Path,
                               workDir: root + "/engine",
                               defaultDownloadDir: root + "/dl",
                               rpcSecret: "test-secret-c31")
        cfg.btEnabled = false
        return cfg
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 5, interval: TimeInterval = 0.05, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            Thread.sleep(forTimeInterval: interval)
        }
        return cond()
    }

    private func selfCPUTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
        func seconds(_ tv: timeval) -> Double {
            Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
        }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private func cpuDeltaOverOneSecond() -> Double {
        let start = selfCPUTime()
        Thread.sleep(forTimeInterval: 1.0)
        return selfCPUTime() - start
    }

    /// 进程退出后必须卸载 handler，否则会空转占满 CPU。
    func testOutputHandlersStopSpinningAfterProcessExits() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let script = try writeScript("""
        #!/bin/sh
        echo "aria2 out line 1"
        echo "aria2 err line 1" >&2
        exit 0
        """, in: root)
        let proc = Aria2Process(config: makeConfig(aria2Path: script, root: root))
        try proc.start()
        XCTAssertTrue(waitUntil { !proc.isRunning }, "脚本进程应在 5s 内退出")
        Thread.sleep(forTimeInterval: 0.2)

        let delta = cpuDeltaOverOneSecond()
        XCTAssertLessThan(delta, 0.25,
                          "进程退出后 1s 墙钟内 CPU 增量应接近 0，实测 \(delta)s（handler 仍在 EOF 空转则约 1.5–2.0s）")
    }

    /// stop 后 Aria2Process 必须能释放，不能有引用环。
    func testProcessAndHandlersReleaseAfterStop() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let script = try writeScript("#!/bin/sh\nexec sleep 30\n", in: root)
        let cfg = makeConfig(aria2Path: script, root: root)

        let getWeak = try await weakProcessAfterStop(config: cfg)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(getWeak(), "stop 后 Aria2Process 应可释放（存在引用环时会被 handler 永久持有）")
    }

    private func weakProcessAfterStop(config: EngineConfig) async throws -> () -> Aria2Process? {
        let proc = Aria2Process(config: config)
        try proc.start()
        XCTAssertTrue(waitUntil { proc.isRunning }, "脚本进程应处于运行状态")
        await proc.stop(client: nil, waitMs: 500)
        XCTAssertTrue(waitUntil { !proc.isRunning }, "stop 后进程应退出")
        return { [weak proc] in proc }
    }

    /// start 失败路径也要清理输出管道与 handler。
    func testFailedStartCleansUpOutputPipes() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let cfg = makeConfig(aria2Path: root + "/does-not-exist-aria2c", root: root)

        let getWeak = weakProcessAfterFailedStart(config: cfg)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(getWeak(), "start 失败后 Aria2Process 应可释放（无残留 handler 引用）")
    }

    private func weakProcessAfterFailedStart(config: EngineConfig) -> () -> Aria2Process? {
        let proc = Aria2Process(config: config)
        XCTAssertThrowsError(try proc.start(), "不存在的 aria2 路径应抛出启动错误")
        return { [weak proc] in proc }
    }

    /// 早期 EOF 后同一实例可再次 start，第二轮退出后也不空转。
    func testHandlerCleansUpOnEarlyEOFAndClose() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let countFile = root + "/count"
        let script = try writeScript("""
        #!/bin/sh
        if [ -f "\(countFile)" ]; then
          echo "second-run"
        else
          echo "first-run"
          touch "\(countFile)"
        fi
        exit 0
        """, in: root)
        let collector = LineCollector()
        let cfg = makeConfig(aria2Path: script, root: root)
        let proc = Aria2Process(config: cfg, log: { line in collector.append(line) })

        try proc.start()
        XCTAssertTrue(waitUntil { !proc.isRunning }, "第一轮脚本应退出")
        XCTAssertTrue(waitUntil { collector.snapshot().contains { $0.contains("first-run") } },
                      "第一轮输出应被记录，实际：\(collector.snapshot())")

        try proc.start()
        XCTAssertTrue(waitUntil { !proc.isRunning }, "第二轮脚本应退出")
        XCTAssertTrue(waitUntil { collector.snapshot().contains { $0.contains("second-run") } },
                      "第二轮输出应被记录，实际：\(collector.snapshot())")
        Thread.sleep(forTimeInterval: 0.2)

        let delta = cpuDeltaOverOneSecond()
        XCTAssertLessThan(delta, 0.25,
                          "两轮进程退出后 1s 墙钟内 CPU 增量应接近 0，实测 \(delta)s")
    }

    /// 一行 URL 被管道切块：要拼成整行再脱敏，query 不能原样进日志。
    func testLogLineSplitAcrossPipeChunksIsSanitizedAsWhole() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let script = try writeScript("""
        #!/bin/sh
        printf 'https://h.test/a'
        sleep 0.4
        printf '?token=SECRET\\n'
        exit 0
        """, in: root)
        let collector = LineCollector()
        let proc = Aria2Process(config: makeConfig(aria2Path: script, root: root),
                                log: { line in collector.append(line) })
        try proc.start()
        XCTAssertTrue(waitUntil { !proc.isRunning }, "脚本进程应在 5s 内退出")
        XCTAssertTrue(waitUntil { collector.snapshot().contains { $0.contains("https://h.test/a") } },
                      "应记录到完整行：\(collector.snapshot())")
        let joined = collector.snapshot().joined(separator: "\n")
        XCTAssertFalse(joined.contains("SECRET"), "跨块截断的 query 不得原样进日志：\(joined)")
        XCTAssertFalse(joined.contains("?token="), "跨块截断的 query 不得原样进日志：\(joined)")
    }

    /// 持续高频输出时强停，不能出现 handler 访问已关闭句柄的竞态。
    func testForceStopDuringHeavyOutputDoesNotRaceHandlerClose() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let script = try writeScript("""
        #!/bin/sh
        i=0
        while [ $i -lt 3000 ]; do
          echo "aria2 noisy out $i"
          echo "aria2 noisy err $i" >&2
          i=$((i+1))
        done
        exec sleep 30
        """, in: root)
        let collector = LineCollector()
        let cfg = makeConfig(aria2Path: script, root: root)
        var processes: [Aria2Process] = []
        for _ in 0..<20 {
            let proc = Aria2Process(config: cfg, log: { line in collector.append(line) })
            processes.append(proc)
            try proc.start()
            Thread.sleep(forTimeInterval: 0.005)
            proc.killNow()
            XCTAssertFalse(proc.isRunning, "强停后进程应已退出")
        }
        Thread.sleep(forTimeInterval: 0.3)
        let delta = cpuDeltaOverOneSecond()
        XCTAssertLessThan(delta, 0.25,
                          "强停后 1s 墙钟内 CPU 增量应接近 0（handler 未清理会空转），实测 \(delta)s")
        processes.removeAll()
    }
}

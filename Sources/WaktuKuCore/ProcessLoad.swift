import Darwin
import Foundation
import IOKit.pwr_mgt

/// Tells whether an app is working by itself, for example processing or downloading.
///
/// An app is busy when it and the programs it started use at least half a CPU core, or when one of them
/// asks macOS not to sleep. Requests to keep only the screen on, as video players make, do not count.
public final class ProcessLoad {
    private struct Sample {
        var root: pid_t
        var uptime: TimeInterval
        var cpuSeconds: [pid_t: TimeInterval]
    }

    private static let busyCores = 0.5
    private static let sleepAssertions: Set<String> = [
        kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertionTypePreventSystemSleep, kIOPMAssertionTypeNoIdleSleep,
    ]
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    private var last: Sample?
    private var lastResult = false

    public init() {}

    /// CPU use is measured since the previous call, so the first call for an app only sees sleep requests.
    public func isBusy(_ root: pid_t) -> Bool {
        let uptime = ProcessInfo.processInfo.systemUptime
        let previous = last.flatMap { $0.root == root ? $0 : nil }
        // Too short to measure.
        if let previous, uptime - previous.uptime < 1 { return lastResult }

        let family = Self.family(of: root)
        var cpuSeconds: [pid_t: TimeInterval] = [:]
        for pid in family { cpuSeconds[pid] = Self.cpuSeconds(of: pid) }
        last = Sample(root: root, uptime: uptime, cpuSeconds: cpuSeconds)

        var cores = 0.0
        if let previous {
            let used = cpuSeconds.reduce(0) { $0 + $1.value - (previous.cpuSeconds[$1.key] ?? 0) }
            cores = used / (uptime - previous.uptime)
        }
        lastResult = cores >= Self.busyCores || Self.preventsSleep(family)
        return lastResult
    }

    /// The process and everything it started.
    private static func family(of root: pid_t) -> Set<pid_t> {
        // Room for processes that start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))

        var children: [pid_t: [pid_t]] = [:]
        for pid in pids.prefix(Int(max(count, 0))) where pid > 0 {
            // The short form is also readable for other users' processes, such as `login` in Terminal.
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { continue }
            children[pid_t(info.pbsi_ppid), default: []].append(pid)
        }

        var family: Set<pid_t> = []
        var queue = [root]
        while let pid = queue.popLast() {
            if family.insert(pid).inserted { queue += children[pid] ?? [] }
        }
        return family
    }

    private static func cpuSeconds(of pid: pid_t) -> TimeInterval? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        return Double(usage.ri_user_time + usage.ri_system_time) * secondsPerTick
    }

    private static func preventsSleep(_ family: Set<pid_t>) -> Bool {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let assertions = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return false }
        return assertions.contains { pid, held in
            family.contains(pid.int32Value) && held.contains {
                ($0[kIOPMAssertionTypeKey] as? String).map(sleepAssertions.contains) ?? false
            }
        }
    }
}

/// Remembers since when an app has been busy, ignoring short pauses such as waiting for the disk.
public struct BusyPeriod {
    private static let longestPause: TimeInterval = 15
    private var start: Date?
    private var lastBusy: Date?

    public init() {}

    /// Returns the start of the current busy period, or nil when the app is not busy.
    public mutating func update(isBusy: Bool, at now: Date) -> Date? {
        let continues = lastBusy.map { (0...Self.longestPause).contains(now.timeIntervalSince($0)) } ?? false
        if isBusy {
            if !continues { start = now }
            lastBusy = now
        } else if !continues {
            start = nil
            lastBusy = nil
        }
        return start
    }
}

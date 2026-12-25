import Foundation
import Darwin

/// Read-only process facts through the public libproc API (`libproc.h`). Used to watch the memory of the WebKit
/// processes that draw a scene. Nothing here ever signals a process.
package enum ProcStats {
    private static let timebase: Double = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return Double(t.numer) / Double(t.denom) }()

    private static func rusage(_ pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? info : nil
    }

    /// Physical footprint in bytes (what Activity Monitor calls Memory), or nil if the process is gone.
    package static func footprint(_ pid: pid_t) -> UInt64? { rusage(pid)?.ri_phys_footprint }
    package static func peakFootprint(_ pid: pid_t) -> UInt64? { rusage(pid)?.ri_lifetime_max_phys_footprint }
    package static func cpuSeconds(_ pid: pid_t) -> Double? {
        guard let u = rusage(pid) else { return nil }
        return Double(u.ri_user_time + u.ri_system_time) * timebase / 1e9
    }

    /// Start time in seconds since 1970, or nil.
    package static func startTime(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return r > 0 ? Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6 : nil
    }

    package static func executableName(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return (String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) as NSString).lastPathComponent
    }

    /// Every running WebKit helper process (WebContent, GPU, Networking) of this user, with its name and start time.
    package static func webKitProcesses() -> [pid_t: (name: String, start: Double)] {
        var pids = [pid_t](repeating: 0, count: 16384)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [:] }
        var out: [pid_t: (String, Double)] = [:]
        for p in pids.prefix(Int(n)) where p > 0 {
            guard let name = executableName(p), name.hasPrefix("com.apple.WebKit."), let s = startTime(p) else { continue }
            out[p] = (name, s)
        }
        return out
    }

    /// Seconds on a clock that never jumps and stands still while the Mac sleeps: for every deadline and duration.
    package static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// Calendar seconds since 1970: only for comparing with process start times.
    package static func wallNow() -> Double { Date().timeIntervalSince1970 }

    /// A process as first seen: its number and start time. A reused number has another start time.
    package struct Identity: Hashable, Sendable {
        package let pid: pid_t
        package let start: Double
        package init(pid: pid_t, start: Double) { self.pid = pid; self.start = start }
        /// Still the same process?
        package var alive: Bool { ProcStats.startTime(pid) == start }
    }
}

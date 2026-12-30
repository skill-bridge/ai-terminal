import Darwin
import Foundation

public enum SystemMemoryPressure: Int, Sendable {
    case normal = 1
    case warning = 2
    case critical = 4

    public var label: String {
        switch self {
        case .normal: return "メモリ余裕あり"
        case .warning: return "メモリ注意"
        case .critical: return "メモリ逼迫"
        }
    }
}

public struct ProcessRecord: Sendable {
    public let pid: pid_t
    public let ppid: pid_t
    public let pgid: pid_t
    public let foregroundGroup: pid_t
    public let tdev: UInt32
    public let status: UInt32
    public let startSec: UInt64
    public let startUsec: UInt64
    public let footprintBytes: UInt64
    public let cpuTimeNs: UInt64
    public let comm: String
    public let argv: [String]
    public let tabIDTag: String?
    public let codexThreadID: String?
    public let claudeSessionID: String?
    public let antigravityConversationID: String?
    public let openCodeSessionID: String?
    fileprivate var frozenByMonitor = false

    public var isStopped: Bool { status == UInt32(SSTOP) }
    public var isZombie: Bool { status == UInt32(SZOMB) }

    public var executableName: String {
        if let first = argv.first, !first.isEmpty {
            return (first as NSString).lastPathComponent
        }
        return comm
    }
}

public struct TabProcessMetrics: Sendable {
    public let totalFootprintBytes: UInt64
    public let cpuPercent: Double
    public let processes: [ProcessRecord]

    public static let zero = TabProcessMetrics(totalFootprintBytes: 0, cpuPercent: 0, processes: [])
}

/// Samples macOS process trees, exact physical footprint (`ri_phys_footprint`), CPU usage,
/// and kernel VM pressure using direct Darwin syscalls without spawning helper subprocesses.
public final class ProcessTreeMonitor {
    private struct ProcCacheKey: Hashable {
        let pid: pid_t
        let startSec: UInt64
        let startUsec: UInt64

        init(_ bsd: proc_bsdinfo) {
            pid = pid_t(bsd.pbi_pid)
            startSec = bsd.pbi_start_tvsec
            startUsec = bsd.pbi_start_tvusec
        }
    }

    private struct CachedArgs {
        let argv: [String]
        let tabIDTag: String?
        var codexThreadID: String?
        var claudeSessionID: String?
        var antigravityConversationID: String?
        var openCodeSessionID: String?
    }

    private var unrelatedDetached = Set<ProcCacheKey>()
    private var lastSampleTime: TimeInterval = 0
    private var lastCpuNs: [ProcCacheKey: UInt64] = [:]
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    public init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        self.timebaseNumer = UInt64(max(tb.numer, 1))
        self.timebaseDenom = UInt64(max(tb.denom, 1))
    }

    public struct Snapshot: Sendable {
        public let appFootprintBytes: UInt64
        public let systemPressure: SystemMemoryPressure
        public let physicalMemoryBytes: UInt64
        public let perTab: [UUID: TabProcessMetrics]
    }

    /// 閉じる直前など特定の枠だけを測る場合は、全枠の定期計測の基準を更新しない。
    public func sample(tabs: [(id: UUID, ttyPaths: [String])], updateCPU: Bool = true) -> Snapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsedSec = now - lastSampleTime

        let myPid = getpid()
        let appFootprint = Self.footprintAndCpu(of: myPid, numer: timebaseNumer, denom: timebaseDenom)?.footprint ?? 0
        let pressure = Self.currentMemoryPressure()
        let physMem = ProcessInfo.processInfo.physicalMemory

        guard !tabs.isEmpty else {
            if updateCPU {
                lastCpuNs.removeAll()
                lastSampleTime = 0
                unrelatedDetached.removeAll()
            }
            return Snapshot(appFootprintBytes: appFootprint, systemPressure: pressure,
                            physicalMemoryBytes: physMem, perTab: [:])
        }

        // 端末番号は再利用される。同じ番号を複数の枠が持つときは、番号だけでは帰属を決めない。
        var devToTabs: [UInt32: Set<UUID>] = [:]
        var tagToTab: [String: UUID] = [:]
        for tab in tabs {
            tagToTab[tab.id.uuidString] = tab.id
            for path in tab.ttyPaths {
                if let rdev = Self.deviceID(forTTY: path) {
                    devToTabs[rdev, default: []].insert(tab.id)
                }
            }
        }

        // Enumerate all user processes via proc_listallpids.
        let estCount = max(proc_listallpids(nil, 0), 256)
        var pids = [pid_t](repeating: 0, count: Int(estCount) + 128)
        let byteSize = Int32(pids.count * MemoryLayout<pid_t>.size)
        let actualCount = Int(proc_listallpids(&pids, byteSize))
        guard actualCount > 0 else {
            return Snapshot(appFootprintBytes: appFootprint, systemPressure: pressure,
                            physicalMemoryBytes: physMem, perTab: [:])
        }

        let myUid = getuid()
        var bsdByPid: [pid_t: proc_bsdinfo] = [:]
        bsdByPid.reserveCapacity(actualCount)
        var childrenByParent: [pid_t: [pid_t]] = [:]
        // macOS の login は別の権限で動き、詳細情報を取得できないことがある。
        // 自分の直下の子番号を列挙し、その子に属する端末の所有者だけを対象にする。
        var children = [pid_t](repeating: 0, count: max(32, tabs.count + 16))
        let directCount = proc_listchildpids(myPid, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        let directChildren = Set(children.prefix(max(0, Int(directCount))))
        var nextUnrelated = Set<ProcCacheKey>()

        for idx in 0..<min(actualCount, pids.count) {
            let pid = pids[idx]
            guard let bsd = Self.processInfo(pid) else { continue }
            guard bsd.pbi_uid == myUid else { continue }
            bsdByPid[pid] = bsd
            childrenByParent[Int32(bsd.pbi_ppid), default: []].append(pid)
        }

        // 枠の起動ごとに渡した識別子を優先し、ほかの枠の識別子を端末番号や親子関係で上書きしない。
        var pidToTab: [pid_t: UUID] = [:]
        var argsByPid: [pid_t: CachedArgs] = [:]

        for (pid, bsd) in bsdByPid {
            let owners = devToTabs[bsd.e_tdev]
            let ppid = Int32(bsd.pbi_ppid)
            guard owners != nil || ppid == myPid || ppid == 1 else { continue }
            let key = ProcCacheKey(bsd)
            if ppid == 1, owners == nil, unrelatedDetached.contains(key) {
                nextUnrelated.insert(key)
                continue
            }
            let info = Self.readProcArgsAndTabTag(pid: pid)
            if ppid == 1, owners == nil, info.tabIDTag == nil {
                // 他のアプリの引数は保持しない。枠の識別子がある処理は単発計測でも除外しない。
                if !info.argv.isEmpty { nextUnrelated.insert(key) }
                continue
            }
            argsByPid[pid] = info
            if let tag = info.tabIDTag {
                guard let id = tagToTab[tag], owners?.contains(id) != false else { continue }
                pidToTab[pid] = id
            } else if ppid == myPid || (directChildren.contains(ppid) && bsdByPid[ppid] == nil),
                      let owners, owners.count == 1 {
                pidToTab[pid] = owners.first
            }
        }
        if updateCPU { unrelatedDetached = nextUnrelated }

        // 環境を引き継がない子処理は、同じ枠の親からたどれる場合だけ含める。
        var queue = Array(pidToTab.keys)
        var cursor = 0
        while cursor < queue.count {
            let parent = queue[cursor]
            cursor += 1
            guard let tabID = pidToTab[parent], let kids = childrenByParent[parent] else { continue }
            for kid in kids where pidToTab[kid] == nil {
                guard let bsd = bsdByPid[kid], let parentInfo = bsdByPid[parent],
                      (bsd.pbi_start_tvsec, bsd.pbi_start_tvusec) >= (parentInfo.pbi_start_tvsec, parentInfo.pbi_start_tvusec),
                      devToTabs[bsd.e_tdev]?.contains(tabID) != false else { continue }
                let info = argsByPid[kid] ?? Self.readProcArgsAndTabTag(pid: kid)
                if let tag = info.tabIDTag {
                    guard tag == tabID.uuidString else { continue }
                } else if bsd.e_tdev != 0, bsd.e_tdev != UInt32.max, bsd.e_tdev != parentInfo.e_tdev {
                    continue
                }
                argsByPid[kid] = info
                pidToTab[kid] = tabID
                queue.append(kid)
            }
        }

        // 端末から切り離された Antigravity と Codex の共有サーバーは、最初に使った枠の識別子を
        // 引き継ぐ。ほかの端末の会話も動かしているため、配下も含めて対象から外す。
        var shared = pidToTab.keys.filter { pid in
            guard let bsd = bsdByPid[pid], let args = argsByPid[pid]?.argv,
                  bsd.pbi_ppid == 1 || bsd.e_tdev == 0 || bsd.e_tdev == UInt32.max,
                  let path = args.first else { return false }
            switch (path as NSString).lastPathComponent {
            case "agy", "antigravity":
                guard let index = args.firstIndex(of: "server") else { return false }
                return args.indices.last == index || args[index + 1] == "run"
            case "codex":
                // 補助処理が枠の中で起動する app-server は、その枠のものとして残す。
                return args.count > 2 && args[1] == "app-server" &&
                    (args[2] == "daemon" || args.contains("--managed-daemon"))
            default:
                return false
            }
        }
        while let pid = shared.popLast() {
            pidToTab.removeValue(forKey: pid)
            shared.append(contentsOf: childrenByParent[pid] ?? [])
        }

        // Build ProcessRecords only for PIDs belonging to our tabs.
        var recordsByTab: [UUID: [ProcessRecord]] = [:]
        var footprintByTab: [UUID: UInt64] = [:]
        var cpuDeltaNsByTab: [UUID: UInt64] = [:]
        var nextCpuNs: [ProcCacheKey: UInt64] = [:]

        for (pid, tabID) in pidToTab {
            guard let bsd = bsdByPid[pid], let info = argsByPid[pid] else { continue }
            let key = ProcCacheKey(bsd)
            let usage = Self.footprintAndCpu(of: pid, numer: timebaseNumer, denom: timebaseDenom)
            guard let current = Self.processInfo(pid), current.pbi_uid == myUid,
                  current.e_tdev == bsd.e_tdev, ProcCacheKey(current) == key else { continue }
            let fp = usage?.footprint ?? 0
            let cpuNs = usage?.cpuNs ?? 0
            let comm = withUnsafeBytes(of: bsd.pbi_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let rec = ProcessRecord(
                pid: pid,
                ppid: Int32(bsd.pbi_ppid),
                pgid: Int32(bsd.pbi_pgid),
                foregroundGroup: pid_t(bitPattern: bsd.e_tpgid),
                tdev: bsd.e_tdev,
                status: current.pbi_status,
                startSec: bsd.pbi_start_tvsec,
                startUsec: bsd.pbi_start_tvusec,
                footprintBytes: fp,
                cpuTimeNs: cpuNs,
                comm: comm,
                argv: info.argv,
                tabIDTag: info.tabIDTag,
                codexThreadID: info.codexThreadID,
                claudeSessionID: info.claudeSessionID,
                antigravityConversationID: info.antigravityConversationID,
                openCodeSessionID: info.openCodeSessionID
            )
            recordsByTab[tabID, default: []].append(rec)
            footprintByTab[tabID, default: 0] += fp
            // 終了した処理の累計時間で、生きている処理の負荷が相殺されないよう個別に差を取る。
            if let usage {
                if let previous = lastCpuNs[key], usage.cpuNs >= previous {
                    cpuDeltaNsByTab[tabID, default: 0] += usage.cpuNs - previous
                }
                nextCpuNs[key] = usage.cpuNs
            }
        }

        var perTab: [UUID: TabProcessMetrics] = [:]
        for tab in tabs {
            let id = tab.id
            let totalFp = footprintByTab[id] ?? 0
            let deltaSec = Double(cpuDeltaNsByTab[id] ?? 0) / 1_000_000_000.0
            let cpuPct = elapsedSec > 0 ? min(999.0, (deltaSec / elapsedSec) * 100.0) : 0
            let procs = (recordsByTab[id] ?? []).sorted { $0.pid < $1.pid }
            perTab[id] = TabProcessMetrics(totalFootprintBytes: totalFp, cpuPercent: cpuPct, processes: procs)
        }
        if updateCPU {
            lastCpuNs = nextCpuNs
            lastSampleTime = now
        }

        return Snapshot(
            appFootprintBytes: appFootprint,
            systemPressure: pressure,
            physicalMemoryBytes: physMem,
            perTab: perTab
        )
    }

    // MARK: - 休眠・終了と一時停止

    /// 枠を閉じるときと休眠するときに限り、終了を受け付けた処理だけを再確認する。
    public static func terminateAll(_ records: [ProcessRecord]) {
        // シェルを先に閉じると、子処理が端末を失い、終了前の照合ができなくなる。
        let ordered = records.sorted { !isLoginShell($0) && isLoginShell($1) }
        let targets = ordered.filter { signal($0, SIGTERM) }
        resumeTabProcesses(targets)
        guard !targets.isEmpty else { return }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            for record in targets {
                _ = signal(record, SIGKILL)
            }
        }
    }

    /// 既に手動停止していた処理は含めず、アプリが停止できた処理だけを返す。
    public static func freezeTabProcesses(_ records: [ProcessRecord]) -> [ProcessRecord] {
        // 手前の処理だけを止めると、シェルがキー入力を取り戻し、解除後も処理が裏に残る。
        // その処理の終了を待っている親シェルを先に止め、再開時は子から戻す。
        let jobs = records.filter { !$0.isStopped && !isLoginShell($0) }
        let waitingShells = records.filter { shell in
            !shell.isStopped && isLoginShell(shell) && shell.foregroundGroup > 0 &&
                shell.pgid != shell.foregroundGroup && jobs.contains {
                    $0.ppid == shell.pid && $0.tdev == shell.tdev && $0.pgid == shell.foregroundGroup
                }
        }
        var frozen: [ProcessRecord] = []
        for var rec in waitingShells + jobs {
            guard signal(rec, SIGSTOP) else { continue }
            rec.frozenByMonitor = true
            frozen.append(rec)
        }
        let parents = Set(frozen.filter { !isLoginShell($0) }.map(\.ppid))
        frozen.removeAll { shell in
            guard isLoginShell(shell), !parents.contains(shell.pid) else { return false }
            _ = signal(shell, SIGCONT)
            return true
        }
        return frozen
    }

    public static func resumeTabProcesses(_ records: [ProcessRecord]) {
        let ordered = records.sorted { !isLoginShell($0) && isLoginShell($1) }
        for rec in ordered where rec.frozenByMonitor {
            _ = signal(rec, SIGCONT)
        }
    }

    /// 遅延した強制終了も含め、番号が再利用された処理や、別の枠へ移った処理を操作しない。
    private static func signal(_ rec: ProcessRecord, _ number: Int32) -> Bool {
        let info = readProcArgsAndTabTag(pid: rec.pid)
        guard !info.argv.isEmpty, info.argv.first == rec.argv.first, info.tabIDTag == rec.tabIDTag,
              let bsd = processInfo(rec.pid), bsd.pbi_uid == getuid(),
              bsd.pbi_start_tvsec == rec.startSec, bsd.pbi_start_tvusec == rec.startUsec else { return false }
        if bsd.e_tdev != rec.tdev {
            // 閉じた端末を失った場合も、終了要求済みで枠の識別子が一致する処理だけに限る。
            guard number == SIGKILL, rec.tabIDTag != nil,
                  bsd.e_tdev == 0 || bsd.e_tdev == UInt32.max else { return false }
        }
        if number == SIGSTOP && bsd.pbi_status == UInt32(SSTOP) { return false }
        if number == SIGCONT && bsd.pbi_status != UInt32(SSTOP) { return false }
        return Darwin.kill(rec.pid, number) == 0
    }

    public static func isLoginShell(_ rec: ProcessRecord) -> Bool {
        guard !rec.argv.isEmpty else { return false }
        let name = rec.executableName.trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased()
        // 短い引数でも、コマンドやスクリプトを実行しているシェルは稼働中の処理に数える。
        return ["zsh", "bash", "fish", "sh", "tcsh", "nu"].contains(name)
            && rec.argv.dropFirst().allSatisfy { ["-l", "-i", "-il", "-li", "--login"].contains($0) }
    }

    /// Reads the current working directory of `pid` via `PROC_PIDVNODEPATHINFO`.
    public static func workingDirectory(of pid: pid_t) -> String? {
        var vnode = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, size) == size else { return nil }
        let path = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    // MARK: - Low-level Darwin Helpers

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1, pid != getpid() else { return nil }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size,
              bsd.pbi_pid == UInt32(pid),
              bsd.pbi_status != UInt32(SZOMB) else { return nil }
        return bsd
    }

    private static func deviceID(forTTY path: String) -> UInt32? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, st.st_rdev != 0 else { return nil }
        return UInt32(bitPattern: st.st_rdev)
    }

    private static func footprintAndCpu(of pid: pid_t, numer: UInt64, denom: UInt64) -> (footprint: UInt64, cpuNs: UInt64)? {
        var ri = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &ri) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard rc == 0 else { return nil }
        let ticks = ri.ri_user_time &+ ri.ri_system_time
        let cpuNs = (ticks / denom) * numer + ((ticks % denom) * numer) / denom
        return (ri.ri_phys_footprint, cpuNs)
    }

    public static func currentMemoryPressure() -> SystemMemoryPressure {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            if level >= 4 { return .critical }
            if level >= 2 { return .warning }
        }
        return .normal
    }

    static func arguments(of pid: pid_t) -> [String] {
        readProcArgsAndTabTag(pid: pid, includeEnvironment: false).argv
    }

    private static func readProcArgsAndTabTag(pid: pid_t, includeEnvironment: Bool = true) -> CachedArgs {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return CachedArgs(argv: [], tabIDTag: nil)
        }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0,
              size <= buf.count, size > MemoryLayout<Int32>.size else {
            return CachedArgs(argv: [], tabIDTag: nil)
        }
        let argc: Int32 = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, Int(argc) <= size else { return CachedArgs(argv: [], tabIDTag: nil) }

        var i = MemoryLayout<Int32>.size
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }

        var argv: [String] = []
        argv.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard i < size else { return CachedArgs(argv: [], tabIDTag: nil) }
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            argv.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }

        guard includeEnvironment else { return CachedArgs(argv: argv, tabIDTag: nil) }
        // 対話の復元に使う識別子だけを読み、ほかの環境変数の値は保持しない。
        var tabTag: String?
        var codexID: String?
        var claudeID: String?
        var rootID: String?
        var conversationID: String?
        var openCodeID: String?
        while i < size {
            while i < size && buf[i] == 0 { i += 1 }
            guard i < size else { break }
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            let entry = buf[start..<i]
            func value(_ prefix: String) -> String? {
                guard entry.starts(with: prefix.utf8) else { return nil }
                return String(decoding: entry.dropFirst(prefix.utf8.count), as: UTF8.self)
            }
            if let tag = value("AI_TERMINAL_TAB_ID=") {
                tabTag = tag
            } else if let id = value("CODEX_THREAD_ID="), UUID(uuidString: id) != nil {
                codexID = id
            } else if let id = value("CLAUDE_CODE_SESSION_ID="), UUID(uuidString: id) != nil {
                claudeID = id
            } else if let id = value("ANTIGRAVITY_ROOT_CONVERSATION_ID="), UUID(uuidString: id) != nil {
                rootID = id
            } else if let id = value("ANTIGRAVITY_CONVERSATION_ID="), UUID(uuidString: id) != nil {
                conversationID = id
            } else if let id = value("OPENCODE_SESSION_ID="), id.hasPrefix("ses_"), id.count > 4,
                      id.dropFirst(4).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                openCodeID = id
            }
            i += 1
        }
        return CachedArgs(argv: argv, tabIDTag: tabTag, codexThreadID: codexID,
                          claudeSessionID: claudeID, antigravityConversationID: rootID ?? conversationID,
                          openCodeSessionID: openCodeID)
    }
}

public enum MemoryFormatter {
    public static func format(_ bytes: UInt64) -> String {
        if bytes == 0 { return "0 MB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        } else if mb >= 100.0 {
            return String(format: "%.0f MB", mb)
        } else {
            return String(format: "%.1f MB", mb)
        }
    }
}

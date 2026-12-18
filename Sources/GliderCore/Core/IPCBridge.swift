import Darwin
import Foundation

public enum IPCBridgeError: Error, LocalizedError, Sendable {
    case socketPathTooLong
    case unsafeSocketDirectory
    case lockFailed(Int32)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case connectFailed(Int32)
    case unauthorizedPeer
    case writeFailed(Int32)
    case readFailed(Int32)
    case frameTooLarge(Int)
    case closed

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong: return "IPC socket path exceeds sun_path limit"
        case .unsafeSocketDirectory: return "IPC socket directory failed ownership or symlink check"
        case .lockFailed(let e): return "IPC startup lock failed: errno \(e)"
        case .socketCreationFailed(let e): return "socket() failed: errno \(e)"
        case .bindFailed(let e): return "bind() failed: errno \(e)"
        case .listenFailed(let e): return "listen() failed: errno \(e)"
        case .connectFailed(let e): return "connect() failed: errno \(e)"
        case .unauthorizedPeer: return "IPC peer binary identity mismatch"
        case .writeFailed(let e): return "write() failed: errno \(e)"
        case .readFailed(let e): return "read() failed: errno \(e)"
        case .frameTooLarge(let n): return "IPC frame too large: \(n) bytes"
        case .closed: return "IPC connection closed"
        }
    }
}

public struct IPCConnectionContext: Sendable, Equatable {
    public let clientID: String
    public let peerPID: pid_t
    public let parentPID: pid_t
    public let parentStartEpoch: Int
    public let parentPath: String

    public init(
        clientID: String,
        peerPID: pid_t,
        parentPID: pid_t,
        parentStartEpoch: Int,
        parentPath: String
    ) {
        self.clientID = clientID
        self.peerPID = peerPID
        self.parentPID = parentPID
        self.parentStartEpoch = parentStartEpoch
        self.parentPath = parentPath
    }
}

public enum IPCProcessIdentity {
    private static let solLocal: Int32 = 0
    private static let localPeerPIDOption: Int32 = 0x002
    private static let maxProcPathBytes = 4096

    public static func peerPID(forSocketFD fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard Darwin.getsockopt(fd, solLocal, localPeerPIDOption, &pid, &len) == 0,
              pid > 0 else {
            return nil
        }
        return pid
    }

    public static func executablePath(forPID pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: maxProcPathBytes)
        let n = Darwin.proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        let bytes = buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).standardizedFileURL.path
    }

    public static func parentInfo(forPID pid: pid_t) -> (ppid: pid_t, startEpoch: Int) {
        guard pid > 0 else { return (0, 0) }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard Darwin.sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else {
            return (0, 0)
        }
        let ppid = info.kp_eproc.e_ppid
        guard ppid > 0 else { return (0, 0) }
        var parentInfo = kinfo_proc()
        var parentSize = MemoryLayout<kinfo_proc>.size
        var parentMib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, ppid]
        let startSec: Int
        if Darwin.sysctl(&parentMib, 4, &parentInfo, &parentSize, nil, 0) == 0, parentSize > 0 {
            startSec = Int(parentInfo.kp_proc.p_starttime.tv_sec)
        } else {
            startSec = 0
        }
        return (ppid, startSec)
    }

    public static func childPIDs(of parentPID: pid_t) -> [pid_t] {
        guard parentPID > 0 else { return [] }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var byteSize: Int = 0
        guard Darwin.sysctl(&mib, 4, nil, &byteSize, nil, 0) == 0, byteSize > 0 else {
            return []
        }
        let count = (byteSize / MemoryLayout<kinfo_proc>.stride) + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        var actualSize = count * MemoryLayout<kinfo_proc>.stride
        guard Darwin.sysctl(&mib, 4, &procs, &actualSize, nil, 0) == 0 else {
            return []
        }
        let actualCount = actualSize / MemoryLayout<kinfo_proc>.stride
        var children: [pid_t] = []
        for idx in 0..<actualCount {
            let p = procs[idx]
            if p.kp_eproc.e_ppid == parentPID && p.kp_proc.p_pid > 0 {
                children.append(p.kp_proc.p_pid)
            }
        }
        return children
    }

    public static func verifySameUserAndExecutable(fd: Int32) -> (ok: Bool, peerPID: pid_t) {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(fd, &peerUID, &peerGID) == 0,
              peerUID == Darwin.geteuid(),
              let peerPID = peerPID(forSocketFD: fd) else {
            return (false, 0)
        }
        let ownPID = Darwin.getpid()
        if peerPID == ownPID {
            return (true, peerPID)
        }
        guard let ownExec = executablePath(forPID: ownPID),
              let peerExec = executablePath(forPID: peerPID),
              ownExec == peerExec else {
            return (false, peerPID)
        }
        return (true, peerPID)
    }
}

public enum IPCPaths {
    public static func defaultSocketPath() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("Glider", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir.appendingPathComponent("ipc.sock").path
    }

    public static func validateParentDirectory(of socketPath: String) -> Bool {
        let dirPath = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        var lst = Darwin.stat()
        guard Darwin.lstat(dirPath, &lst) == 0 else { return false }
        let ltype = lst.st_mode & S_IFMT
        var st = lst
        if ltype == S_IFLNK {
            // Only permit root-owned OS symlinks (such as /tmp -> private/tmp on macOS); reject user symlinks.
            guard lst.st_uid == 0 else { return false }
            let dfd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY)
            guard dfd >= 0 else { return false }
            defer { Darwin.close(dfd) }
            guard Darwin.fstat(dfd, &st) == 0 else { return false }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        if st.st_uid == 0 && (st.st_mode & S_ISVTX) != 0 {
            return true
        }
        return st.st_uid == Darwin.geteuid() && (st.st_mode & 0o022) == 0
    }
}

public enum IPCFraming {
    public static let maxFrameBytes = 32 * 1024 * 1024
    private static let readChunkSize = 64 * 1024

    public static func applyTimeouts(fd: Int32, readSeconds: Int = 60, readUsec: Int32 = 0, writeSeconds: Int = 15) {
        var rtv = timeval(tv_sec: readSeconds, tv_usec: readUsec)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        var wtv = timeval(tv_sec: writeSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wtv, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func writeFrame(fd: Int32, payload: Data) throws {
        guard payload.count <= maxFrameBytes else {
            throw IPCBridgeError.frameTooLarge(payload.count)
        }
        var lenBE = UInt32(payload.count).bigEndian
        let header = withUnsafeBytes(of: &lenBE) { Data($0) }
        try writeAll(fd: fd, data: header)
        if !payload.isEmpty {
            try writeAll(fd: fd, data: payload)
        }
    }

    public static func readFrame(fd: Int32, maxBytes: Int = maxFrameBytes, totalTimeoutSeconds: Double? = 120.0) throws -> Data {
        let deadline = totalTimeoutSeconds.map { ProcessInfo.processInfo.systemUptime + $0 }
        let header = try readExact(fd: fd, count: 4, deadline: deadline)
        let length = header.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
        }
        let byteCount = Int(length)
        guard byteCount <= maxBytes else {
            throw IPCBridgeError.frameTooLarge(byteCount)
        }
        if byteCount == 0 { return Data() }
        return try readExact(fd: fd, count: byteCount, deadline: deadline)
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw IPCBridgeError.writeFailed(errno)
                }
                if n == 0 { throw IPCBridgeError.closed }
                offset += n
            }
        }
    }

    // Read in 64 KB chunks using poll() deadlines so unverified headers never pre-allocate 32 MB and closed peers never trigger setsockopt EINVAL.
    private static func readExact(fd: Int32, count: Int, deadline: TimeInterval? = nil) throws -> Data {
        var result = Data()
        result.reserveCapacity(min(count, readChunkSize))
        var scratch = [UInt8](repeating: 0, count: min(count, readChunkSize))
        var remaining = count

        while remaining > 0 {
            if let deadline {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                if left <= 0 { throw IPCBridgeError.readFailed(ETIMEDOUT) }
                let timeoutMs = Int32(min(max(1, Int(ceil(left * 1000.0))), 60_000))
                var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let prc = Darwin.poll(&pfd, 1, timeoutMs)
                if prc == 0 {
                    throw IPCBridgeError.readFailed(ETIMEDOUT)
                }
                if prc < 0 {
                    if errno == EINTR { continue }
                    throw IPCBridgeError.readFailed(errno)
                }
            }
            let toRead = min(remaining, scratch.count)
            let n = scratch.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, toRead)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw IPCBridgeError.readFailed(errno)
            }
            if n == 0 { throw IPCBridgeError.closed }
            result.append(contentsOf: scratch.prefix(n))
            remaining -= n
        }
        return result
    }
}

/// Authenticated same-binary Unix domain socket server letting thin `--mcp` proxies drive the running GUI app.
public final class IPCServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async -> Data?
    public typealias ContextualHandler = @Sendable (Data, IPCConnectionContext) async -> Data?

    private let socketPath: String
    private let contextualHandler: ContextualHandler
    private let onClientDisconnected: (@Sendable (IPCConnectionContext) -> Void)?
    private let maxClients: Int
    private let priorityOverflowSlots = 16
    private let handlerTimeoutSeconds: Double
    private let enforceSameBinaryPeer: Bool
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var ownsSocket = false
    private var activeClientFDs: Set<Int32> = []
    private var priorityClientFDs: Set<Int32> = []
    private var acceptThread: Thread?
    private var isStopped = false

    public convenience init(
        socketPath: String = IPCPaths.defaultSocketPath(),
        maxClients: Int = 32,
        handlerTimeoutSeconds: Double = 180.0,
        enforceSameBinaryPeer: Bool = true,
        handler: @escaping Handler
    ) {
        self.init(
            socketPath: socketPath,
            maxClients: maxClients,
            handlerTimeoutSeconds: handlerTimeoutSeconds,
            enforceSameBinaryPeer: enforceSameBinaryPeer,
            onClientDisconnected: nil,
            contextualHandler: { data, _ in await handler(data) }
        )
    }

    public init(
        socketPath: String = IPCPaths.defaultSocketPath(),
        maxClients: Int = 32,
        handlerTimeoutSeconds: Double = 180.0,
        enforceSameBinaryPeer: Bool = true,
        onClientDisconnected: (@Sendable (IPCConnectionContext) -> Void)? = nil,
        contextualHandler: @escaping ContextualHandler
    ) {
        self.socketPath = socketPath
        self.maxClients = max(1, maxClients)
        self.handlerTimeoutSeconds = max(1.0, handlerTimeoutSeconds)
        self.enforceSameBinaryPeer = enforceSameBinaryPeer
        self.onClientDisconnected = onClientDisconnected
        self.contextualHandler = contextualHandler
    }

    public func start() throws {
        guard IPCPaths.validateParentDirectory(of: socketPath) else {
            throw IPCBridgeError.unsafeSocketDirectory
        }
        let lockPath = socketPath + ".lock"
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else {
            throw IPCBridgeError.lockFailed(errno)
        }
        var fl = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        while Darwin.fcntl(lockFD, F_SETLKW, &fl) != 0 {
            if errno == EINTR { continue }
            let err = errno
            Darwin.close(lockFD)
            throw IPCBridgeError.lockFailed(err)
        }
        defer {
            var ul = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_UNLCK), l_whence: Int16(SEEK_SET))
            _ = Darwin.fcntl(lockFD, F_SETLK, &ul)
            Darwin.close(lockFD)
        }

        if IPCClient.isServerAlive(socketPath: socketPath, enforceSameBinaryPeer: enforceSameBinaryPeer) {
            return
        }
        try Self.safeUnlinkSocketIfPresent(at: socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCBridgeError.socketCreationFailed(errno) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw IPCBridgeError.socketPathTooLong
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (i, byte) in pathBytes.enumerated() {
                    dst[i] = byte
                }
            }
        }

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindOK == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCBridgeError.bindFailed(err)
        }
        Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            try? Self.safeUnlinkSocketIfPresent(at: socketPath)
            throw IPCBridgeError.listenFailed(err)
        }

        lock.withLock {
            listenFD = fd
            ownsSocket = true
            isStopped = false
        }

        let thread = Thread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        thread.name = "dev.rohit.Glider.ipc"
        lock.withLock { acceptThread = thread }
        thread.start()
    }

    private static func safeUnlinkSocketIfPresent(at path: String) throws {
        var st = Darwin.stat()
        if Darwin.lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw IPCBridgeError.bindFailed(EEXIST)
            }
            Darwin.unlink(path)
        }
    }

    public func stop() {
        let (fd, shouldUnlink, clients): (Int32, Bool, [Int32]) = lock.withLock {
            isStopped = true
            let current = listenFD
            let owned = ownsSocket
            let clientList = Array(activeClientFDs) + Array(priorityClientFDs)
            listenFD = -1
            ownsSocket = false
            activeClientFDs.removeAll()
            priorityClientFDs.removeAll()
            return (current, owned, clientList)
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        for cfd in clients {
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
        if shouldUnlink {
            try? Self.safeUnlinkSocketIfPresent(at: socketPath)
        }
    }

    /// Only admit true stop-only or close frames through emergency overflow slots; reject frames carrying actions.
    public static func isEmergencyControlFrame(_ data: Data) -> Bool {
        guard let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (req["method"] as? String) == "tools/call",
              let params = req["params"] as? [String: Any],
              let name = params["name"] as? String else {
            return false
        }
        if name == "glider_close" { return true }
        if name == "glider_act",
           let args = params["arguments"] as? [String: Any],
           (args["stop"] as? Bool) == true {
            let actions = args["actions"] as? [Any]
            return actions == nil || actions?.isEmpty == true
        }
        return false
    }

    private static func isClientDisconnected(fd: Int32) -> Bool {
        var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        guard rc > 0 else { return false }
        if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
            return true
        }
        if (pfd.revents & Int16(POLLHUP)) != 0 {
            return true
        }
        if (pfd.revents & Int16(POLLIN)) != 0 {
            var byte: UInt8 = 0
            let peek = Darwin.recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if peek == 0 { return true }
        }
        return false
    }

    private func runBoundedHandler(
        request: Data,
        context: IPCConnectionContext,
        clientFD: Int32,
        timeoutSeconds: Double,
        monitorDisconnect: Bool
    ) -> (reply: Data?, disconnected: Bool) {
        let box = IPCResponseBox()
        let sem = DispatchSemaphore(value: 0)
        let requestHandler = contextualHandler
        let task = Task {
            let resp = await requestHandler(request, context)
            box.set(resp)
            sem.signal()
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        var disconnected = false
        while true {
            if sem.wait(timeout: .now() + 0.05) == .success {
                break
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                task.cancel()
                disconnected = true
                break
            }
            if monitorDisconnect && Self.isClientDisconnected(fd: clientFD) {
                task.cancel()
                disconnected = true
                break
            }
        }
        return (box.get(), disconnected)
    }

    private func acceptLoop(listenFD: Int32) {
        let ownUID = Darwin.geteuid()
        while true {
            let stopped = lock.withLock { isStopped }
            if stopped { break }

            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            let peerPID: pid_t
            if enforceSameBinaryPeer {
                let auth = IPCProcessIdentity.verifySameUserAndExecutable(fd: clientFD)
                guard auth.ok else {
                    Darwin.close(clientFD)
                    continue
                }
                peerPID = auth.peerPID
            } else {
                var peerUID: uid_t = 0
                var peerGID: gid_t = 0
                guard Darwin.getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == ownUID else {
                    Darwin.close(clientFD)
                    continue
                }
                peerPID = IPCProcessIdentity.peerPID(forSocketFD: clientFD) ?? 0
            }

            let parent = IPCProcessIdentity.parentInfo(forPID: peerPID)
            let parentPath = IPCProcessIdentity.executablePath(forPID: parent.ppid) ?? ""
            let connCtx = IPCConnectionContext(
                clientID: "ipc_\(peerPID)_\(UUID().uuidString.prefix(8))",
                peerPID: peerPID,
                parentPID: parent.ppid,
                parentStartEpoch: parent.startEpoch,
                parentPath: parentPath
            )

            enum SlotKind { case regular, priorityOnly, rejected }
            let slot: SlotKind = lock.withLock {
                if isStopped { return .rejected }
                if activeClientFDs.count < maxClients {
                    activeClientFDs.insert(clientFD)
                    return .regular
                }
                if priorityClientFDs.count < priorityOverflowSlots {
                    priorityClientFDs.insert(clientFD)
                    return .priorityOnly
                }
                return .rejected
            }
            if slot == .rejected {
                Darwin.close(clientFD)
                continue
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            if slot == .priorityOnly {
                IPCFraming.applyTimeouts(fd: clientFD, readSeconds: 0, readUsec: 250_000, writeSeconds: 5)
            } else {
                IPCFraming.applyTimeouts(fd: clientFD, readSeconds: 90, writeSeconds: 15)
            }

            let timeoutSecs = handlerTimeoutSeconds
            let disconnectCallback = onClientDisconnected
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    let removed: Bool = self?.lock.withLock {
                        if slot == .priorityOnly {
                            return self?.priorityClientFDs.remove(clientFD) != nil
                        }
                        return self?.activeClientFDs.remove(clientFD) != nil
                    } ?? true
                    if removed {
                        Darwin.close(clientFD)
                    }
                    disconnectCallback?(connCtx)
                }
                guard let self else { return }
                if slot == .priorityOnly {
                    guard let request = try? IPCFraming.readFrame(fd: clientFD, maxBytes: 64 * 1024, totalTimeoutSeconds: 0.25),
                          Self.isEmergencyControlFrame(request) else {
                        return
                    }
                    let outcome = self.runBoundedHandler(
                        request: request,
                        context: connCtx,
                        clientFD: clientFD,
                        timeoutSeconds: 10.0,
                        monitorDisconnect: false
                    )
                    if !outcome.disconnected {
                        _ = try? IPCFraming.writeFrame(fd: clientFD, payload: outcome.reply ?? Data())
                    }
                    return
                }
                while true {
                    guard let request = try? IPCFraming.readFrame(fd: clientFD, totalTimeoutSeconds: 120.0) else { break }
                    let outcome = self.runBoundedHandler(
                        request: request,
                        context: connCtx,
                        clientFD: clientFD,
                        timeoutSeconds: timeoutSecs,
                        monitorDisconnect: true
                    )
                    if outcome.disconnected { break }
                    let payload = outcome.reply ?? Data()
                    if (try? IPCFraming.writeFrame(fd: clientFD, payload: payload)) == nil {
                        break
                    }
                }
            }
        }
    }
}

public final class IPCClient: @unchecked Sendable {
    private let socketPath: String
    private let readTimeoutSeconds: Int
    private let enforceSameBinaryPeer: Bool
    private let ioLock = NSLock()
    private let fdLock = NSLock()
    private var fd: Int32 = -1

    public init(
        socketPath: String = IPCPaths.defaultSocketPath(),
        readTimeoutSeconds: Int = 90,
        enforceSameBinaryPeer: Bool = true
    ) {
        self.socketPath = socketPath
        self.readTimeoutSeconds = readTimeoutSeconds
        self.enforceSameBinaryPeer = enforceSameBinaryPeer
    }

    public static func isServerAlive(
        socketPath: String = IPCPaths.defaultSocketPath(),
        enforceSameBinaryPeer: Bool = true
    ) -> Bool {
        guard let testFD = try? openConnection(
            socketPath: socketPath,
            readTimeoutSeconds: 5,
            enforceSameBinaryPeer: enforceSameBinaryPeer
        ) else { return false }
        Darwin.close(testFD)
        return true
    }

    public func send(_ payload: Data) throws -> Data? {
        try ioLock.withLock {
            var activeFD = fdLock.withLock { fd }
            if activeFD < 0 {
                activeFD = try Self.openConnection(
                    socketPath: socketPath,
                    readTimeoutSeconds: readTimeoutSeconds,
                    enforceSameBinaryPeer: enforceSameBinaryPeer
                )
                fdLock.withLock { fd = activeFD }
            }
            do {
                try IPCFraming.writeFrame(fd: activeFD, payload: payload)
                let reply = try IPCFraming.readFrame(fd: activeFD, totalTimeoutSeconds: Double(max(5, readTimeoutSeconds)))
                return reply.isEmpty ? nil : reply
            } catch {
                close()
                throw error
            }
        }
    }

    public func close() {
        let toClose: Int32 = fdLock.withLock {
            let cur = fd
            fd = -1
            return cur
        }
        if toClose >= 0 {
            Darwin.shutdown(toClose, SHUT_RDWR)
            Darwin.close(toClose)
        }
    }

    private static func openConnection(
        socketPath: String,
        readTimeoutSeconds: Int,
        enforceSameBinaryPeer: Bool
    ) throws -> Int32 {
        var st = Darwin.stat()
        if Darwin.lstat(socketPath, &st) == 0 && (st.st_mode & S_IFMT) != S_IFSOCK {
            throw IPCBridgeError.connectFailed(ENOTSOCK)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCBridgeError.socketCreationFailed(errno) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        IPCFraming.applyTimeouts(fd: fd, readSeconds: readTimeoutSeconds, writeSeconds: 15)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw IPCBridgeError.socketPathTooLong
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (i, byte) in pathBytes.enumerated() {
                    dst[i] = byte
                }
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCBridgeError.connectFailed(err)
        }

        if enforceSameBinaryPeer {
            let auth = IPCProcessIdentity.verifySameUserAndExecutable(fd: fd)
            guard auth.ok else {
                Darwin.close(fd)
                throw IPCBridgeError.unauthorizedPeer
            }
        }
        return fd
    }
}

private final class IPCResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func set(_ v: Data?) { lock.withLock { value = v } }
    func get() -> Data? { lock.withLock { value } }
}

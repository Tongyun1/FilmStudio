import Foundation
import CryptoKit

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let support = home.appendingPathComponent("Library/Application Support/电影工坊")
let ports = 8188...8191
func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format:"%02x", $0) }.joined()
}
func sizeText(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
func save<T: Encodable>(_ value: T, to file: URL) throws {
    try JSONEncoder().encode(value).write(to: file, options: .atomic)
    try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
}
func read<T: Decodable>(_ type: T.Type, at file: URL) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: file))
}

struct Settings: Codable, Equatable {
    var linux:LinuxPaths?
    var login:Login?, alias:String?, name:String?
    var host = "", user = "", port = "22", identity = "~/.ssh/id_ed25519"
    var destination = home.appendingPathComponent("Movies/ComfyUI_Shorts").path
    var auto = true, photos = false, audio = false
    var key: String { (identity as NSString).expandingTildeInPath }
    var serverID: String { digest(endpoint+(method == .config ? "#"+(alias ?? "") : "")) }
    var hostFile: URL { support.appendingPathComponent("host-"+serverID) }
    func sshConfig(offset: Int = 10000, remoteHome:String?=nil, socket:String="~/.ssh/filmstudio3-%C") throws -> String {
        guard Self.validName(host), !user.contains(where: \.isWhitespace),
              user.range(of:"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$",options:.regularExpression) != nil,
              let p = UInt16(port), p > 0, String(p)==port,
              method != .config || Self.validName(alias ?? ""),
              method != .key || (key.hasPrefix("/") && !key.contains(where: { $0.isNewline }))
        else { throw Problem("请检查主机名、用户名、SSH 端口和私钥路径。") }
        let remote = remoteHome ?? "/home/"+user
        guard remote.range(of:"^/[a-zA-Z0-9_./-]+$",options:.regularExpression) != nil,
              remote.utf8.count+36 < 108 else { throw Problem("Linux 主目录路径过长或包含不支持的字符") }
        let maps = ports.map { "    LocalForward 127.0.0.1:\($0+offset) 127.0.0.1:\($0)" }
        return """
        Host film-host film-host-comfy
            HostName \(host)
            User \(user)
            Port \(p)
            ControlPath "\(socket)"
            ProxyCommand /usr/bin/false
            BatchMode yes
            StrictHostKeyChecking yes
            HostKeyAlias film-host
            UserKnownHostsFile "\(hostFile.path)"
            GlobalKnownHostsFile /dev/null
            UpdateHostKeys no
            ServerAliveInterval 30
            ServerAliveCountMax 3
            ConnectTimeout 10
        Host film-host-comfy
            ExitOnForwardFailure yes
            LocalForward 127.0.0.1:\(8180+offset) \(remote)/.local/state/comfy-studio/studio-v2.sock
        """ + "\n" + maps.joined(separator:"\n") + "\n"
    }
}

struct GPU: Codable, Identifiable {
    var index: Int, name: String, used_mb: Int, total_mb: Int, util: Int, temp: Int, nvlink: String, idle: Bool
    var reason: String?
    var capability: Double?
    var id: Int { index }
}
struct Studio: Codable, Identifiable {
    var port: Int, status: String, gpus: [Int], count: Int?, live: Bool
    var id: Int { port }
    var ready: Bool { live && status == "就绪" && ports.contains(port) }
    var safe: Bool { ready && count == 0 }
}
struct Snapshot: Codable {
    var gpus: [GPU] = [], instances: [Studio] = [], boot: String?
    func checked() throws -> Self {
        guard Set(gpus.map(\.id)).count == gpus.count, Set(instances.map(\.id)).count == instances.count,
              instances.allSatisfy({ ports.contains($0.port) }),
              gpus.allSatisfy({ (0...255).contains($0.index) && $0.total_mb > 0 }) else {throw Problem("总控台返回的设备或端口异常。")}
        return self
    }
    // 服务器 decides eligibility. Metrics only explain a refusal by the panel.
    func unavailableReason(_ g: GPU) -> String? {
        if let owner = instances.first(where: { $0.live && $0.gpus.contains(g.index) }) {
            return "实例 " + String(owner.port)
        }
        guard !g.idle else { return nil }
        if let reason=g.reason, !reason.isEmpty {return reason}
        if g.util > 0 { return "计算中" }
        if g.used_mb >= 500 { return "显存占用" }
        return "不可用"
    }
    func available(_ g: GPU) -> Bool { unavailableReason(g) == nil }
}
struct Clip: Codable, Identifiable, Equatable {
    let rel: String, bytes: Int64, mtime_ns: String, ready: Bool
    var id: String { digest("\(rel)\0\(bytes)\0\(mtime_ns)") }
    var file: String { (rel as NSString).lastPathComponent }
    var ext: String { (rel as NSString).pathExtension.lowercased() }
    static let video = ["mp4","mov","mkv","webm"]
    static let photo = ["png","jpg","jpeg","webp"]
    static let sound = ["wav","mp3","flac","m4a","ogg"]
    var valid: Bool {
        bytes >= 0 && bytes < (1<<52) && Int64(mtime_ns) != nil &&
        rel.utf8.count < 1024 && !rel.hasPrefix("-") && !rel.hasPrefix(".") &&
        !rel.contains("\\") && !rel.contains(":") && rel.rangeOfCharacter(from:.controlCharacters) == nil &&
        rel.components(separatedBy:"/").allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255 } &&
        (Self.video + Self.photo + Self.sound).contains(ext)
    }
    func included(_ s: Settings) -> Bool {
        Self.video.contains(ext) || (s.photos && Self.photo.contains(ext)) || (s.audio && Self.sound.contains(ext))
    }
}
struct Inventory: Codable {
    var baseline: Set<String>?
    var pending: [Clip] = []
    var manual = Set<String>()
    var completed = [String:String]()
    var failures = [String:String]()
    var last: Date?
    var inFlight: String?
    var boot: String?
    mutating func discover(_ clips: [Clip], settings: Settings) {
        let ready = clips.filter { $0.valid && $0.ready }
        if baseline == nil { baseline = Set(ready.map(\.id)) }
        let ids = Set(ready.map(\.id))
        pending.removeAll { !ids.contains($0.id) }
        manual.formIntersection(ids)
        failures = failures.filter { ids.contains($0.key) }
        if settings.auto {
            enqueue(ready.filter { $0.included(settings) && baseline?.contains($0.id) == false }, manualRequest:false)
        }
    }
    mutating func enqueue(_ clips: [Clip], manualRequest: Bool = true) {
        var seen = Set(pending.map(\.id))
        for c in clips where c.valid && c.ready && completed[c.id] == nil {
            if manualRequest { manual.insert(c.id); failures[c.id] = nil }
            if seen.insert(c.id).inserted { pending.append(c) }
        }
    }
    mutating func forget(_ clip:Clip) {
        completed[clip.id]=nil
        pending.removeAll{$0.id==clip.id}
        manual.remove(clip.id)
        failures[clip.id]=nil
        baseline?.remove(clip.id)
    }
    mutating func finish(_ clip: Clip, path: String) {
        completed[clip.id] = path
        pending.removeAll { $0.id == clip.id }
        failures[clip.id] = nil
        manual.remove(clip.id)
        last = Date()
    }
}

struct Transfer {
    let root: URL, staging: URL, list: URL, part: URL, clip: Clip
    // Only create descendants one component at a time. Refuse both dangling and live symlinks.
    static func directory(_ root: URL, _ parts: [String]) throws -> URL {
        var dir = root
        for name in parts {
            dir.appendPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath:dir.path)) != nil { throw Problem("目标路径包含符号链接") }
            if !fm.fileExists(atPath:dir.path) {
                try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            }
            guard try fm.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory else {throw Problem("目标文件夹不可用")}
        }
        return dir
    }
    init(_ c: Clip, destination: String, serverID:String = "local") throws {
        guard c.valid, c.ready, destination.hasPrefix("/") else { throw Problem("文件路径或状态无效") }
        clip = c
        try fm.createDirectory(atPath:destination,withIntermediateDirectories:true)
        root = URL(fileURLWithPath:destination).resolvingSymlinksInPath()
        let cloud=home.appendingPathComponent("Library/CloudStorage").path+"/"
        // OneDrive must never sync rsync's list, probe or partially written video.
        if root.path.hasPrefix(cloud) {
            staging = try Self.directory(support, ["Transfers",serverID,c.id])
        } else {
            staging = try Self.directory(root, [".filmstudio-transfer",serverID,c.id])
        }
        list = staging.appendingPathComponent(".list")
        let folder = try Self.directory(staging, Array(c.rel.components(separatedBy:"/").dropLast()))
        part = folder.appendingPathComponent(c.file)
        if (try? fm.destinationOfSymbolicLink(atPath:part.path)) != nil { throw Problem("临时文件路径无效") }
        if fm.fileExists(atPath:part.path) {
            let a = try fm.attributesOfItem(atPath:part.path)
            guard a[.type] as? FileAttributeType == .typeRegular, (a[.referenceCount] as? NSNumber)?.intValue == 1 else {throw Problem("临时文件异常")}
        }
        let free = try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        guard Int64(free) > c.bytes - received + 100_000_000 else { throw Problem("磁盘空间不足，请清理空间或更改素材目录。") }
        try Data((c.rel + "\0").utf8).write(to:list,options:.atomic)
    }
    var received: Int64 { ((try? fm.attributesOfItem(atPath:part.path)[.size]) as? NSNumber)?.int64Value ?? 0 }
    var arguments: [String] {
        ["-t","--from0","--files-from="+list.path,"--partial","--inplace","--ignore-times","--timeout=90","-e","film-ssh","film-host:.local/share/filmstudio/data/output/", staging.path+"/"]
    }
    func publish(verified: Clip?) throws -> URL {
        guard verified == clip, received == clip.bytes,
              try fm.attributesOfItem(atPath:part.path)[.type] as? FileAttributeType == .typeRegular
        else {throw Problem("源文件版本或大小已变化，等待重新扫描。")}
        let dir = try Self.directory(root,Array(clip.rel.components(separatedBy:"/").dropLast()))
        var target = dir.appendingPathComponent(clip.file)
        for n in 1...1000 {
            if renamex_np(part.path,target.path,UInt32(RENAME_EXCL)) == 0 {
                try? fm.removeItem(at:list)
                var empty = part.deletingLastPathComponent()
                while empty.path.hasPrefix(staging.path) && rmdir(empty.path) == 0 {
                    empty.deleteLastPathComponent()
                }
                return target
            }
            guard errno == EEXIST else {throw Problem("无法写入素材目录，请检查权限和磁盘空间。")}
            target = dir.appendingPathComponent((clip.file as NSString).deletingPathExtension+" (\(n))."+clip.ext)
        }
        throw Problem("同名文件过多")
    }
}

func fileDigest(_ url:URL) throws -> String {
    let a=try fm.attributesOfItem(atPath:url.path)
    guard a[.type] as? FileAttributeType == .typeRegular, (a[.referenceCount] as? NSNumber)?.intValue == 1
    else {throw Problem("只处理独立的普通文件。")}
    let stream=try FileHandle(forReadingFrom:url)
    defer {try? stream.close()}
    var hash=SHA256()
    while let data=try stream.read(upToCount:4*1024*1024),!data.isEmpty {hash.update(data:data)}
    return hash.finalize().map{String(format:"%02x",$0)}.joined()
}

import Foundation
import CryptoKit
import AppKit

final class API: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var offset = 10000
    static let base = "http://127.0.0.1:18180"
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration:config,delegate:self,delegateQueue:nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func data(_ path:String, body:[String:Any]? = nil) async throws -> Data {
        var request = URLRequest(url:URL(string:"http://127.0.0.1:\(8180+offset)"+path)!)
        // The server validates its canonical public authority even on a fallback SSH port.
        request.setValue("127.0.0.1:18180", forHTTPHeaderField:"Host")
        request.setValue(Self.base, forHTTPHeaderField:"Origin")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        if path=="/api/trash" {request.timeoutInterval=180}
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        let (bytes,response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let json = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any]
            throw Problem(json?["message"] as? String ?? "\(path.prefix(35)) · HTTP \(code)")
        }
        return bytes
    }
    func healthy() async -> Bool {
        struct Health: Decodable { var service:String;var `protocol`:Int }
        guard let info=try? await JSONDecoder().decode(Health.self,from:data("/health")) else {return false}
        return info.service=="FilmStudio" && info.protocol==2
    }
    func status() async throws -> Snapshot {
        try await JSONDecoder().decode(Snapshot.self,from:data("/api/status")).checked()
    }
    func verify(_ clip:Clip) async throws -> Clip {
        guard clip.valid, clip.ready, let path = clip.rel.addingPercentEncoding(withAllowedCharacters:.alphanumerics) else {
            throw Problem("成片尚未就绪或路径无效。")
        }
        let current = try await JSONDecoder().decode(Clip.self,from:data("/api/verify/"+path))
        guard current == clip else { throw Problem("成片已变化，等待重新对账。") }
        return current
    }
    func trash(_ c:Clip,sha:String) async throws -> String {
        guard c.valid,c.ready,Clip.video.contains(c.ext) else {throw Problem("仅支持删除已导出的视频。")}
        struct Reply:Decodable {let ok:Bool;let message:String}
        let body:[String:Any]=["rel":c.rel,"bytes":c.bytes,"mtime_ns":c.mtime_ns,"sha":sha]
        let reply=try await JSONDecoder().decode(Reply.self,from:data("/api/trash",body:body))
        guard reply.ok else {throw Problem(reply.message)}
        return reply.message
    }
    func exports() async throws -> [Clip] {
        struct Page: Decodable { let items:[Clip]; let next_cursor:String? }
        var found = [Clip](), cursor = "", seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            guard seen.insert(cursor).inserted, seen.count <= 10000 else {throw Problem("清单分页游标异常")}
            var q = URLComponents()
            q.queryItems = [URLQueryItem(name:"limit",value:"200")]
            if !cursor.isEmpty { q.queryItems?.append(URLQueryItem(name:"cursor",value:cursor)) }
            let path = "/api/exports?"+(q.percentEncodedQuery ?? "").replacingOccurrences(of:"+",with:"%2B")
            let page = try await JSONDecoder().decode(Page.self,from:data(path))
            found += page.items.filter(\.valid)
            cursor = page.next_cursor ?? ""
        } while !cursor.isEmpty
        var unique = Set<String>()
        return found.filter { unique.insert($0.id).inserted }.sorted { Int64($0.mtime_ns)! > Int64($1.mtime_ns)! }
    }
}

@MainActor
final class Link {
    private let config = support.appendingPathComponent("studio_config")
    private var tunnel: Process?, agent: Process?
    private var jobs = [UUID:Process]()
    private var agentSocket: String?
    private var stderr = support.appendingPathComponent("tunnel.log")
    var baseArgs:[String] { ["-F",config.path,"-o","BatchMode=yes","-o","LogLevel=ERROR"] }
    private var current = Settings()
    private var offset = 10000
    func configure(_ settings: Settings) throws {
        current = settings
        if let previous = try? String(contentsOf:config,encoding:.utf8) {
            for value in [10000,20000,30000,40000] {
                if previous == (try settings.sshConfig(offset:value)) {offset = value; break}
            }
        }
        let data = try settings.sshConfig(offset:offset)
        try fm.createDirectory(at:support,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:support.path)
        try fm.createDirectory(at:home.appendingPathComponent(".ssh"),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        // Migrate 1.4 only for the same endpoint, never pin the old key to a new server.
        let known = settings.hostFile
        if !fm.fileExists(atPath:known.path),
           let old=try? String(contentsOf:support.appendingPathComponent("ssh_config"),encoding:.utf8),
           ["HostName "+settings.host,"User "+settings.user,"Port "+settings.port].allSatisfy({field in
               old.split(separator:"\n").contains { $0.trimmingCharacters(in:.whitespaces)==field }
           }),
           let pin=try? String(contentsOf:support.appendingPathComponent("known_hosts"),encoding:.utf8),
           let key=Self.keyFromScan(pin) {
            try Self.pin(key,for:settings)
        }
        try data.write(to:config,atomically:true,encoding:.utf8)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:config.path)
    }
    static func keyFromScan(_ raw:String)->String? {
        for line in raw.split(separator:"\n") {
            let parts=line.split(separator:" ")
            guard parts.count>=3,parts[1]=="ssh-ed25519",let key=Data(base64Encoded:String(parts[2])),
                  key.count==51, key.starts(with:Data([0,0,0,11])+Data("ssh-ed25519".utf8)+Data([0,0,0,32])) else {continue}
            return key.base64EncodedString()
        }
        return nil
    }
    static func pin(_ key:String,for settings:Settings) throws {
        try Data(("film-host ssh-ed25519 "+key+"\n").utf8).write(to:settings.hostFile,options:.withoutOverwriting)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:settings.hostFile.path)
    }
    private func verifyIdentity() async throws {
        let s=current
        guard !fm.fileExists(atPath:s.hostFile.path) else {return}
        let scan=try await run("/usr/bin/ssh-keyscan",["-T","8","-p",s.port,"-t","ed25519",s.host])
        try Task.checkCancellation()
        guard s==current,let key=Self.keyFromScan(scan),let data=Data(base64Encoded:key) else {throw Problem("无法识别服务器的 ED25519 主机密钥")}
        let fp=Data(SHA256.hash(data:data)).base64EncodedString().replacingOccurrences(of:"=",with:"")
        let alert=NSAlert()
        alert.messageText="首次连接 "+s.host+":"+s.port
        alert.informativeText="请与服务器管理员核对 ED25519 指纹。确认后将在服务器独立安装电影工坊。\n\nSHA256:"+fp
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"指纹一致，信任并部署")
        guard alert.runModal() == .alertSecondButtonReturn else {throw Problem("已取消主机验证")}
        try Task.checkCancellation()
        try Self.pin(key,for:s)
    }
    private(set) var deferred=false
    var onProgress: ((String)->Void)?
    private func deploy() async throws -> String {
        try await verifyIdentity()
        let remote=try await run("/usr/bin/ssh",baseArgs+["film-host","echo \"$HOME\""])
        _ = try current.sshConfig(remoteHome:remote)
        guard let tar=Bundle.main.url(forResource:"server",withExtension:"tar.gz"),
              let sh=Bundle.main.url(forResource:"bootstrap",withExtension:"sh") else {
            throw Problem("未找到服务端安装包，请使用完整发行版。")
        }
        let bytes=try Data(contentsOf:tar)
        let id=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
        let script=try String(contentsOf:sh,encoding:.utf8).replacingOccurrences(of:"'",with:"'\\''")
        onProgress?("正在检查服务器版本…")
        let monitor=Task {
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(4))
                if Task.isCancelled {return}
                if let msg=try? await run("/usr/bin/ssh",baseArgs+["film-host","cat ~/.local/share/filmstudio/progress"],timeout:10),
                   !msg.hasPrefix("FilmStudio ready"), !Task.isCancelled { onProgress?(String(msg.prefix(48))) }
            }
        }
        defer {monitor.cancel()}
        let reply=try await run("/usr/bin/ssh",baseArgs+["-T","film-host","bash -c '"+script+"' -- "+id],timeout:10800,payload:bytes)
        deferred = reply.hasPrefix("FilmStudio deferred ")
        guard deferred || reply.hasSuffix("FilmStudio ready "+id) else {throw Problem("服务端版本未确认")}
        return remote
    }
    private func process(_ executable:String,_ args:[String],_ file:URL?,ask:Bool=false,input:URL?=nil) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:executable)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        env["PATH"] = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources").path+":/usr/bin:/bin:/usr/sbin:/sbin"
        env["FILM_CONFIG"] = config.path
        env["LC_ALL"] = "C"
        if let agentSocket { env["SSH_AUTH_SOCK"] = agentSocket }
        if ask {
            env["SSH_ASKPASS"] = helpers+"/FilmAsk"
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = "local"
        }
        p.environment = env
        if let input { p.standardInput = try FileHandle(forReadingFrom:input) }
        else { p.standardInput = FileHandle.nullDevice }
        if let file {
            try Data().write(to:file,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            let out = try FileHandle(forWritingTo:file)
            p.standardError = out
            p.standardOutput = out
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        try p.run()
        return p
    }
    func run(_ command:String,_ args:[String],timeout:Double=30,ask:Bool=false,payload:Data?=nil) async throws -> String {
        try Task.checkCancellation()
        let id = UUID(), file = support.appendingPathComponent(id.uuidString+".tmp")
        let stdin = file.appendingPathExtension("in")
        defer {
            jobs[id] = nil
            try? fm.removeItem(at:file)
            if payload != nil {try? fm.removeItem(at:stdin)}
        }
        if let payload {
            try payload.write(to:stdin,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:stdin.path)
        }
        let p = try process(command,args,file,ask:ask,input:payload == nil ? nil : stdin)
        jobs[id] = p
        defer { if p.isRunning { p.terminate() } }
        let until = Date().addingTimeInterval(timeout)
        while p.isRunning {
            if Date() > until {throw Problem("操作超时，请检查内网或 VPN。")}
            try await Task.sleep(for:.milliseconds(100))
        }
        let msg = String(decoding:try Data(contentsOf:file).suffix(payload != nil && p.terminationStatus == 0 ? 16*1024*1024 : 1800),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        guard p.terminationStatus == 0 else {throw Problem(msg.isEmpty ? "进程退出 \(p.terminationStatus)" : msg)}
        return msg
    }
    func unlock(_ s:Settings, remember:Bool) async throws {
        if ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] == nil && agent?.isRunning != true {
            let socket = home.appendingPathComponent(".ssh/film-\(UUID().uuidString)").path
            agent = try process("/usr/bin/ssh-agent",["-D","-a",socket],nil)
            agentSocket = socket
            try await Task.sleep(for:.milliseconds(400))
        }
        _ = try await run("/usr/bin/ssh-add",(remember ? ["--apple-use-keychain"] : [])+[s.key],timeout:180,ask:true)
    }
    func trust() async throws {
        _ = try await run("/usr/bin/ssh",baseArgs+["film-host","hostname"])
    }
    func check() async -> Bool {
        (try? await run("/usr/bin/ssh",baseArgs+["-O","check","film-host-comfy"],timeout:3)) != nil
    }
    static func vacant(_ port:Int) -> Bool {
        let fd = socket(AF_INET,SOCK_STREAM,0)
        guard fd >= 0 else {return false}
        defer { Darwin.close(fd) }
        // Match ssh's listener so a recently closed connection can reuse its port.
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to:&addr) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) {
                Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
    func connect(_ api:API) async throws {
        api.offset = offset
        if await check() {
            // Revalidate the packaged release when taking over a stale tunnel.
            await disconnect()
        }
        let remote=try await deploy()
        try Task.checkCancellation()
        guard let available = [offset,10000,20000,30000,40000].first(where:{shift in
            ([8180]+Array(ports)).allSatisfy { Self.vacant($0+shift) }
        }) else {throw Problem("Address already in use")}
        offset = available
        api.offset = available
        let text = try current.sshConfig(offset:offset,remoteHome:remote)
        try text.write(to:config,atomically:true,encoding:.utf8)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:config.path)
        let p = try process("/usr/bin/ssh",baseArgs+["-M","-N","film-host-comfy"],stderr)
        tunnel = p
        for attempt in 0..<12 {
            try await Task.sleep(for:.milliseconds(350))
            if !p.isRunning {
                throw Problem((try? String(contentsOf:stderr,encoding:.utf8)) ?? "SSH 连接已退出")
            }
            if attempt >= 1, await check(), await api.healthy() { return }
        }
        throw Problem("总控台无响应，请检查服务器的 panel.sock 和 SSH 套接字转发权限。")
    }
    func disconnect() async {
        _ = try? await run("/usr/bin/ssh",baseArgs+["-O","exit","film-host-comfy"],timeout:3)
        if let tunnel, tunnel.isRunning { tunnel.terminate() }
        tunnel = nil
    }
    func shutdown() async {
        for p in jobs.values where p.isRunning { p.terminate() }
        await disconnect()
        if let agent, agent.isRunning { agent.terminate() }
    }
}

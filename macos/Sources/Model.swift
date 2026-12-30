import SwiftUI
import Network
import UserNotifications

@MainActor final class Model: ObservableObject {
    @Published var settings = Settings()
    @Published var state = Snapshot(); @Published var selected = Set<Int>(); @Published var target = 8188
    @Published var online = false; @Published var status = "准备连接"; @Published var issue = ""; @Published var lastOK: Date?
    @Published var clips = [Clip](); @Published var inventory = Inventory(); @Published var transferring: Clip?
    @Published var deleting:String?
    @Published var progress = 0.0; @Published var syncIssue = ""; @Published var busy = false; @Published var scanning = false
    @Published var message = ""; @Published var logs = [String](); @Published var logText = ""
    @Published var showSettings = false; @Published var showLog = false; @Published var verifying = false
    @Published var paused = false; @Published var notice = ""
    let link = Link(), api = API()
    private let monitor = NWPathMonitor()
    private var ticker: Task<Void,Never>?, worker: Task<Void,Never>?, scanner: Task<Void,Never>?
    private var generation = 0, controlBusy = false
    private var previewIDs = Set<String>()
    @Published private(set) var servers=[Settings]()
    @Published var launching=false
    private let serverFile=support.appendingPathComponent("servers.json")
    private let configFile = support.appendingPathComponent("settings.json")
    private var ledger: URL {support.appendingPathComponent(settings.serverID+".json")}
    private var rsyncTool: String?
    private var messageUntil = Date.distantFuture
    private var lastScan = Date.distantPast
    private var ledgerOK = false
    var free: Int64 { Int64((try? URL(fileURLWithPath:settings.destination).deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity) ?? 0) }
    var candidates:[GPU] { state.gpus.filter(state.available).sorted { $0.used_mb < $1.used_mb } }
    var pair: [Int] {
        for g in candidates where g.nvlink.contains("NVLink") {
            let group = candidates.filter { $0.nvlink == g.nvlink }
            if group.count == 2 {return group.map(\.id)}
        }
        return []
    }
    var selectedStudio: Studio? {state.instances.first { $0.port == target }}
    func log(_ t:String) {
        logs.insert(Date.now.formatted(date:.omitted,time:.standard)+"    "+String(t.prefix(1500)),at:0)
        logs = Array(logs.prefix(150))
    }
    @Published var updateVersion = ""
    static let releasesURL = URL(string:"https://github.com/Tongyun1/FilmStudio/releases")!
    static func newer(_ tag:String, than current:String) -> Bool {
        guard tag.range(of:"^v[0-9]+[.][0-9]+[.][0-9]+$",options:.regularExpression) != nil else {return false}
        return String(tag.dropFirst()).compare(current,options:.numeric) == .orderedDescending
    }
    func checkRelease() async {
        struct Release: Decodable {var tag_name:String;var draft,prerelease:Bool}
        let conf=URLSessionConfiguration.ephemeral
        conf.connectionProxyDictionary=[:]
        conf.timeoutIntervalForRequest=8
        let url=URL(string:"https://api.github.com/repos/Tongyun1/FilmStudio/releases/latest")!
        let session=URLSession(configuration:conf)
        defer {session.invalidateAndCancel()}
        guard let (data,reply)=try? await session.data(from:url),
              (reply as? HTTPURLResponse)?.statusCode==200,
              let latest=try? JSONDecoder().decode(Release.self,from:data),
              !latest.draft,!latest.prerelease,
              let version=Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              Self.newer(latest.tag_name,than:version) else {return}
        updateVersion=latest.tag_name
    }
    func boot() {
        Task { await checkRelease() }
        do {
            if fm.fileExists(atPath:configFile.path) { settings = try read(Settings.self,at:configFile) }
            let saved=fm.fileExists(atPath:serverFile.path) ? try read([Settings].self,at:serverFile) : []
            servers=ServerList(saved,active:settings).entries
            link.onProgress = { [weak self] text in self?.status=text }
            guard !settings.host.isEmpty else { status="配置服务器";showSettings=true;return }
            try saveServer(settings)
            try loadInventory()
        } catch { issue = error.localizedDescription; status = "检查设置"; return }
        monitor.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied {
                Task { @MainActor in if let self, self.status == "等待重连" { self.restart() } }
            }
        }
        monitor.start(queue:DispatchQueue(label:"studio.network"))
        restart()
    }
    func loadInventory() throws {
        ledgerOK = false
        inventory = fm.fileExists(atPath:ledger.path) ? try read(Inventory.self,at:ledger) : Inventory()
        ledgerOK = true
    }
    func persist() {
        guard ledgerOK, !settings.host.isEmpty else { return }
        do { try save(inventory,to:ledger) }
        catch { paused = true; syncIssue = "无法写入同步记录 · "+error.localizedDescription }
    }
    var canSwitch:Bool { transferring==nil && deleting==nil && !launching && !controlBusy }
    private func saveServer(_ s:Settings) throws {
        try fm.createDirectory(at:support,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let list=ServerList(servers,active:s).entries
        try save(list,to:serverFile)
        try save(s,to:configFile)
        servers=list
    }
    func forgetServer(_ id:String) throws {
        guard id != settings.serverID else {throw Problem("请先切换至其他服务器。")}
        var list=ServerList(servers,active:settings)
        list.remove(id)
        try save(list.entries,to:serverFile)
        servers=list.entries
    }
    func apply(_ new: Settings) throws {
        _ = try new.sshConfig()
        _ = try new.deploymentPaths()
        guard canSwitch else { throw Problem("请等待同步、删除或部署结束后再切换。") }
        let changed=settings.serverID != new.serverID
        let next=support.appendingPathComponent(new.serverID+".json")
        let initial = changed && fm.fileExists(atPath:next.path) ? try read(Inventory.self,at:next) : Inventory()
        try saveServer(new)
        if changed {
            clips=[];state=Snapshot();selected=[];previewIDs=[];lastOK=nil
            inventory=initial;ledgerOK=true;paused=false;syncIssue="";notice="";message=""
            logs=[];logText="";progress=0;target=8188
        }
        rsyncTool=nil
        settings=new
        showSettings=false
        restart(force:true)
    }
    func auth(remember:Bool) {
        guard !verifying else {return}
        verifying = true
        issue = ""
        Task {
            defer { verifying = false }
            do {
                try await link.unlock(settings,remember:remember)
                showSettings = false
                restart()
            } catch {issue = error.localizedDescription; log(issue)}
        }
    }
    func cancelLocal() {
        generation += 1
        ticker?.cancel(); worker?.cancel(); scanner?.cancel()
        scanning = false; transferring = nil; online = false; busy = false
    }
    func close() async {
        cancelLocal(); monitor.cancel(); persist()
        await link.shutdown()
    }
    func restart(force: Bool = false) {
        guard !settings.host.isEmpty else {showSettings=true;return}
        guard (try? settings.deploymentPaths()) != nil else {
            status="设置 Linux 路径";showSettings=true;return
        }
        let old = ticker, oldWorker = worker, oldScanner = scanner
        cancelLocal()
        let token = generation
        ticker = Task {
            await old?.value; await oldWorker?.value; await oldScanner?.value
            guard token == generation else {return}
            if force {await link.disconnect()}
            do {try link.configure(settings)} catch {issue = error.localizedDescription; return}
            var retries = 0
            while !Task.isCancelled {
                status = "连接中"; issue = ""
                do {
                    try await link.connect(api)
                    try Task.checkCancellation()
                    var ticks = 0
                    while !Task.isCancelled {
                        if ticks % 4 == 0 {
                            guard await link.check(), await api.healthy() else {throw Problem("SSH 或总控台连接已中断")}
                        }
                        let fresh = try await api.status()
                        try Task.checkCancellation()
                        if let boot = inventory.boot, let newBoot = fresh.boot, boot != newBoot {
                            message = "服务器已重启，请核对之前的任务。应用不会自动重新提交。"
                        }
                        if inventory.boot != fresh.boot {inventory.boot = fresh.boot; persist()}
                        if Date() > messageUntil {message = ""; messageUntil = .distantFuture}
                        state = fresh
                        selected.formIntersection(candidates.map(\.index))
                        if !online {log("已连接 "+settings.host+" · 本地端口 "+String(api.offset+8180)); lastScan = .distantPast}
                        online = true; status = link.deferred ? "已连接 · 工作台和下载空闲后重连升级" : "已连接"; lastOK = Date(); retries = 0
                        if Date().timeIntervalSince(lastScan) >= 30 {scan()}
                        ticks += 1
                        try await Task.sleep(for:.seconds(3))
                    }
                } catch {
                    if Task.isCancelled {return}
                    online = false; worker?.cancel(); scanner?.cancel()
                    let msg = error.localizedDescription.trimmingCharacters(in:.whitespacesAndNewlines)
                    log(msg)
                    await link.disconnect()
                    guard token==generation else {return}
                    if msg.contains("Linux 路径") {
                        status="检查部署";issue=msg;showSettings=true;return
                    }
                    if msg.contains("找不到可读取的私钥") || msg.contains("SSH 别名") || msg.contains("已取消主机验证") || msg.contains("安装包") || msg.contains("Traceback") || msg.contains("服务器版本") || msg.contains("工作台或下载队列") {
                        status="检查部署";issue=msg;return
                    }
                    if msg.contains("Permission denied (") || msg.contains("publickey") || msg.contains("SSH 认证") || msg.contains("Too many authentication failures") {
                        status = "需要认证"
                        switch settings.method {
                        case .key:issue="请检查 SSH 私钥，或解锁后再连接。"
                        case .password:issue="密码登录未成功。请核对用户名、服务器认证方式，或在设置中忘记已保存的密码后重试。"
                        case .config:issue="请检查 SSH Config、跳板机与身份验证设置。"
                        }
                        return
                    }
                    if msg.contains("Host key verification") || msg.contains("IDENTIFICATION HAS CHANGED") {
                        status = "核对主机"; issue = "尚未信任服务器或主机密钥已变化，请核实指纹后重连。"; return
                    }
                    if msg.contains("Address already in use") || msg.contains("Could not request local forwarding") {
                        status = "端口冲突"; issue = "本地端口被占用，请关闭旧隧道后重连。"+msg; return
                    }
                    if msg.contains("No such file") || msg.contains("not found") || msg.contains("Permission denied") || msg.contains("套接字转发") {
                        status = "检查部署"; issue = msg; return
                    }
                    let delay = [2,5,10,30,60][min(4,retries)]
                    retries += 1; status = "等待重连"; issue = msg+" · \(delay) 秒后重试"
                    try? await Task.sleep(for:.seconds(delay))
                }
            }
        }
    }
    func control(_ action:String, _ port:Int) {
        guard online, ports.contains(port), !controlBusy,
              let item = state.instances.first(where:{$0.port==port}) else {return}
        var body:[String:Any] = ["port":port]
        if action == "start" {
            guard !item.live, !selected.isEmpty, selected.isSubset(of:Set(candidates.map(\.id))) else {return}
            body["gpus"] = selected.sorted()
        } else if !item.safe || !["stop","unload"].contains(action) {return}
        let token = generation
        controlBusy = true; busy = true
        Task {
            defer {busy = false; controlBusy = false}
            do {
                guard await link.check(), await api.healthy(), token == generation else {throw Problem("操作前连接检查失败")}
                struct Reply:Decodable { let ok:Bool; let message:String }
                let reply = try await JSONDecoder().decode(Reply.self,from:api.data("/api/"+action,body:body))
                guard token == generation else {return}
                message = reply.message; log(message)
                messageUntil = reply.ok ? Date().addingTimeInterval(6) : .distantFuture
                if reply.ok && action == "start" {selected.removeAll()}
                let fresh = try await api.status()
                if token == generation {state = fresh}
            } catch { message = "操作结果待核实，请查看最新状态。"+error.localizedDescription; log(message) }
        }
    }
    func showLogs(port:Int? = nil) {
        showLog = true
        guard let port, ports.contains(port), online else {logText = logs.joined(separator:"\n");return}
        logText = "读取中…"
        Task {
            do {logText = String(decoding:try await api.data("/log/\(port)"),as:UTF8.self)}
            catch {logText = error.localizedDescription}
        }
    }
    func chooseLibrary() {
        guard transferring==nil,deleting==nil else {return}
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true
        panel.directoryURL=URL(fileURLWithPath:settings.destination)
        panel.prompt="设为成片库"
        panel.message="新成片保存到这里。已同步的视频保留原位置，仍可在成片库中查看。"
        if panel.runModal() == .OK, let folder=panel.url {setLibrary(folder)}
    }
    func setLibrary(_ folder:URL) {
        guard transferring==nil,deleting==nil else {return}
        do {
            let root=folder.resolvingSymlinksInPath()
            guard try root.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true,
                  fm.isWritableFile(atPath:root.path) else {throw Problem("请指定可写入的文件夹。")}
            var updated=settings
            updated.destination=root.path
            try saveServer(updated)
            settings=updated
            syncIssue="";notice="新成片将保存到 "+root.path
        } catch {syncIssue=error.localizedDescription}
    }
    func deleteVideo(_ c:Clip) {
        guard online, ledgerOK, !scanning, deleting==nil, c.ready, c.valid, Clip.video.contains(c.ext),
              transferring?.id != c.id, clips.contains(c) else {return}
        deleting=c.id
        let token=generation
        let url=local(c)
        notice="正在核对两端文件…";syncIssue=""
        Task {
            defer {deleting=nil;lastScan = .distantPast;pump()}
            do {
                _=try await api.verify(c)
                let sha=try await Task.detached(priority:.utility) {try url.map(fileDigest) ?? ""}.value
                guard token==generation,online,url==local(c) else {throw Problem("连接或文件已变化，请刷新后重试。")}
                let batch=try await api.trash(c,sha:sha)
                guard token==generation else {throw Problem("连接已切换，服务器文件已移入回收目录，请核对本地副本。")}
                inventory.forget(c)
                clips.removeAll{$0.id==c.id}
                previewIDs.remove(c.id)
                persist()
                log("服务器成片已移入回收目录 "+batch+" · "+c.rel)
                if let url {
                    do {
                        let current=try await Task.detached(priority:.utility){try fileDigest(url)}.value
                        guard sha==current else {throw Problem("本地副本已变化")}
                        try fm.trashItem(at:url,resultingItemURL:nil)
                    } catch {
                        throw Problem("服务器已移入回收目录。本地副本保留在 "+url.path+" · "+error.localizedDescription)
                    }
                }
                notice="已删除 "+c.file+" · 服务器回收记录 "+batch
            } catch {
                notice="";syncIssue=error.localizedDescription;log(syncIssue)
            }
        }
    }
    func scan() {
        guard online, !scanning, deleting==nil, ledgerOK else {return}
        lastScan = Date(); scanning = true
        let token = generation
        scanner = Task {
            defer {if token == generation {scanning = false}}
            do {
                var list = try await api.exports()
                try Task.checkCancellation()
                let initial = inventory.baseline == nil
                if initial && list.contains(where:{!$0.ready}) {
                    notice = "正在识别历史成片，约需 40 秒。"
                    let existing = Set(list.map(\.id))
                    try await Task.sleep(for:.seconds(41))
                    list = try await api.exports()
                    try Task.checkCancellation()
                    inventory.baseline = existing
                }
                clips = list; inventory.discover(list,settings:settings)
                if initial {
                    notice = "已记录 \(list.filter(\.ready).count) 个历史文件。默认只同步新视频，历史素材可手动拉取。"
                }
                if !paused && inventory.failures.isEmpty {syncIssue = ""}
                persist(); pump()
            } catch {
                if !Task.isCancelled {syncIssue = "清单不可用，请核对 /api/exports。"+error.localizedDescription; log(syncIssue)}
            }
        }
    }
    func local(_ c:Clip) -> URL? {
        guard let path = inventory.completed[c.id], fm.fileExists(atPath:path) else {return nil}
        return URL(fileURLWithPath:path)
    }
    func preview(_ file:URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/qlmanage")
        p.arguments = ["-p",file.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {syncIssue = error.localizedDescription}
    }
    func request(_ list:[Clip], preview:Bool=false) {
        guard ledgerOK, deleting==nil else {return}
        if list.count == 1, let c = list.first {
            if let url = local(c) {if preview { self.preview(url) }; return}
            inventory.completed[c.id] = nil
            if preview { previewIDs.insert(c.id) }
        }
        inventory.enqueue(list)
        persist(); paused = false; pump()
    }
    func setAutomatic(_ enabled:Bool) {
        settings.auto = enabled
        do { try saveServer(settings) } catch { syncIssue = error.localizedDescription }
        if enabled { scan() }
    }
    func pause() {
        paused.toggle()
        if paused { worker?.cancel() } else {pump()}
    }
    func pump() {
        guard ledgerOK, online, !paused, deleting==nil, transferring == nil else {return}
        guard let c = inventory.pending.first(where:{ inventory.failures[$0.id] == nil && (inventory.manual.contains($0.id) || (settings.auto && $0.included(settings))) }) else {return}
        let token = generation
        transferring = c; progress = 0; inventory.inFlight = c.id; persist(); syncIssue = ""
        worker = Task {
            defer { if token == generation { inventory.inFlight = nil; persist(); transferring = nil; if !paused { pump() } } }
            do {
                _ = try await api.verify(c)
                let copy = try Transfer(c,destination:settings.destination,serverID:settings.serverID)
                if rsyncTool == nil {
                    let probe = copy.staging.appendingPathComponent(".probe")
                    try Data().write(to:probe,options:.atomic)
                    defer {try? fm.removeItem(at:probe)}
                    let args = copy.arguments.map { $0.hasPrefix("--files-from=") ? "--files-from="+probe.path : $0 }
                    var failure = ""
                    for tool in ["/usr/bin/rsync","/opt/homebrew/bin/rsync","/usr/local/bin/rsync"] where fm.isExecutableFile(atPath:tool) {
                        do {
                            _ = try await link.run(tool,args,timeout:35)
                            rsyncTool = tool
                            break
                        } catch {try Task.checkCancellation();failure = error.localizedDescription}
                    }
                    guard rsyncTool != nil else {throw Problem("rsync 连接检查失败 · "+failure)}
                }
                try Task.checkCancellation()
                let meter = Task {
                    while !Task.isCancelled && token == generation {
                        progress = min(1,Double(copy.received)/Double(max(1,c.bytes)))
                        try? await Task.sleep(for:.milliseconds(500))
                    }
                }
                defer {meter.cancel()}
                _ = try await link.run(rsyncTool ?? "/usr/bin/rsync",copy.arguments,timeout:86400)
                let verified = try await api.verify(c)
                try Task.checkCancellation()
                let url = try copy.publish(verified:verified)
                inventory.finish(c,path:url.path); persist()
                log("已同步 "+c.file)
                notice = "已同步 "+c.file
                if previewIDs.remove(c.id) != nil {preview(url)}
                if !NSApp.isActive && Bundle.main.bundleIdentifier != nil {
                    let center = UNUserNotificationCenter.current()
                    let content = UNMutableNotificationContent()
                    content.title = "成片已同步"; content.body = c.file
                    try? await center.add(UNNotificationRequest(identifier:c.id,content:content,trigger:nil))
                }
            } catch {
                if Task.isCancelled || token != generation {return}
                syncIssue = error.localizedDescription; log(syncIssue)
                if ["Connection reset","Broken pipe","Connection closed","timed out","Network is unreachable","No route to host","offline"].contains(where:syncIssue.contains) {
                    online = false
                    restart()
                    return
                }
                if syncIssue.contains("空间不足") || syncIssue.contains("No space left") { paused = true }
                else if online { inventory.failures[c.id] = syncIssue }
                persist()
            }
        }
    }
}

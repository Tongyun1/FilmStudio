import SwiftUI
import UserNotifications

private let sea = Color(red:0.06,green:0.59,blue:0.53)
struct StudioView: View {
    @ObservedObject var m: Model
    @State private var page = 0
    @StateObject private var launcher:StudioLauncher
    private let autoRefresh:Bool
    init(m:Model, preview:StudioLauncher?=nil) {
        self.m=m
        _launcher=StateObject(wrappedValue:preview ?? StudioLauncher())
        autoRefresh=preview == nil
    }
    @StateObject private var hub = ModelHub()
    @State private var confirm: Int?
    @State private var deleteTarget:Clip?
    @State private var unload = false
    @State private var all = false
    @State private var query = ""
    private var header:some View {
        HStack(spacing:14) {
            Image(systemName:"movieclapper.fill").font(.system(size:25)).foregroundStyle(sea)
            VStack(alignment:.leading,spacing:3) {
                Text("电影工坊").font(.title2.bold())
                HStack(spacing:5) {
                    Circle().fill(m.online ? sea : Color.orange).frame(width:7,height:7)
                    Text(m.status).help("总控台端口 "+String(8180+m.api.offset))
                    if let last = m.lastOK {Text((m.online ? "更新 " : "过期数据 ")+last.formatted(date:.omitted,time:.standard))}
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection:$page) {
                Text("工作台").tag(0)
                Text("成片库").tag(1)
                Text("模型中心").tag(2)
            }.pickerStyle(.segmented).labelsHidden().frame(width:265)
            Spacer()
            Button {m.showSettings=true} label:{
                Label(m.settings.title,systemImage:"server.rack").lineLimit(1).truncationMode(.middle)
            }.frame(maxWidth:165).disabled(launcher.running).help("管理服务器")
            Button {m.restart()} label:{Label("重连",systemImage:"arrow.clockwise")}
            Button {m.showLogs()} label:{Image(systemName:"text.alignleft")}.help("连接日志")
            Button {m.showSettings = true} label:{Image(systemName:"gearshape")}.help("设置").disabled(launcher.running)
        }.padding(.horizontal,24).padding(.vertical,17)
    }
    var body: some View {
        VStack(spacing:0) {
            header
            Divider()
            if !m.updateVersion.isEmpty {
                HStack {
                    Label("稳定版 "+m.updateVersion+" 已发布，替换 Mac 应用后将自动更新服务器。",systemImage:"arrow.down.circle")
                    Spacer()
                    Button("前往 GitHub 下载"){NSWorkspace.shared.open(Model.releasesURL)}
                    Button("稍后"){m.updateVersion=""}
                }.padding(12).background(Color.teal.opacity(0.08))
            }
            if !m.issue.isEmpty {
                HStack {
                    Image(systemName:"exclamationmark.triangle")
                    Text(m.issue).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("连接设置"){m.showSettings = true}
                }.padding(12).background(Color.orange.opacity(0.1))
            }
            if page == 0 {workbench} else if page == 1 {library} else {ModelHubView(m:m,hub:hub)}
            Divider()
            syncbar
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .frame(minWidth:880,minHeight:620)
        .sheet(isPresented:$m.showSettings){Preferences(m:m,draft:m.settings)}
        .sheet(isPresented:$m.showLog){
            VStack(alignment:.leading) {
                Text("运行日志").font(.title2.bold())
                ScrollView { Text(m.logText.isEmpty ? "暂无记录" : m.logText).font(.system(.body,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                HStack { Spacer(); Button("完成"){m.showLog = false}.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(width:700,height:430)
        }
        .alert(unload ? "释放这个工作台的显存？" : "停止工作台 \(String(confirm ?? 8188))？",isPresented:Binding(get:{confirm != nil},set:{if !$0 {confirm = nil}}),presenting:confirm){ p in
            Button("取消",role:.cancel){}
            Button(unload ? "释放显存" : "停止",role:.destructive){m.control(unload ? "unload" : "stop",p)}
        } message:{_ in Text(unload ? "清除已加载的模型和缓存，保留画布及显卡分配。停止工作台可归还显卡。" : "请先保存画布并关闭自动排队。有任务时不会停止。")}
        .alert("删除这条视频？",isPresented:Binding(get:{deleteTarget != nil},set:{if !$0 {deleteTarget=nil}}),presenting:deleteTarget) {clip in
            Button("取消",role:.cancel){}
            Button("确认删除",role:.destructive){m.deleteVideo(clip)}
        } message:{clip in
            Text(clip.rel+"\n\n"+(m.local(clip) != nil ? "本地副本将移入废纸篓，OneDrive 等云盘会同步删除。":"本机未找到已同步副本。")+"服务器对应视频将移入回收目录。")
        }
        .alert("同步全部已完成素材？",isPresented:$all) {
            Button("取消",role:.cancel){}
            Button("开始同步"){m.request(m.clips.filter{$0.ready && $0.included(m.settings)})}
        } message:{ Text("将按当前设置下载历史素材，保留已有文件。") }
    }
    var workbench: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack {
                    Text("显卡").font(.title3.bold())
                    Text("\(m.candidates.count) 张可选").foregroundStyle(.secondary)
                    Text("无计算进程 · 按工作流评估显存 · 利用率 0%").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("空闲单卡"){m.selected = Set(m.candidates.prefix(1).map(\.id))}.disabled(m.candidates.isEmpty)
                    Button("NVLink 双卡"){m.selected = Set(m.pair)}.disabled(m.pair.isEmpty)
                    Button("清空"){m.selected.removeAll()}.disabled(m.selected.isEmpty)
                }
                .disabled(launcher.running)
                if m.state.gpus.isEmpty {
                    VStack(spacing:10) {
                        Image(systemName:"cpu").font(.system(size:34)).foregroundStyle(sea)
                        Text(m.online ? "暂无显卡数据" : "等待 服务器 连接").font(.headline)
                        Text(m.online ? "请检查服务器 nvidia-smi 状态" : "连接后可选择显卡并打开 ComfyUI 画布").foregroundStyle(.secondary)
                        if m.status == "需要认证" && m.settings.method == .key { Button(m.verifying ? "等待解锁…" : "解锁 SSH 私钥"){m.auth(remember:false)}.disabled(m.verifying).buttonStyle(.borderedProminent).tint(sea) }
                    }.frame(maxWidth:.infinity,minHeight:150).padding().background(.background,in:RoundedRectangle(cornerRadius:14))
                } else {
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:12),count:4),spacing:12) {
                        ForEach(m.state.gpus) {g in gpu(g)}
                    }.disabled(!m.online || launcher.running)
                }
                LaunchControls(m:m,launcher:launcher)
                    .task(id:m.online) {if m.online && autoRefresh {await launcher.refresh(m)}}
                    .onChange(of:m.selected){_,cards in if !cards.isEmpty {launcher.reuse=nil;launcher.note=""}}
                    .onChange(of:m.state.instances.filter(\.live).map(\.port)){_,ports in
                        if let p=launcher.reuse,!ports.contains(p){launcher.reuse=nil;launcher.note=""}
                    }
                DisclosureGroup("手动选择端口并启动") {
                HStack {
                    Picker("目标端口",selection:$m.target) { ForEach(ports,id:\.self) {p in Text(String(p)).tag(p)} }.frame(width:165)
                    Text(m.selected.isEmpty ? "请先选择空闲显卡" : "GPU "+m.selected.sorted().map(String.init).joined(separator:" + ")).foregroundStyle(.secondary)
                    Spacer()
                    Button {m.control("start",m.target)} label:{Label("启动工作台",systemImage:"play.fill")}
                        .buttonStyle(.borderedProminent).tint(sea).controlSize(.large)
                        .disabled(!m.online || m.busy || m.selected.isEmpty || m.selectedStudio?.live != false)
                }
                }.disabled(launcher.running)
                if !m.message.isEmpty { Text(m.message).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3) }
                Text("工作台实例").font(.title3.bold())
                VStack(spacing:0) {
                    ForEach(ports,id:\.self) { port in
                        instance(port)
                        if port != ports.upperBound {Divider()}
                    }
                }.padding(.horizontal,16).background(.background,in:RoundedRectangle(cornerRadius:14))
            }.padding(24)
        }
    }
    @ViewBuilder func gpu(_ g:GPU) -> some View {
        let chosen = m.selected.contains(g.id)
        let reason = m.state.unavailableReason(g)
        let used = g.used_mb < 1024 ? "\(g.used_mb) MiB" : String(format:"%.1f GiB",Double(g.used_mb)/1024)
        let total = String(format:"%.0f GiB",Double(g.total_mb)/1024)
        let card = VStack(alignment:.leading,spacing:6) {
            HStack {
                Text("GPU \(g.index)").font(.headline); Spacer()
                Text(reason ?? (chosen ? "已选" : (g.used_mb >= 500 ? "轻占用" : "可用"))).foregroundStyle(reason == nil ? sea : .orange)
            }
            metric("显存",used+" / "+total,Double(g.used_mb)/Double(g.total_mb),sea)
            metric("GPU 利用率",g.util<0 ? "未知" : "\(g.util)%",Double(max(0,g.util))/100,.blue)
            HStack {Text(g.temp<0 ? "温度未知" : "\(g.temp)°C");Spacer();Text(g.nvlink)}.font(.caption).foregroundStyle(.secondary)
        }.padding(11).background(.background,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(chosen ? sea : Color.secondary.opacity(0.16),lineWidth:chosen ? 2 : 1))
        .help("\(g.name) · 显存 \(g.used_mb) / \(g.total_mb) MiB · GPU-Util \(g.util)%")
        if reason != nil {
            // Keep live metrics fully legible on the cards running the job.
            card
        } else {
            Button {
                if chosen {m.selected.remove(g.id)} else {m.selected.insert(g.id)}
            } label:{card}.buttonStyle(.plain)
        }
    }
    func metric(_ name:String,_ value:String,_ fraction:Double,_ color:Color) -> some View {
        VStack(spacing:4) {
            HStack(spacing:4) {
                Text(name).foregroundStyle(.secondary)
                Spacer(minLength:0)
                Text(value).monospacedDigit().fontWeight(.medium)
            }.font(.callout).lineLimit(1).minimumScaleFactor(0.85)
            GeometryReader { bar in
                let ratio = min(1,max(0,fraction))
                ZStack(alignment:.leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule().fill(color).frame(width:ratio > 0 ? max(2,bar.size.width*ratio) : 0)
                }
            }.frame(height:5).accessibilityHidden(true)
        }
    }
    func instance(_ p:Int) -> some View {
        let i = m.state.instances.first{$0.port == p}
        return HStack(spacing:12) {
            Circle().fill(i?.ready == true ? sea : (i?.live == true ? .orange : .gray)).frame(width:7,height:7)
            Text(String(p)).font(.system(.body,design:.monospaced).bold())
            Text(i?.status ?? "待连接").frame(width:125,alignment:.leading)
            if let i, i.live {Text("GPU "+i.gpus.map(String.init).joined(separator:", "));Text("任务 "+(i.count.map(String.init) ?? "—"))}
            Spacer()
            if i?.safe==true {
                Button("复用显卡"){m.selected=[];launcher.reuse=p;launcher.note="";launcher.error=""}
            }
            Button("日志"){m.showLogs(port:p)}
            Button("释放显存"){unload = true;confirm = p}.disabled(i?.safe != true)
            Button("停止"){unload = false;confirm = p}.disabled(i?.safe != true)
            Button("打开画布"){NSWorkspace.shared.open(URL(string:"http://127.0.0.1:\(p+m.api.offset)/")!)}.disabled(i?.ready != true)
        }.padding(.vertical,10).disabled(!m.online || m.busy || launcher.running)
    }
    var library: some View {
        VStack(spacing:14) {
            HStack {
                Text("成片库").font(.title3.bold())
                Text("\(m.clips.count) 项 · "+sizeText(m.clips.reduce(Int64(0)){$0 &+ $1.bytes})).foregroundStyle(.secondary)
                Spacer()
                TextField("搜索文件",text:$query).frame(width:150)
                Button("刷新"){m.scan()}.disabled(!m.online || m.scanning)
                Button("同步全部成片"){all = true}.disabled(!m.online || m.clips.isEmpty)
                Button("重试失败项"){m.request(m.inventory.pending.filter{m.inventory.failures[$0.id] != nil})}.disabled(!m.online || m.inventory.failures.isEmpty)
            }
            HStack {
                Image(systemName:"folder").foregroundStyle(sea)
                Text(m.settings.destination).truncationMode(.middle).lineLimit(1).help(m.settings.destination).textSelection(.enabled)
                Text("可用 "+sizeText(m.free)).foregroundStyle(.secondary)
                Spacer()
                Button("更改文件夹…"){m.chooseLibrary()}.disabled(m.transferring != nil || m.deleting != nil)
                Button("打开文件夹"){
                    do {try fm.createDirectory(atPath:m.settings.destination,withIntermediateDirectories:true); NSWorkspace.shared.open(URL(fileURLWithPath:m.settings.destination))}
                    catch {m.syncIssue = error.localizedDescription}
                }
            }
            if !m.notice.isEmpty {Text(m.notice).foregroundStyle(sea).frame(maxWidth:.infinity,alignment:.leading)}
            if m.clips.isEmpty {
                ContentUnavailableView(m.online ? "等待第一条成片" : "连接后读取素材",systemImage:"film.stack",description:Text("默认只自动同步新视频，历史成片可按需下载。"))
            } else {
                List(m.clips.filter{query.isEmpty || $0.rel.localizedCaseInsensitiveContains(query)}) {c in
                    let url = m.local(c)
                    HStack(spacing:12) {
                        Image(systemName:Clip.video.contains(c.ext) ? "film" : "doc").font(.title2).foregroundStyle(sea)
                        VStack(alignment:.leading) {
                            Text(c.file).font(.headline).lineLimit(1)
                            Text(c.rel+" · "+sizeText(c.bytes)).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !c.ready {Text("导出中")}
                        else {
                            if m.inventory.failures[c.id] != nil {Text("传输失败").foregroundStyle(.orange)}
                            else if url != nil {Text("已同步").foregroundStyle(sea)}
                            else if m.inventory.pending.contains(c) {Text("待同步")}
                            Button("预览"){m.request([c],preview:true)}.disabled(url == nil && !m.online)
                            if let url {Button("在 Finder 中显示"){NSWorkspace.shared.activateFileViewerSelecting([url])}}
                            else { Button("下载"){m.request([c])}.disabled(!m.online) }
                            if Clip.video.contains(c.ext) {
                                Button(role:.destructive){deleteTarget=c} label:{Image(systemName:"trash")}
                                    .help("删除本地及服务器视频").accessibilityLabel("删除视频")
                                    .disabled(!m.online || m.scanning || m.deleting != nil || m.transferring?.id==c.id)
                            }
                        }
                    }.padding(.vertical,5).buttonStyle(.bordered)
                }.clipShape(RoundedRectangle(cornerRadius:12))
            }
        }.padding(24).frame(maxHeight:.infinity,alignment:.top)
    }
    var syncbar: some View {
        VStack(alignment:.leading,spacing:7) {
            if !m.syncIssue.isEmpty {Text(m.syncIssue).foregroundStyle(.orange).lineLimit(2).textSelection(.enabled)}
            if let c = m.transferring {
                HStack {Text(c.file).lineLimit(1); ProgressView(value:m.progress).tint(sea); Text(m.progress,format:.percent)}
            }
            HStack {
                Toggle("自动同步新成片",isOn:Binding(get:{m.settings.auto},set:{m.setAutomatic($0)})).toggleStyle(.switch).controlSize(.small).tint(sea)
                Spacer()
                Text("待传 \(m.inventory.pending.count) · 失败 \(m.inventory.failures.count)").foregroundStyle(.secondary)
                if let t = m.inventory.last {Text("上次同步 "+t.formatted(date:.abbreviated,time:.shortened)).foregroundStyle(.secondary)}
                Button(m.paused ? "继续同步" : "暂停同步"){m.pause()}
            }
        }.padding(.horizontal,24).padding(.vertical,14)
    }
}
struct Preferences:View {
    @ObservedObject var m:Model
    @State var draft:Settings
    @State private var remember=false
    @State private var keys=[String]()
    @State private var aliases=[String]()
    @State private var selected:String?
    @State private var info=""
    @State private var failure=""
    @State private var confirmKey=false
    @State private var confirmRemove=false
    @State private var pending:Settings?
    @State private var confirmPaths=false
    @State private var task:Task<Void,Never>?
    private var locked:Bool {m.verifying || task != nil}
    private var selection:Settings? {m.servers.first{$0.serverID==selected}}
    private func load(_ server:Settings?) {
        var value=server ?? Settings()
        if server==nil {
            value.identity=keys.first ?? value.identity
            value.destination=home.appendingPathComponent("Movies/ComfyUI_Shorts/"+String(UUID().uuidString.prefix(8))).path
        }
        selected=server?.serverID; draft=value;info="";failure="";remember=false
    }
    private func work(_ body:@escaping @MainActor () async throws -> String) {
        guard !locked else {return}
        info="";failure=""
        task=Task { @MainActor in
            defer {task=nil}
            do {info=try await body()}
            catch {if !Task.isCancelled {failure=error.localizedDescription}}
        }
    }
    private func importCommand() {
        do {
            draft=try Settings.imported(NSPasteboard.general.string(forType:.string) ?? "",into:draft)
            info="已解析剪贴板，请核对连接信息与登录方式。";failure=""
        } catch {failure=error.localizedDescription}
    }
    private func probe(enroll:Bool=false) {
        work {
            let result=try await Link.probe(draft,enroll:enroll)
            if enroll {draft=result}
            return enroll ? "专用密钥已验证。保存后将使用密钥登录。" : "连接成功 · "+result.endpoint
        }
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("服务器").font(.headline)
            ScrollView {
                VStack(spacing:4) {
                    ForEach(m.servers,id:\.serverID) {s in
                        Button {load(s)} label:{
                            HStack {
                                Image(systemName:"server.rack")
                                VStack(alignment:.leading,spacing:4){
                                    Text(s.title).lineLimit(1).truncationMode(.middle)
                                    Text(s.method.rawValue+" · "+s.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength:0)
                                if s.serverID==m.settings.serverID {Image(systemName:"checkmark").foregroundStyle(sea)}
                            }.padding(9).contentShape(Rectangle()).background(selected==s.serverID ? sea.opacity(0.14) : .clear,in:RoundedRectangle(cornerRadius:9))
                        }.buttonStyle(.plain).help(s.endpoint)
                    }
                }
            }
            Button {load(nil)} label:{Label("添加服务器",systemImage:"plus")}
            Button("移除配置…"){confirmRemove=true}
                .disabled(selection==nil || selected==m.settings.serverID)
                .help("请先切换到其他服务器，再移除旧配置。")
        }.padding(.vertical,8).frame(width:176)
    }
    @ViewBuilder private var credentials:some View {
        if draft.method == .config {
            HStack {
                TextField("Host 别名",text:Binding(get:{draft.alias ?? ""},set:{draft.alias=$0}))
                Menu("已发现的主机") {
                    ForEach(aliases,id:\.self){a in Button(a){draft.alias=a}}
                }.fixedSize().disabled(aliases.isEmpty)
            }
            Text("使用本机 ~/.ssh/config，可手填 Include 中的别名。支持 ProxyJump。仅选择可信配置，其中的命令可能由 SSH 执行。")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            TextField("主机",text:$draft.host,prompt:Text("IP 或域名"))
            HStack(spacing:20) {
                TextField("登录名",text:$draft.user)
                TextField("端口",text:$draft.port).frame(width:118)
            }
            if draft.method == .key {
                HStack {
                    TextField("私钥",text:$draft.identity)
                    Menu("选择私钥") {
                        ForEach(keys,id:\.self){k in Button(k){draft.identity=k}}
                        Button("浏览…") {
                            let p=NSOpenPanel();p.showsHiddenFiles=true;p.canChooseDirectories=false
                            p.directoryURL=home.appendingPathComponent(".ssh")
                            if p.runModal() == .OK,let path=p.url?.path {draft.identity=path}
                        }
                    }.fixedSize()
                }
                HStack {
                    Button("解锁私钥"){work {try await m.link.unlock(draft,remember:remember);return "已解锁所选私钥"}}
                    Toggle("解锁时将口令存入钥匙串",isOn:$remember)
                }
            } else {
                Text("连接时在安全窗口输入密码，可勾选存入登录钥匙串。验证码每次单独输入。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("配置免密登录…"){confirmKey=true}
                    Button("忘记已存密码"){work {
                        _=try draft.sshConfig()
                        try await m.link.forgetPassword(draft)
                        return "已清除该账号保存的密码"
                    }}
                }
            }
        }
    }
    private var form:some View {
        Form {
            Section {
                TextField("名称",text:Binding(get:{draft.name ?? ""},set:{draft.name=$0}),prompt:Text("可选，例如云端工作站"))
                Picker("登录方式",selection:$draft.method) {
                    ForEach(Login.allCases,id:\.self){v in Text(v.rawValue).tag(v)}
                }.pickerStyle(.segmented)
                credentials
                HStack {
                    Button("测试连接"){probe()}
                    Text("首次连接请核对主机指纹。测试不会部署服务。").font(.caption).foregroundStyle(.secondary)
                }
            } header:{
                HStack {
                    Text("Linux GPU 服务器")
                    Spacer()
                    Button("粘贴 SSH 命令"){importCommand()}.help("例如 ssh -p 2222 user@example.org")
                }
            }
            Section {
                TextField("程序目录",text:$draft.directories.program,prompt:Text("例如 ~/.local/share/filmstudio"))
                TextField("数据目录",text:$draft.directories.data,prompt:Text("例如 /mnt/storage/filmstudio"))
                Text("程序目录存放 ComfyUI 和运行环境。数据目录存放模型、素材和成片。已有安装请读取原路径，不会搬移文件。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            } header:{
                HStack {
                    Text("Linux 部署路径 · 两项必填")
                    Spacer()
                    Button("读取已有路径"){
                        work {
                            let result=try await Link.inspect(draft)
                            try Task.checkCancellation()
                            draft=result
                            return "已读取原路径，请核对后保存。"
                        }
                    }.help("通过 SSH 只读查询该账号的受管安装")
                }
            }
            Section("Mac 成片同步") {
                HStack {
                    Text(draft.destination).lineLimit(2).truncationMode(.middle);Spacer()
                    Button("选择文件夹"){
                        let p=NSOpenPanel();p.canChooseDirectories=true;p.canChooseFiles=false;p.canCreateDirectories=true
                        if p.runModal() == .OK,let url=p.url {draft.destination=url.path}
                    }
                }
                HStack {
                    Toggle("同步新视频",isOn:$draft.auto)
                    Toggle("图片",isOn:$draft.photos)
                    Toggle("音频",isOn:$draft.audio)
                    Button("允许同步通知"){UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){_,_ in }}
                }
            }
        }.formStyle(.grouped)
    }
    var body:some View {
        VStack(spacing:12) {
            HStack(alignment:.top,spacing:14) {
                sidebar
                Divider()
                form
            }.disabled(locked)
            Divider()
            HStack {
                if locked {ProgressView().controlSize(.small)}
                Text(locked ? "正在处理 SSH 请求…" : (!failure.isEmpty ? failure : (!info.isEmpty ? info : (draft.directories.problem ?? (m.canSwitch ? "保存后自动部署，下次启动连接所选服务器。" : "请等待当前操作结束后再切换。")))))
                    .font(.callout).lineLimit(3).foregroundStyle(failure.isEmpty ? Color.secondary : .orange).textSelection(.enabled)
                Spacer()
                Button(locked ? "停止" : "取消"){
                    if let task {task.cancel()} else {m.showSettings=false}
                }.keyboardShortcut(.cancelAction)
                Button("保存并部署"){
                    work {
                        let s=try await m.link.resolve(draft)
                        try Task.checkCancellation()
                        if (try? s.deploymentPaths()) != nil {try m.apply(s)}
                        else {pending=s;confirmPaths=true}
                        return ""
                    }
                }.keyboardShortcut(.defaultAction).disabled(locked || !m.canSwitch || draft.directories.problem != nil)
            }
        }.padding(18).frame(width:765,height:min(642,(NSScreen.main?.visibleFrame.height ?? 790)-75))
        .background(Color(nsColor:.windowBackgroundColor))
        .interactiveDismissDisabled(locked)
        .onChange(of:draft) {_,_ in
            if task==nil && !info.hasPrefix("已解析剪贴板") && !info.hasPrefix("专用密钥") && !info.hasPrefix("已读取") { info="";failure="" }
        }
        .onAppear {
            if m.issue.contains("Linux 路径") {failure=m.issue}
            selected=m.settings.host.isEmpty ? nil : m.settings.serverID
            keys=Settings.keys
            if selected==nil {draft.identity=keys.first ?? draft.identity}
            if let text=try? String(contentsOf:home.appendingPathComponent(".ssh/config"),encoding:.utf8) {
                aliases=Settings.aliases(in:text)
            }
        }
        .alert("确认 Linux 部署路径？",isPresented:$confirmPaths,presenting:pending) { server in
            Button("返回修改",role:.cancel){}
            Button("确认并部署"){
                do {
                    var s=server
                    try s.directories.confirm(for:server.serverID)
                    try m.apply(s)
                } catch {failure=error.localizedDescription}
            }
        } message:{server in
            Text("\(server.endpoint)\n\n程序目录  \(server.directories.program)\n数据目录  \(server.directories.data)\n\n将创建缺失的目录并记住本次选择。已有安装只能沿用原路径。")
        }
        .alert("为此服务器配置免密登录？",isPresented:$confirmKey) {
            Button("取消",role:.cancel){}
            Button("生成并添加公钥"){probe(enroll:true)}
        } message:{
            Text("将为 "+draft.endpoint+" 在 Mac 的 ~/.ssh 下生成或复用专用 Ed25519 私钥（无口令，仅本人可读），将公钥追加到服务器 authorized_keys，并用新连接验证。已有密钥会保留。移除配置不会撤销授权。")
        }
        .alert("移除该服务器配置？",isPresented:$confirmRemove) {
            Button("取消",role:.cancel){}
            Button("移除",role:.destructive){
                if let selected {do {try m.forgetServer(selected);load(m.settings)} catch {failure=error.localizedDescription}}
            }
        } message:{Text("仅从列表中移除。保留钥匙串、主机指纹、同步记录、成片及远端服务。")}
    }
}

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
    var body: some View {
        VStack(spacing:0) {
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
                Button {m.restart()} label:{Label("重连",systemImage:"arrow.clockwise")}
                Button {m.showLogs()} label:{Image(systemName:"text.alignleft")}.help("连接日志")
                Button {m.showSettings = true} label:{Image(systemName:"gearshape")}.help("设置").disabled(launcher.running)
            }.padding(.horizontal,24).padding(.vertical,17)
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
                        if m.status == "需要认证" { Button(m.verifying ? "等待解锁…" : "解锁 SSH 私钥"){m.auth(remember:false)}.disabled(m.verifying).buttonStyle(.borderedProminent).tint(sea) }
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
    @State private var remember = false
    var body:some View {
        VStack(alignment:.leading) {
            Text("电影工坊设置").font(.title2.bold())
            Form {
                Section("Linux GPU 服务器 · SSH") {
                    TextField("主机",text:$draft.host,prompt:Text("服务器 IP 或域名"))
                    TextField("登录名",text:$draft.user)
                    TextField("端口",text:$draft.port)
                    TextField("私钥",text:$draft.identity)
                    Toggle("解锁时将口令存入登录钥匙串",isOn:$remember)
                    HStack {
                        Button("解锁已配置的私钥"){m.auth(remember:remember)}
                        Button("验证 SSH 连接"){m.auth(remember:false,trust:true)}
                    }.disabled(m.verifying || draft != m.settings)
                    Text("首次连接需核对 ED25519 主机指纹。服务器密钥变化时将停止连接。").font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                    if !m.issue.isEmpty {Text(m.issue).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)}
                }
                Section("成片同步") {
                    HStack {
                        Text(draft.destination).lineLimit(2);Spacer()
                        Button("选择文件夹"){
                            let p = NSOpenPanel();p.canChooseDirectories = true;p.canChooseFiles = false
                            if p.runModal() == .OK,let url = p.url {draft.destination = url.path}
                        }
                    }
                    Toggle("同步新视频",isOn:$draft.auto)
                    Toggle("同时包含图片",isOn:$draft.photos)
                    Toggle("同时包含音频",isOn:$draft.audio)
                    Button("允许成片同步通知"){UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){_,_ in }}
                }
            }.formStyle(.grouped)
            HStack {
                Text("修改连接信息后请先保存，再解锁私钥。").foregroundStyle(.secondary)
                Spacer()
                Button("取消"){m.showSettings = false}.keyboardShortcut(.cancelAction)
                Button("保存并部署"){m.apply(draft)}.keyboardShortcut(.defaultAction).disabled(m.verifying || m.transferring != nil)
            }
        }.padding(20).frame(width:565,height:580)
    }
}

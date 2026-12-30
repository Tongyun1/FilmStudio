import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red:0.05,green:0.56,blue:0.49)
private let platforms = ["Hugging Face","ModelScope","Civitai"]
private let labels = ["diffusion_models":"生成主模型", "text_encoders":"文本编码器", "vae":"VAE", "loras":"LoRA", "vae_approx":"预览解码器", "latent_upscale_models":"潜空间超分", "checkpoints":"整合模型", "clip_vision":"视觉编码器", "controlnet":"ControlNet", "upscale_models":"超分辨率", "audio_encoders":"音频编码器", "embeddings":"嵌入向量", "model_patches":"模型补丁", "mmaudio":"MMAudio", "seedvr2":"SeedVR2", "interpolation_models":"插帧"]
private func label(_ k:String)->String { labels[k] ?? (k.isEmpty ? "待选分类" : k) }

struct Weight:Decodable,Identifiable {
    let id:String, name:String, kind:String, size:Int64, detail:String, repo:String, sha:String
    var source:String?, path:String?
}
struct SourceRepo:Decodable,Identifiable {
    let id:String, name:String, source:String, downloads:Int64
}
struct ModelTask:Decodable,Identifiable {
    let id:String, name:String, kind:String, size:Int64, received:Int64, state:String, message:String, source:String
    var active:Bool { ["queued","running"].contains(state) }
    var title:String {
        ["queued":"等待下载","running":"下载中","paused":"已暂停","failed":"下载失败","done":"已完成"][state] ?? state
    }
}
struct ModelLibrary:Decodable {
    var models = [Weight](), kinds = [String](), jobs = [ModelTask](), workflows = [String](), free:Int64 = 0
}
struct Requirement:Decodable, Identifiable {
    var id:String {kind+"/"+name}
    let name:String, kind:String, installed:Bool
    var choice:Weight?
}
struct Selection:Identifiable {
    let file:Weight
    var kind:String
    var name:String
    var id:String {file.id}
    var dict:[String:String] {["id":file.id,"kind":kind,"name":name]}
}

extension Link {
    func hubRequest<T:Decodable>(_ body:[String:Any]) async throws -> T {
        let bytes = try JSONSerialization.data(withJSONObject:body)
        guard bytes.count <= 8*1024*1024 else { throw Problem("工作流超过 8 MiB，请导出精简 JSON。") }
        // Repository URLs and workflow data are never interpolated into the command.
        let args = baseArgs + ["-T","-o","ClearAllForwardings=yes","-o","LogLevel=ERROR",
                               "film-host-comfy","cd ~/.local/share/filmstudio/current && exec ComfyUI/.venv/bin/python model_center/center.py"]
        let result = try await run("/usr/bin/ssh",args,timeout:125,payload:bytes)
        let data = Data(result.utf8)
        if let err = try? JSONDecoder().decode([String:String].self,from:data)["error"] {throw Problem(err)}
        do {return try JSONDecoder().decode(T.self,from:data)}
        catch {throw Problem("模型中心响应格式异常。请检查 服务器 上的 model_center 模块。")}
    }
}

@MainActor final class ModelHub:ObservableObject {
    @Published var library = ModelLibrary()
    @Published var source = platforms[0]
    @Published var query = ""
    @Published var filter = ""
    @Published var fileKind = ""
    @Published var repos = [SourceRepo]()
    @Published var files = [Weight]()
    @Published var needs = [Requirement]()
    @Published var flow = ""
    @Published var review = [Selection]()
    @Published var section = 0
    @Published var message = ""
    @Published var error = ""
    @Published var loading = false
    @Published var category = ""
    private var scanning = false
    private var previousQuery = ""
    private var previousSource = ""
    private var version = 0
    private var request:Task<Void,Never>?
    var running:Int {library.jobs.filter(\.active).count}
    var total:Int64 {review.reduce(Int64(0)){$0 &+ $1.file.size}}
    var missing:[Selection] {
        var seen = Set<String>()
        return needs.compactMap { r in
            guard !present(r), let f = r.choice,!r.kind.isEmpty,seen.insert(f.sha).inserted,
                  !library.jobs.contains(where:{$0.id == f.sha && $0.state != "done"}) else {return nil}
            return Selection(file:f,kind:r.kind,name:r.name)
        }
    }
    func present(_ r:Requirement)->Bool {
        library.models.contains { $0.name == r.name && (r.kind.isEmpty || $0.kind == r.kind) }
    }
    func exists(_ f:Weight)->Bool {
        library.models.contains { $0.sha == f.sha || ($0.name == f.name && ($0.kind == f.kind || f.kind.isEmpty)) }
    }
    func refresh(_ link:Link) async {
        guard !scanning else {return}
        scanning = true
        let stamp = version
        defer {scanning = false}
        do {
            let current:ModelLibrary = try await link.hubRequest(["op":"status"])
            if !Task.isCancelled && stamp == version {library = current}
        } catch {if !Task.isCancelled {self.error = error.localizedDescription}}
    }
    func perform(_ operation:@escaping @MainActor () async throws -> Void) {
        guard !loading else {return}
        loading=true;error="";message=""
        request=Task {
            defer { loading=false }
            do {try await operation()} catch {if !Task.isCancelled {self.error=error.localizedDescription}}
        }
    }
    func search(_ link:Link,repo:SourceRepo?=nil) {
        struct Result:Decodable {let repos:[SourceRepo], files:[Weight]}
        let platform=repo?.source ?? source
        let key=(repo?.id ?? query).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !key.isEmpty else {return}
        if repo != nil {previousQuery=query;previousSource=source}
        else {previousQuery=""}
        query=key;source=platform;filter="";fileKind="";files=[];repos=[]
        perform { [self] in
            let response:Result=try await link.hubRequest(["op":"search","source":platform,"query":key])
            files=response.files;repos=response.repos
            if files.isEmpty && repos.isEmpty {message="未找到公开仓库或带 SHA-256 的单文件权重。请检查仓库、链接和访问权限。"}
            else if !files.isEmpty {message="找到 \(files.count) 个组件。分类和架构为推断结果，请核对版本。"}
        }
    }
    var canBack:Bool {!previousQuery.isEmpty}
    func back(_ link:Link) {
        query=previousQuery;source=previousSource;search(link)
    }
    func check(_ link:Link,server:String?=nil) {
        var body:[String:Any]=["op":"workflow"]
        if let server {body["filename"]=server;flow=server}
        else {
            let p=NSOpenPanel()
            p.allowedContentTypes=[.json]
            p.message="选择 ComfyUI 的 UI 或 API 工作流。JSON 将通过 SSH 发到 服务器 检查，不会运行工作流。"
            guard p.runModal() == .OK,let file=p.url else {return}
            do {
                guard try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0 < 8*1024*1024 else {throw Problem("请选择小于 8 MiB 的 JSON")}
                guard let graph = try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any] else {throw Problem("无法识别该工作流")}
                body["workflow"]=graph
                flow=file.lastPathComponent
            } catch {self.error=error.localizedDescription;return}
        }
        needs=[]
        perform { [self] in
            struct Report:Decodable {let needs:[Requirement]}
            let report:Report=try await link.hubRequest(body)
            needs=report.needs
            if needs.isEmpty {message="没有识别到权重引用。自定义节点可能需要手动检查。"}
        }
    }
    func action(_ link:Link,_ body:[String:Any]) {
        perform { [self] in
            let new:ModelLibrary=try await link.hubRequest(body)
            version+=1;library=new;section=3
        }
    }
}

struct ModelHubView:View {
    @ObservedObject var m:Model
    @ObservedObject var hub:ModelHub
    private var link:Link {m.link}
    private var available:Bool {m.online && !hub.loading}
    var body:some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:6) {
                Text("模型中心").font(.title3.bold()).padding(.bottom,12)
                nav(0,"我的模型","square.stack.3d.up",hub.library.models.count)
                nav(1,"社区下载","globe.asia.australia",0)
                nav(2,"工作流检查","checklist",0)
                nav(3,"下载管理","arrow.down.circle",hub.running)
                Spacer()
                Divider()
                Label("服务器 数据盘",systemImage:"externaldrive").font(.headline)
                Text("可用 "+sizeText(hub.library.free)).foregroundStyle(.secondary).monospacedDigit()
                Text("权重保存在服务器，多个工作台可复用。").font(.caption).foregroundStyle(.secondary)
            }.padding(18).frame(width:185).background(Color.secondary.opacity(0.045))
            Divider()
            VStack(alignment:.leading,spacing:12) {
                if hub.loading {
                    HStack {ProgressView().controlSize(.small);Text("正在访问 服务器…").foregroundStyle(.secondary)}
                }
                if !hub.error.isEmpty {
                    HStack {Text(hub.error).foregroundStyle(.orange).textSelection(.enabled); Spacer(); Button("关闭"){hub.error=""}}
                }
                switch hub.section {
                case 0: installed
                case 1: discover
                case 2: workflow
                default: downloads
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).padding(20)
        }
        .task(id:m.online) {
            guard m.online else {return}
            while !Task.isCancelled {
                await hub.refresh(link)
                try? await Task.sleep(for:.seconds(hub.running>0 ? 2:12))
            }
        }
        .sheet(isPresented:Binding(get:{!hub.review.isEmpty},set:{if !$0 {hub.review=[]}})){review}
    }
    func nav(_ n:Int,_ name:String,_ symbol:String,_ count:Int)->some View {
        Button {
            hub.section=n;hub.filter="";hub.error="";hub.message=""
        } label:{
            HStack {Image(systemName:symbol).frame(width:18);Text(name);Spacer();if count>0 {Text(String(count)).monospacedDigit()}}
                .padding(9).contentShape(Rectangle())
                .background(hub.section==n ? accent.opacity(0.14):.clear,in:RoundedRectangle(cornerRadius:8))
        }.buttonStyle(.plain).foregroundStyle(hub.section==n ? accent : Color.primary)
    }
    var refresh:some View {
        Button{ Task {hub.error="";await hub.refresh(link)} } label:{Label("刷新",systemImage:"arrow.clockwise")}.disabled(!available)
    }
    func row(_ name:String,_ detail:String,_ icon:String="cube") -> some View {
        HStack(spacing:10) {
            Image(systemName:icon).foregroundStyle(accent).font(.title3).frame(width:22)
            VStack(alignment:.leading,spacing:4) {
                Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(name).textSelection(.enabled)
                Text(detail).font(.caption).lineLimit(2).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength:6)
        }
    }
    var installed:some View {
        let list=hub.library.models.filter{(hub.category.isEmpty || $0.kind==hub.category) && (hub.filter.isEmpty || $0.name.localizedCaseInsensitiveContains(hub.filter))}
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("组件库").font(.title2.bold())
                Text(sizeText(hub.library.models.reduce(Int64(0)){$0 &+ $1.size})).foregroundStyle(.secondary)
                Spacer()
                refresh
            }
            HStack {
                Picker("分类",selection:$hub.category) {
                    Text("全部分类").tag("")
                    ForEach(hub.library.kinds,id:\.self){k in Text(label(k)+" · "+String(hub.library.models.filter{$0.kind==k}.count)).tag(k)}
                }.labelsHidden().frame(width:180)
                TextField("按文件名筛选",text:$hub.filter)
                Button("查找新模型"){hub.section=1;hub.filter=""}.buttonStyle(.borderedProminent).tint(accent)
            }
            if list.isEmpty {ContentUnavailableView("此分类下暂无组件",systemImage:"shippingbox",description:Text("可从社区下载，或先检查工作流依赖。"))}
            else {
                List(list) { f in
                    HStack {
                        row(f.name,[label(f.kind),f.detail,f.repo].filter{!$0.isEmpty}.joined(separator:"  ·  "))
                        if !f.sha.isEmpty {Image(systemName:"checkmark.shield.fill").foregroundStyle(accent).help("已校验 "+f.sha)}
                        Text(sizeText(f.size)).monospacedDigit()
                    }.help(f.id).padding(.vertical,7)
                }.clipShape(RoundedRectangle(cornerRadius:10))
            }
            Text("模型类型和精度依据文件名推断，实际兼容性以节点和模型说明为准。").font(.caption).foregroundStyle(.secondary)
        }
    }
    var discover:some View {
        Group {
            Text("社区下载").font(.title2.bold())
            HStack {
                Picker("",selection:$hub.source) {ForEach(platforms,id:\.self){Text($0).tag($0)}}.labelsHidden().frame(width:145)
                TextField("关键词、作者/仓库或公开文件链接",text:$hub.query).onSubmit{if available {hub.search(link)}}
                Button("搜索"){hub.search(link)}.buttonStyle(.borderedProminent).tint(accent).disabled(!available || hub.query.isEmpty)
            }
            HStack {
                if hub.canBack {Button("返回搜索"){hub.back(link)}.disabled(!available)}
                if !hub.message.isEmpty {Text(hub.message).font(.caption).foregroundStyle(.secondary)}
                if !hub.files.isEmpty {Spacer()}
            }
            if !hub.files.isEmpty {
                HStack {
                    Picker("",selection:$hub.fileKind) {
                        Text("全部组件").tag("")
                        ForEach(hub.library.kinds.filter{k in hub.files.contains{$0.kind==k}},id:\.self){ k in
                            Text(label(k)+" · "+String(hub.files.filter{$0.kind==k}.count)).tag(k)
                        }
                    }.labelsHidden().frame(width:170)
                    TextField("按文件名或精度筛选，如 int8",text:$hub.filter)
                }
                List(hub.files.filter{(hub.fileKind.isEmpty || hub.fileKind==$0.kind) && (hub.filter.isEmpty || $0.path?.localizedCaseInsensitiveContains(hub.filter)==true)}) { f in
                    HStack {
                        row(f.name,[label(f.kind),f.detail,f.source ?? "",sizeText(f.size)].filter{!$0.isEmpty}.joined(separator:" · "),"shippingbox").help(f.path ?? f.name)
                        if hub.exists(f) {Text("已安装").foregroundStyle(accent)}
                        else if hub.library.jobs.contains(where:{$0.id==f.sha && $0.state != "done"}) {Button("查看任务"){hub.section=3}}
                        else {Button("下载…"){hub.review=[Selection(file:f,kind:f.kind,name:f.name)]}.disabled(!available)}
                    }.padding(.vertical,5).buttonStyle(.bordered)
                }
            } else if !hub.repos.isEmpty {
                List(hub.repos) {r in
                    HStack {
                        row(r.name,r.source+" · "+String(r.downloads)+" 次下载","folder")
                        Button("查看组件"){hub.search(link,repo:r)}.disabled(!available)
                    }.padding(.vertical,5).buttonStyle(.bordered)
                }
            } else {
                VStack(alignment:.leading,spacing:12) {
                    Text("快速查看").font(.headline)
                    ForEach(["Comfy-Org/Wan-2.2","Comfy-Org/MiniMax-H3","madebyollin/taesd"],id:\.self){repo in
                        Button {hub.source=platforms[0];hub.query=repo;hub.search(link)} label:{Label(repo,systemImage:"arrow.up.right.square")}.disabled(!available)
                    }
                    Text("仅列出可获取 SHA-256 的公开单文件权重。GGUF 需要对应的加载节点。部分模型要求登录或单独授权。").foregroundStyle(.secondary)
                }.padding(18).frame(maxWidth:.infinity,alignment:.leading).background(.background,in:RoundedRectangle(cornerRadius:12))
                Spacer()
            }
        }
    }
    var workflow:some View {
        Group {
            HStack {
                Text("工作流检查").font(.title2.bold())
                Spacer()
                Menu("服务器工作流") {
                    ForEach(hub.library.workflows,id:\.self){name in
                        Button(name){hub.check(link,server:name)}
                    }
                }.fixedSize().disabled(!available || hub.library.workflows.isEmpty)
                Button("导入 JSON…"){hub.check(link)}.disabled(!available)
            }
            Text("检查 UI 或 API 工作流中的权重引用，不会执行节点。文件名匹配不代表模型版本兼容。").foregroundStyle(.secondary)
            if !hub.flow.isEmpty {Text(hub.flow).font(.headline)}
            if !hub.message.isEmpty {Text(hub.message).foregroundStyle(.secondary)}
            if hub.needs.isEmpty {
                ContentUnavailableView("选择要检查的工作流",systemImage:"doc.text.magnifyingglass",description:Text("可直接检查 服务器 上的工作流，或选择 Mac 上的 JSON 文件。"))
            } else {
                HStack {
                    Text("已找到 \(hub.needs.filter(hub.present).count) / \(hub.needs.count) 个组件")
                    Spacer()
                    Button("一键补齐（\(hub.missing.count)）"){hub.review=hub.missing}
                        .buttonStyle(.borderedProminent).tint(accent).disabled(!available || hub.missing.isEmpty)
                }
                List(hub.needs) { r in
                    HStack {
                        row(r.name,label(r.kind)+(r.choice.map{" · "+$0.repo+" · "+sizeText($0.size)} ?? ""))
                        if hub.present(r) {Label("已安装",systemImage:"checkmark.circle.fill").foregroundStyle(accent)}
                        else if let f=r.choice {
                            if hub.library.jobs.contains(where:{$0.id==f.sha && $0.state != "done"}) {Button("查看任务"){hub.section=3}}
                            else {Button("补齐…"){hub.review=[Selection(file:f,kind:r.kind,name:r.name)]}.disabled(!available)}
                        } else {
                            Text("待确认来源").foregroundStyle(.orange)
                            Button("查找"){hub.query=(r.name as NSString).lastPathComponent;hub.section=1;hub.files=[];hub.repos=[]}
                        }
                    }.padding(.vertical,6).buttonStyle(.bordered)
                }
                Text("仅自动匹配有明确来源和校验值的组件。未识别的自定义节点、分片和插件请另行检查。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    var downloads:some View {
        Group {
            HStack {Text("下载管理").font(.title2.bold());Spacer();refresh}
            Text("下载在 服务器 后台执行。关闭 Mac 不会中断任务，暂停后可续传。").foregroundStyle(.secondary)
            if hub.library.jobs.isEmpty {
                ContentUnavailableView("尚无下载任务",systemImage:"arrow.down.circle",description:Text("在「社区下载」中查找权重，或从工作流补齐组件。"))
            } else {
                List(hub.library.jobs) {job in
                    VStack(alignment:.leading,spacing:7) {
                        HStack {
                            row(job.name,job.source+" · "+label(job.kind)+" · "+sizeText(job.received)+" / "+sizeText(job.size))
                            Text(job.title).foregroundStyle(job.state=="failed" ? .orange:accent)
                            if job.active {jobButton("暂停","pause",job.id)}
                            else if job.state != "done" {
                                jobButton("继续","resume",job.id)
                                jobButton("移除临时文件","cancel",job.id)
                            }
                        }
                        if job.state != "done" {ProgressView(value:min(1,Double(job.received)/Double(max(1,job.size)))).tint(accent)}
                        if !job.message.isEmpty {Text(job.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)}
                    }.padding(.vertical,6).buttonStyle(.bordered)
                }
            }
            Text("校验完成后自动更新组件库。已打开的 ComfyUI 画布可按 R 刷新节点定义。").font(.caption).foregroundStyle(.secondary)
        }
    }
    func jobButton(_ text:String,_ op:String,_ id:String)->some View {
        Button(text){hub.action(link,["op":op,"id":id])}.disabled(!available)
    }
    var review:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("确认下载到 服务器").font(.title2.bold())
            Text("合计 "+sizeText(hub.total)+"  ·  数据盘可用 "+sizeText(hub.library.free))
            ScrollView {
                ForEach($hub.review) { $s in
                    VStack(alignment:.leading,spacing:7) {
                        Text(s.name).font(.headline).textSelection(.enabled)
                        Text([s.file.source ?? "",s.file.repo,s.file.detail,sizeText(s.file.size)].filter{!$0.isEmpty}.joined(separator:" · "))
                        Text(s.file.path ?? s.name).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Text("SHA-256 "+s.file.sha).font(.system(size:11,design:.monospaced)).textSelection(.enabled)
                        Picker("存放目录",selection:$s.kind) {
                            Text("请选择分类").tag("")
                            ForEach(hub.library.kinds,id:\.self){k in Text(label(k)+" · "+k).tag(k)}
                        }
                        Divider()
                    }.padding(6)
                }
            }
            Text("请确认发布者、许可和架构兼容性。组件只安装到指定模型目录，不会执行社区代码或自动安装插件。").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消"){hub.review=[]}.keyboardShortcut(.cancelAction)
                Button("确认下载"){
                    let items=hub.review.map(\.dict)
                    hub.review=[]
                    hub.action(link,["op":"enqueue","items":items])
                }.buttonStyle(.borderedProminent).tint(accent)
                .disabled(!available || hub.review.contains{$0.kind.isEmpty} || hub.total>hub.library.free)
            }
        }.padding(22).frame(width:625,height:445)
    }
}

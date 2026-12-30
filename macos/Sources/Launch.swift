import SwiftUI

struct StudioFile: Decodable, Identifiable {
    let id, name, kind, sha, state: String
    let size: Int64
    var item: [String:String] { ["id":id, "name":name, "kind":kind] }
}
struct StudioSlot: Decodable, Identifiable {
    let id, title: String
    let choices: [StudioFile]
}
struct StudioProfile: Decodable, Identifiable {
    let id, title: String
    let slots: [StudioSlot]
    var maxCards:Int {8}
    var deviceSlots:[StudioSlot] {slots.filter{["model","clip","vae","audio"].contains($0.id)}}
}
struct ProfileList: Decodable { let profiles: [StudioProfile] }

struct LaunchPlan {
    let profile: StudioProfile
    let files: [StudioFile]
    let cards: [Int]
    let reuse: Int?
    var native=false
    var diffusers:Bool {
        !native && profile.id.hasPrefix("h3-") && (components["model"]?.hasSuffix("_pruned_fp8_scaled.safetensors") ?? false)
    }
    var wanParallel:Bool {!native && profile.id.hasPrefix("wan-") && cards.count>1}
    var missing: [StudioFile] { files.filter { $0.state=="missing" } }
    var components: [String:String] { Dictionary(uniqueKeysWithValues:zip(profile.slots.map(\.id),files.map(\.name))) }
    func port(in state: Snapshot) throws -> Int {
        guard !cards.isEmpty, cards.count<=profile.maxCards else {throw Problem("请核对所选显卡数量。")}
        if let reuse {
            guard state.instances.contains(where:{$0.port==reuse && $0.safe && $0.gpus==cards}) else {
                throw Problem("该实例已变化或有任务，请重新选择。")
            }
            return reuse
        }
        guard Set(cards).isSubset(of:state.gpus.filter(state.available).map(\.index)) else {
            throw Problem("选中的显卡已被占用，请重新选择。不会改用其他显卡。")
        }
        guard let port=state.instances.filter({!$0.live && $0.status != "端口被占用"}).map(\.port).min()
        else {throw Problem("没有空闲工作台，请复用空闲实例或等待任务完成。")}
        return port
    }
    func prepareRequest(port:Int) -> [String:Any] {
        ["op":"prepare","preset":profile.id,"gpus":cards,"components":components,"port":port,"native":native]
    }
    func canvas(offset:Int,port:Int,filename:String) throws -> URL {
        guard ports.contains(port), [10000,20000,30000,40000].contains(offset),
              filename.hasPrefix("FilmStudio-"+profile.id+"-"),
              filename.range(of:"^FilmStudio-[a-z0-9-]+[.]json$",options:.regularExpression) != nil,
              let url=URL(string:"http://127.0.0.1:\(port+offset)/?filmstudio="+filename)
        else {throw Problem("画布地址无效。")}
        return url
    }
}

@MainActor final class StudioLauncher: ObservableObject {
    @Published var profiles=[StudioProfile]()
    @Published var native=false
    @Published var key="wan-fast"
    @Published var choices=[String:String]()
    @Published var reuse:Int?
    @Published var loading=false
    @Published var running=false
    @Published var waiting=false
    @Published var note=""
    @Published var error=""
    @Published var review:LaunchPlan?
    private var task:Task<Void,Never>?
    var openCanvas: (URL)->Bool = {NSWorkspace.shared.open($0)}
    var profile:StudioProfile? {profiles.first{$0.id==key}}
    func chosen(_ slot:StudioSlot)->StudioFile? {
        slot.choices.first{$0.id==choices[slot.id]} ?? slot.choices.first{$0.state=="ready"} ?? slot.choices.first
    }
    func refresh(_ m:Model) async {
        guard m.online, !loading, !running else {return}
        loading=true
        defer {loading=false}
        do {
            let list:ProfileList=try await m.link.hubRequest(["op":"profiles"])
            guard !Task.isCancelled else {return}
            profiles=list.profiles
            error=""
        } catch {if !Task.isCancelled {self.error=error.localizedDescription}}
    }
    func makePlan(_ m:Model)->LaunchPlan? {
        guard let profile else {return nil}
        let files=profile.slots.compactMap(chosen)
        let cards=reuse.map {p in m.state.instances.first{$0.port==p}?.gpus ?? []} ?? m.selected.sorted()
        guard files.count==profile.slots.count else {return nil}
        let selected=m.state.gpus.filter{cards.contains($0.index)}
        let needsNative=selected.contains{($0.capability ?? 0)<8 || (profile.id.hasPrefix("wan-") && ($0.total_mb-$0.used_mb)<16384)}
        return LaunchPlan(profile:profile,files:files,cards:cards,reuse:reuse,native:native || needsNative)
    }
    func request(_ plan:LaunchPlan,_ m:Model) {
        error="";note=""
        do {
            _ = try plan.port(in:m.state)
            if let file=plan.files.first(where:{$0.state=="conflict"}) {
                throw Problem("请先核对未校验或重复的文件 "+file.name)
            }
            if !plan.missing.isEmpty {review=plan;return}
            launch(plan,m)
        } catch {self.error=error.localizedDescription}
    }
    func cancelWait() {if waiting {task?.cancel()}}
    private func download(_ plan:LaunchPlan,_ m:Model) async throws {
        waiting=true
        defer {waiting=false}
        note="正在检查下载队列…"
        var lib:ModelLibrary=try await m.link.hubRequest(["op":"status"])
        let items=plan.missing.filter{f in
            !lib.models.contains{$0.sha==f.sha} && !lib.jobs.contains{$0.id==f.sha && $0.state != "done"}
        }
        try Task.checkCancellation()
        if !items.isEmpty {
            lib=try await m.link.hubRequest(["op":"enqueue","items":items.map(\.item)])
        }
        while true {
            try Task.checkCancellation()
            let pending=plan.missing.filter{f in !lib.models.contains{$0.name==f.name && $0.kind==f.kind && $0.sha==f.sha}}
            if pending.isEmpty {return}
            let jobs=lib.jobs.filter{j in pending.contains{$0.sha==j.id}}
            if let stopped=jobs.first(where:{!$0.active}) {
                throw Problem(stopped.name+" · "+stopped.title+" "+stopped.message+"。请在模型中心检查后重新启动。")
            }
            guard pending.count==jobs.count else {throw Problem("未找到对应下载任务，请刷新组件后重试。")}
            let bytes=jobs.reduce(Int64(0)){$0+max(0,$1.size-$1.received)}
            note="正在直连下载并校验 · 剩余 "+sizeText(bytes)+" · 暂不占用显卡"
            try await Task.sleep(for:.seconds(5))
            lib=try await m.link.hubRequest(["op":"status"])
        }
    }
    func launch(_ plan:LaunchPlan,_ m:Model) {
        guard !running, m.online, !m.busy else {return}
        running=true;m.launching=true;error="";note=""
        let server=m.settings.serverID
        task=Task {
            defer {running=false;m.launching=false;task=nil}
            do {
                let resources:[String:Any]=["gpus":plan.cards,"preset":plan.profile.id,"native":plan.native]
                if plan.reuse==nil {
                    struct Budget:Decodable {var native:Bool;var low:Bool}
                    let policy=try await JSONDecoder().decode(Budget.self,from:m.api.data("/api/assess",body:resources))
                    guard policy.native==plan.native else {throw Problem("设备状态已变化，请重选显卡。")}
                }
                if !plan.missing.isEmpty {
                    try await download(plan,m)
                    let list:ProfileList=try await m.link.hubRequest(["op":"profiles"])
                    profiles=list.profiles
                }
                try Task.checkCancellation()
                guard server==m.settings.serverID,m.online,!m.busy,await m.api.healthy() else {throw Problem("连接已改变，请重试。")}
                let port=try plan.port(in:await m.api.status())
                if plan.reuse==nil {
                    note="正在启动工作台 \(port)，等待 ComfyUI 就绪…"
                    struct Reply:Decodable {let ok:Bool;let message:String}
                    let reply=try await JSONDecoder().decode(Reply.self,from:m.api.data("/api/start",body:resources.merging(["port":port]) {a,_ in a}))
                    guard reply.ok else {throw Problem(reply.message)}
                    for _ in 0..<90 {
                        try await Task.sleep(for:.seconds(2))
                        let fresh=try await m.api.status()
                        guard let instance=fresh.instances.first(where:{$0.port==port}),instance.live,instance.gpus==plan.cards
                        else {throw Problem("实例启动失败或显卡已变化，请查看工作台日志。")}
                        if instance.ready {break}
                    }
                }
                let latest=try await m.api.status()
                guard latest.instances.contains(where:{$0.port==port && $0.safe && $0.gpus==plan.cards})
                else {throw Problem("工作台未就绪或有任务，已保留当前实例。")}
                m.state=latest
                reuse=port
                m.selected.removeAll()
                note="正在核对模型、分配设备并生成画布…"
                struct Result:Decodable {let filename:String}
                let result:Result=try await m.link.hubRequest(plan.prepareRequest(port:port))
                guard m.online, server==m.settings.serverID else {throw Problem("连接已变化，请复用已启动的实例重试。")}
                let url=try plan.canvas(offset:m.api.offset,port:port,filename:result.filename)
                guard openCanvas(url) else {throw Problem("请从工作台打开 "+result.filename)}
                note="工作台 \(port) 已就绪 · 在 ComfyUI 中编辑后点击运行"
                m.log(note+" · "+result.filename)
            } catch is CancellationError {note="已取消自动打开。下载任务可在模型中心管理。"}
            catch {note="";self.error=error.localizedDescription;m.log(self.error)}
        }
    }
}

struct LaunchControls: View {
    @ObservedObject var m:Model
    @ObservedObject var launcher:StudioLauncher
    @State private var expanded=false
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("创作配置").font(.title3.bold())
                if launcher.loading || launcher.running {ProgressView().controlSize(.small)}
                Spacer()
                Button {Task {await launcher.refresh(m)}} label:{Label("刷新组件",systemImage:"arrow.clockwise")}
                    .disabled(!m.online || launcher.loading || launcher.running)
            }
            if launcher.profiles.isEmpty && !launcher.loading && launcher.error.isEmpty {
                Text(m.online ? "正在获取服务器组件…" : "连接后可选择工作流和模型组件。").foregroundStyle(.secondary)
            }
            if let plan=launcher.makePlan(m) {
                selectors(plan)
                components(plan)
                allocation(plan)
            }
            if !launcher.error.isEmpty {Text(launcher.error).foregroundStyle(.orange).textSelection(.enabled)}
            if !launcher.note.isEmpty {
                HStack {Text(launcher.note).foregroundStyle(.secondary);if launcher.waiting {Button("取消等待"){launcher.cancelWait()}}}
            }
        }
        .padding(16).background(.background,in:RoundedRectangle(cornerRadius:12))
        .sheet(item:$launcher.review) {plan in confirmation(plan)}
    }
    func selectors(_ plan:LaunchPlan)->some View {
        HStack(spacing:12) {
            Picker("模型与工作流",selection:$launcher.key) {
                ForEach(launcher.profiles){p in Text(p.title).tag(p.id)}
            }.onChange(of:launcher.key){_,_ in launcher.choices=[:];launcher.error="";launcher.note=""}
            Picker("引擎",selection:$launcher.native) {
                Text("自动").tag(false)
                Text("ComfyUI 原生").tag(true)
            }.fixedSize().help("自动模式为 H3 剪枝 FP8 使用 Diffusers，为多卡 Wan 5B 使用序列并行。原生模式保留标准加载器。")
            if let port=launcher.reuse {
                Button("复用 \(port)  ×"){launcher.reuse=nil;launcher.note=""}
            }
            Button("部署并打开画布"){launcher.request(plan,m)}
                .buttonStyle(.borderedProminent).tint(Color.teal).controlSize(.large)
                .disabled(!m.online || m.busy || launcher.loading || plan.cards.isEmpty || plan.cards.count>plan.profile.maxCards)
        }.disabled(launcher.running)
    }
    func components(_ plan:LaunchPlan)->some View {
        DisclosureGroup(isExpanded:$expanded) {
            Grid(alignment:.leading,horizontalSpacing:14,verticalSpacing:8) {
                ForEach(plan.profile.slots) {slot in
                    if let f=launcher.chosen(slot) {
                        GridRow {
                            Text(slot.title).foregroundStyle(.secondary)
                            Picker(slot.title,selection:Binding(get:{f.id},set:{launcher.choices[slot.id]=$0})) {
                                ForEach(slot.choices){item in Text(item.name).tag(item.id)}
                            }.labelsHidden().help(f.name).disabled(launcher.running || slot.choices.count==1)
                            Text(sizeText(f.size)).monospacedDigit()
                            Text(f.state=="ready" ? "已校验" : (f.state=="missing" ? "待补齐":"需核对"))
                                .foregroundStyle(f.state=="ready" ? Color.teal:Color.orange)
                        }
                    }
                }
            }.padding(.top,8)
        } label: {
            Text("模型与组件 · \(plan.files.count) 项"+(plan.missing.isEmpty ? "" : " · 需补齐 "+sizeText(plan.missing.reduce(Int64(0)){$0+$1.size})))
        }
    }
    @ViewBuilder func allocation(_ plan:LaunchPlan)->some View {
        if !plan.cards.isEmpty {
            let h3=plan.profile.id.hasPrefix("h3-")
            let multi=plan.cards.count>1
            let parallel=plan.wanParallel || plan.diffusers
            let cards=(parallel ? plan.cards : Array(plan.cards.prefix(1))).map(String.init).joined(separator:"、")
            let strategy=plan.diffusers ? "Diffusers · "+(multi ? "张量并行" : "分层加载") :
                (plan.wanParallel ? "Wan 序列并行" : "ComfyUI 原生")
            Label(strategy+" · 主模型使用 GPU "+cards,systemImage:"cpu").foregroundStyle(Color.teal)
            Text(plan.profile.deviceSlots.enumerated().dropFirst().map {i,s in
                s.title+" → GPU "+String(plan.cards[min(i,plan.cards.count-1)])
            }.joined(separator:"     ")).foregroundStyle(.secondary).font(.callout)
            if m.state.gpus.contains(where:{plan.cards.contains($0.index) && $0.total_mb-$0.used_mb < 16384}) {
                Text("低显存模式 · 组件按需卸载，建议先生成短片。").font(.caption).foregroundStyle(.secondary)
            }
            if plan.diffusers {
                Text("按每张卡的剩余显存分配主模型，按需逐层卸载。请保持 turbo_mode 关闭。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if h3 || (!parallel && multi) {
                Text("原生模式主模型使用第一张卡，其他组件按上方分配。").font(.caption).foregroundStyle(.secondary)
            }
        } else {Text("选择上方空闲显卡，或在下方复用已就绪的工作台。").foregroundStyle(.secondary)}
    }
    func confirmation(_ plan:LaunchPlan)->some View {
        VStack(alignment:.leading,spacing:14) {
            Text("补齐模型后自动打开画布").font(.title2.bold())
            Text(plan.profile.title+" · GPU "+plan.cards.map(String.init).joined(separator:"、"))
            ForEach(plan.missing){f in HStack {Text(f.name).lineLimit(1).truncationMode(.middle);Spacer();Text(sizeText(f.size))}}
            Text("优先直连 ModelScope，使用相同 SHA-256 的权重或 HF 镜像。已有任务会复用。下载后重新检查显卡，不会抢占或换卡。").foregroundStyle(.secondary)
            if plan.profile.id.hasPrefix("h3-") {SwiftUI.Link("查看 MiniMax H3 许可",destination:URL(string:"https://huggingface.co/MiniMaxAI/MiniMax-H3/blob/main/LICENSE")!)}
            HStack {
                Button("取消"){launcher.review=nil}.keyboardShortcut(.cancelAction)
                Spacer()
                Button("确认补齐 "+sizeText(plan.missing.reduce(Int64(0)){$0+$1.size})){launcher.review=nil;launcher.launch(plan,m)}
                    .buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width:620)
    }
}

extension LaunchPlan:Identifiable { var id:String {profile.id} }

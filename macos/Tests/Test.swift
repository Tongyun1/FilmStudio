import SwiftUI

@main struct Tests {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1])
        let api = API()
        api.offset = Int(CommandLine.arguments[2])! - 8180
        let ok = await api.healthy()
        precondition(ok)
        let state = try await api.status()
        precondition(state.gpus.count==8 && state.instances.count==4 && !state.instances[0].safe)
        let items = try await api.exports()
        precondition(items.count==70 && !items[0].ready)
        _ = try await api.data("/api/start",body:["port":8189,"gpus":[0,1]])
        do {_ = try await api.data("/redirect");fatalError()} catch {}
        print("PASS status, queue, pagination, POST origin, no redirects")
        precondition(Model.newer("v1.10.0",than:"1.9.9"))
        for tag in ["v1.4.1","1.6.0","v1.6.0-beta","v1.5.0","https://example.org"] {
            precondition(!Model.newer(tag,than:"1.5.0"))
        }
        let key=(Data([0,0,0,11])+Data("ssh-ed25519".utf8)+Data([0,0,0,32])+Data(repeating:7,count:32)).base64EncodedString()
        precondition(Link.keyFromScan("example.org ssh-ed25519 "+key)==key)
        precondition(Link.keyFromScan("example.org ssh-ed25519 AAAA")==nil)
        let verified = try await api.verify(items[1])
        precondition(verified == items[1])
        var s = Settings(host:"example.org", user:"artist")
        let privateConfig = root.appendingPathComponent("临时 配置")
        try s.sshConfig(offset:20000).write(to:privateConfig,atomically:true,encoding:.utf8)
        s.host = "bad\nProxyCommand false"
        precondition((try? s.sshConfig()) == nil)
        s = Settings()
        precondition(s.host.isEmpty && s.user.isEmpty)
        let old=try JSONDecoder().decode(Settings.self,from:Data(#"{"host":"example.org","user":"artist","port":"22","identity":"~/.ssh/id_rsa","auto":true,"audio":false,"photos":false,"destination":"/tmp/out"}"#.utf8))
        precondition(old.method == .key && old.serverID==digest("artist@example.org:22"))
        var configured=old
        let blocked=Model()
        blocked.settings=old
        blocked.restart()
        precondition(blocked.showSettings && !blocked.online)
        precondition((try? blocked.apply(old)) == nil)
        for bad in ["","/","~","~/", "relative", "~/x/..", "/tmp/a//b", "/tmp/a;id", "~/$(id)", "~/a\nb"] {
            precondition(!LinuxPaths.valid(bad))
        }
        configured.directories.program="~/apps/电影 工坊"
        configured.directories.data="~/apps/电影 工坊/releases"
        precondition(configured.directories.problem != nil)
        configured.directories.data="/mnt/vol/影片"
        precondition((try? configured.deploymentPaths()) == nil)
        try configured.directories.confirm(for:old.serverID)
        let restored=try JSONDecoder().decode(Settings.self,from:JSONEncoder().encode(configured))
        precondition(restored.serverID==old.serverID && (try? restored.deploymentPaths()) != nil)
        configured.directories.data="~/else"
        precondition((try? configured.deploymentPaths()) == nil)
        configured=restored;configured.port="2200"
        precondition((try? configured.deploymentPaths()) == nil)
        print("PASS mandatory Linux paths, server binding and reconnect")
        let login=try Settings.imported("ssh -p 2222 root@example.org",into:old)
        precondition(login.method == .password && login.port=="2222" && login.user=="root")
        let keyed=try Settings.imported("ssh -i ~/.ssh/id_rsa -p2222 -l root example.org",into:old)
        precondition(keyed.method == .key && keyed.serverID==login.serverID)
        let alias=try Settings.imported("ssh example-gpu",into:old)
        let resolved=try alias.resolving("user root\nhostname example.org\nport 2222\n")
        precondition(resolved.method == .config && resolved.host=="example.org" && resolved.serverID != keyed.serverID)
        precondition(Settings.aliases(in:"Host gpu1 gpu2 # note\nHost * !skip ?gpu\nHost=gpu1") == ["gpu1","gpu2"])
        let args=try login.masterArguments(socket:"test")
        precondition(args.contains("PubkeyAuthentication=no") && args.contains("StrictHostKeyChecking=ask"))
        let channel=try login.sshConfig(socket:"test")
        precondition(channel.contains("ProxyCommand /usr/bin/false") && !channel.contains("IdentityFile"))
        for value in ["ssh -o ProxyCommand=id demo","ssh -p0 root@example.org","ssh -p 99999 root@example.org",
                      "ssh demo;id","ssh demo echo","ssh root@demo\nid","ssh -i $(x) root@host","ssh -F config demo",
                      "ssh -L8080:localhost:80 demo","scp foo demo","ssh root@-oProxyCommand"] {
            precondition((try? Settings.imported(value,into:old))==nil)
        }
        var list=ServerList([old,login],active:keyed)
        precondition(list.entries.count==2 && list.entries.last==keyed)
        list.upsert(resolved)
        list.remove(keyed.serverID)
        precondition(list.entries==[old,resolved])
        print("PASS legacy profile, SSH import, alias isolation, authentication and server switching")
        let c = Clip(rel:"8188/验收/镜头 '一' 01.mp4",bytes:9,mtime_ns:"1000",ready:true)
        var db = Inventory()
        db.discover(items,settings:s)
        precondition(db.pending.isEmpty)
        db.discover(items+[c],settings:s)
        db.discover(items+[c],settings:s)
        precondition(db.pending == [c])
        let stored = root.appendingPathComponent("ledger")
        try save(db,to:stored)
        db = try read(Inventory.self,at:stored)
        precondition(db.pending == [c])
        for invalid in ["/Users/x.mp4","../x.mp4","x/../y.mp4","a//y.mp4","a\0b.mp4","b.app","x/\nx.mov","-x.mov"] {
            precondition(!Clip(rel:invalid,bytes:1,mtime_ns:"0",ready:true).valid)
        }
        print("PASS first-run baseline, persisted queue, unsafe names")
        let src = root.appendingPathComponent("源 目录")
        let destination = root.appendingPathComponent("素材")
        let file = src.appendingPathComponent(c.rel)
        try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        let original = Data("123456789".utf8)
        try original.write(to:file)
        let firstServer=try Transfer(c,destination:destination.path,serverID:old.serverID)
        let secondServer=try Transfer(c,destination:destination.path,serverID:login.serverID)
        precondition(firstServer.part != secondServer.part)
        let copy = try Transfer(c,destination:destination.path)
        try Data("1234".utf8).write(to:copy.part)
        let rsync = Process()
        rsync.executableURL = URL(fileURLWithPath:"/usr/bin/rsync")
        rsync.arguments = copy.arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = root.path+":/usr/bin:/bin";env["TEST_SOURCE"] = src.path
        rsync.environment = env
        try rsync.run();rsync.waitUntilExit()
        precondition(rsync.terminationStatus==0)
        let content = try Data(contentsOf:copy.part)
        precondition(content == original)
        do {_ = try copy.publish(verified:nil);fatalError()} catch {}
        let target = try copy.publish(verified:c)
        let second = try Transfer(c,destination:destination.path)
        try Data("different".utf8).write(to:second.part)
        let target2 = try second.publish(verified:c)
        let check = try Data(contentsOf:target)
        precondition(target != target2 && check==original)
        db.finish(c,path:target.path)
        db.discover(items+[c],settings:s)
        precondition(db.pending.isEmpty)
        try fm.createSymbolicLink(at:destination.appendingPathComponent("escape"),withDestinationURL:root)
        let bad = Clip(rel:"escape/clip.mov",bytes:1,mtime_ns:"1",ready:true)
        let other = try Transfer(bad,destination:destination.path)
        try Data([0]).write(to:other.part)
        do {_ = try other.publish(verified:bad);fatalError()} catch {}
        let huge = Clip(rel:"large.mp4",bytes:1<<51,mtime_ns:"1",ready:true)
        precondition((try? Transfer(huge,destination:destination.path)) == nil)
        print("PASS real rsync partial/Unicode, version check, collision, symlink and low space")
        var removed=db
        removed.forget(c)
        precondition(removed.completed[c.id]==nil && !removed.pending.contains(c))
        let launcher=StudioLauncher()
        let slots=["model","clip","vae"].map {name in
            StudioSlot(id:name,title:name,choices:[StudioFile(id:name,name:name+".safetensors",kind:name,sha:name,state:"ready",size:100)])
        }
        let profile=StudioProfile(id:"wan-fast",title:"Wan 2.2 · 图生视频 · 快速试片",slots:slots)
        launcher.profiles=[profile]
        let plan=LaunchPlan(profile:profile,files:slots.map{$0.choices[0]},cards:[0,1],reuse:nil)
        let port=try plan.port(in:state)
        precondition(port==8189 && plan.components["vae"]=="vae.safetensors")
        let url=try plan.canvas(offset:30000,port:port,filename:"FilmStudio-wan-fast-1234567890abcdef1234.json")
        precondition(url.port==38189 && url.host=="127.0.0.1")
        precondition((try? plan.canvas(offset:30000,port:port,filename:"../escape"))==nil)
        var occupied=state
        occupied.gpus[0].idle=false
        precondition((try? plan.port(in:occupied))==nil)
        var gpu=state.gpus[2]
        gpu.used_mb=499
        precondition(state.available(gpu))
        gpu.util=1
        gpu.idle=false
        precondition(!state.available(gpu) && state.unavailableReason(gpu)=="计算中")
        gpu.util=0
        gpu.used_mb=500
        precondition(!state.available(gpu) && state.unavailableReason(gpu)=="显存占用")
        gpu.index=6
        gpu.used_mb=6
        gpu.idle=true
        precondition(!state.available(gpu) && state.unavailableReason(gpu)=="实例 8188")
        gpu.index=2
        gpu.used_mb=1024
        precondition(state.available(gpu))
        gpu.reason="计算进程";gpu.idle=false
        precondition(state.unavailableReason(gpu)=="计算进程")
        let h3=StudioProfile(id:"h3-r2v",title:"MiniMax H3 · 参考图生视频",slots:[slots[0]])
        let fp8=StudioFile(id:"ref",name:"minimax_h3_ref2va_pruned_fp8_scaled.safetensors",kind:"model",sha:"ref",state:"ready",size:100)
        var ref=LaunchPlan(profile:h3,files:[fp8],cards:[0],reuse:nil)
        precondition(ref.diffusers && plan.wanParallel)
        ref.native=true
        precondition(!ref.diffusers && ref.prepareRequest(port:8188)["native"] as? Bool==true)
        print("PASS GPU availability, utilization and ownership labels, Diffusers and native selection")
        let reuse=LaunchPlan(profile:profile,files:plan.files,cards:[6,7],reuse:8188)
        precondition((try? reuse.port(in:state))==nil)
        occupied.instances[0].count=0
        let reused=try reuse.port(in:occupied)
        precondition(reused==8188)
        print("PASS automatic port selection, occupied GPU, queue and launch URL")
        if CommandLine.arguments.contains("--render") {
            _ = NSApplication.shared
            let model = Model()
            model.api.offset = api.offset
            model.state = state; model.online = true; model.status = "已连接"; model.lastOK = Date()
            model.selected = [0,1]; model.target = 8189
            model.control("stop",8188)
            precondition(!model.busy)

            model.selected = [0,1]
            model.state.instances[0].count=0
            model.state.gpus[2].idle=false
            model.state.gpus[2].util=1
            model.state.gpus[3].idle=false
            model.state.gpus[3].used_mb=500
            model.state.gpus[6].util=100
            model.settings.destination=home.appendingPathComponent("Movies/电影工坊/成片").path
            model.clips=[c]
            model.inventory=db
            let v = NSHostingView(rootView:StudioView(m:model,preview:launcher))
            v.frame = NSRect(x:0,y:0,width:1060,height:790)
            let w = NSWindow(contentRect:v.frame,styleMask:[.borderless],backing:.buffered,defer:false)
            w.contentView = v
            v.layoutSubtreeIfNeeded()
            if let image = v.bitmapImageRepForCachingDisplay(in:v.bounds) {
                v.cacheDisplay(in:v.bounds,to:image)
                try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/preview.png"))
            }
            let library=NSHostingView(rootView:StudioView(m:model,preview:launcher).library)
            library.frame=NSRect(x:0,y:0,width:940,height:460)
            w.contentView=library
            library.layoutSubtreeIfNeeded()
            if let image=library.bitmapImageRepForCachingDisplay(in:library.bounds) {
                library.cacheDisplay(in:library.bounds,to:image)
                try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/library.png"))
            }
            let settings=NSHostingView(rootView:Preferences(m:model,draft:login))
            settings.frame=NSRect(x:0,y:0,width:765,height:642)
            w.contentView=settings
            settings.layoutSubtreeIfNeeded()
            if let image=settings.bitmapImageRepForCachingDisplay(in:settings.bounds) {
                settings.cacheDisplay(in:settings.bounds,to:image)
                try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/servers.png"))
            }
            print("PASS UI and control guards")
        }
    }
}

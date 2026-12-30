import Foundation

// Explicit live test. Uses an existing SSH tunnel. Starts only the requested free GPUs.
// Does not enqueue downloads, submit prompts or stop any instance.
@main struct LaunchLive {
    @MainActor static func main() async throws {
        let args=CommandLine.arguments
        guard args.count>=4, let offset=Int(args[1]), [10000,20000,30000,40000].contains(offset) else {
            throw Problem("提供本地端口偏移、工作流 ID 和显卡编号")
        }
        let model=Model(), launcher=StudioLauncher()
        model.api.offset=offset
        model.online=true
        model.state=try await model.api.status()
        await launcher.refresh(model)
        launcher.key=args[2]
        model.selected=Set(args.dropFirst(3).compactMap {Int($0)})
        guard let plan=launcher.makePlan(model),plan.cards.count==args.count-3,plan.files.allSatisfy({$0.state=="ready"}) else {
            throw Problem("尚未就绪 "+launcher.error)
        }
        var canvas:URL?
        launcher.openCanvas={canvas=$0;return true}
        launcher.request(plan,model)
        while launcher.running {try await Task.sleep(for:.milliseconds(200))}
        if let canvas {print(canvas.absoluteString)}
        else {print(launcher.error);exit(1)}
    }
}

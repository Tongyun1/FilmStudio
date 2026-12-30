import Foundation

@main struct HubLive {
    @MainActor static func main() async throws {
        let link = Link()
        let inventory:ModelLibrary = try await link.hubRequest(["op":"status"])
        print("服务器 inventory:",inventory.models.count,"weights,",inventory.kinds.count,"categories")
        struct Flow:Decodable { let needs:[Requirement] }
        for filename in inventory.workflows.prefix(2) {
            let flow:Flow = try await link.hubRequest(["op":"workflow","filename":filename])
            print(filename,flow.needs.filter(\.installed).count,"/",flow.needs.count)
        }
        let test:[String:Any] = ["nodes":[["type":"VAELoader","properties":["models":[["name":"taesd_decoder.safetensors","url":"https://huggingface.co/madebyollin/taesd/resolve/main/taesd_decoder.safetensors","directory":"vae_approx"]]]]]]
        let result:Flow = try await link.hubRequest(["op":"workflow","workflow":test])
        print("Missing public file resolved:",result.needs.first?.choice?.name ?? "no match")
        struct Search:Decodable { let files:[Weight], repos:[SourceRepo] }
        for (source,q) in [("Hugging Face","Comfy-Org/MiniMax-H3"),("ModelScope","Comfy-Org/Wan-2.2"),("Civitai","1817671")] {
            let data:Search = try await link.hubRequest(["op":"search","source":source,"query":q])
            print(source,q,data.files.count,"files",Set(data.files.map(\.kind)).sorted())
        }
    }
}

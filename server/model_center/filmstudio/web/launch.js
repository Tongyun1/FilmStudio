import { app } from "../../scripts/app.js";
import { api } from "../../scripts/api.js";

const url = new URL(location.href);
const name = url.searchParams.get("filmstudio");
if (/^FilmStudio-(wan-fast|wan-quality|h3-i2v|h3-t2v|h3-r2v)-[a-f0-9]{20}(-[a-f0-9]{8})?\.json$/.test(name)) {
    let started = false;
    async function openPrepared() {
        if (started) return;
        started = true;
        try {
            const response = await api.getUserData("workflows/" + name);
            if (!response.ok) throw new Error("HTTP " + response.status);
            const graph = await response.json();
            if (!graph.extra?.filmstudio) throw new Error("工作流标记缺失");
            const loaded = await app.loadGraphData(graph, true, true, name);
            if (loaded === false) throw new Error("ComfyUI 未加载工作流");
            url.searchParams.delete("filmstudio");
            history.replaceState(history.state, "", url);
        } catch (err) {
            alert("自动打开失败，请从工作流列表选择 " + name + "\n" + err.message);
        }
    }
    app.registerExtension({
        name: "FilmStudio.Launch",
        afterLoadGraph() { setTimeout(openPrepared, 0); },
        setup() { setTimeout(openPrepared, 5000); }
    });
}

// Integration test against the app's loopback tunnel. No queue submission.
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
(async () => {
    const [port, filename] = process.argv.slice(2);
    assert(/^[1-4]81(88|89|90|91)$/.test(port));
    assert(/^FilmStudio-[a-z0-9-]+\.json$/.test(filename));
    const browser = await chromium.launch({channel:"chrome", args:["--no-proxy-server"]});
    try {
        const page = await browser.newPage();
        page.on("dialog", d => { console.error(d.message()); d.dismiss(); });
        page.on("pageerror", e => console.error(e.message.slice(0,200)));
        page.on("console", m => { if(m.type()==="error") console.error(m.text().slice(0,200)); });
        await page.goto("http://127.0.0.1:"+port+"/?filmstudio="+filename);
        await page.waitForFunction(() => !location.search.includes("filmstudio="),null,{timeout:45000});
        await page.waitForTimeout(2000);
        const result = await page.evaluate(async () => {
            const {app} = await import("/scripts/app.js");
            return (await app.graphToPrompt()).output;
        });
        const nodes=Object.values(result);
        assert(nodes.some(n=>n.class_type==="SaveVideo"));
        console.log(nodes.filter(n=>n.class_type.startsWith("Select")||n.class_type.endsWith("Loader")));
        fs.writeFileSync("macos/.build/"+filename,JSON.stringify(result,null,2));
        console.log("PASS canvas",filename,nodes.length);
    } finally {await browser.close();}
})().catch(e=>{console.error(e.message);process.exitCode=1});

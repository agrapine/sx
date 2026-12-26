// What the clipboard gets of a secret field (secure.sx) in Firefox, which sends
// the copy and the cut of a password field to the page, as Chromium does not.
import assert from "node:assert/strict";
import {createRequire} from "node:module";
import {copyFileSync, mkdirSync, mkdtempSync, rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join, resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const {firefox} = createRequire(import.meta.url)("playwright");
const library = process.env.SX_STDLIB_PATH ?? fileURLToPath(new URL("../../library", import.meta.url));
const {build} = await import(pathToFileURL(resolve(library, "modules/platform/browser/build.mjs")));
const sx = process.argv[2] ?? process.env.SX ?? "sx";
const work = mkdtempSync(join(tmpdir(), "sx-browser-secure-"));
const out = join(work, "site"), assets = join(work, "assets");

async function check(browser) {
    const page = await browser.newPage({viewport: {width: 400, height: 300}});
    const output = [], errors = [];
    page.on("pageerror", e => errors.push(e.message));
    page.on("console", event => {
        if (event.type() === "error") errors.push(event.text());
        if (event.type() === "log") output.push(event.text());
    });
    await page.route("http://localhost/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name !== "/") return route.fulfill({path: join(out, name)});
        return route.fulfill({contentType: "text/html", body: `
            <style>body,canvas {margin:0; width:100vw; height:100vh; display:block}</style>
            <canvas></canvas>
            <script type="module">
                import {start} from "./host.js";
                window.held = [];
                for (const type of ["copy", "cut"]) {
                    window.addEventListener(type, e => held.push([type, e.clipboardData.getData("text/plain")]));
                }
                await start(document.querySelector("canvas"));
            </script>`});
    });
    await page.goto("http://localhost/");
    const frames = () => page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(done)))));
    const reads = async line => {
        for (let i = 0; i < 100 && output.at(-1) !== line; i++) await frames();
        assert.equal(output.at(-1), line, JSON.stringify({errors, output}));
    };
    while (!output.length && !errors.length) await frames();
    await page.mouse.click(40, 25);
    await page.waitForFunction(() => document.activeElement.type === "password");
    await page.keyboard.type("hunter2");
    await reads("hunter2 7..7");
    await page.keyboard.press("ControlOrMeta+KeyA");
    await reads("hunter2 0..7");
    await page.keyboard.press("ControlOrMeta+KeyC");
    await page.keyboard.press("ControlOrMeta+KeyX");
    await frames();
    assert.deepEqual(await page.evaluate(() => window.held), [["copy", ""], ["cut", ""]]);
    await reads("hunter2 0..7");
    assert.deepEqual(errors, []);
}

try {
    mkdirSync(assets);
    copyFileSync(new URL("../../examples/ui/fonts/roboto-variable-subset.ttf", import.meta.url), join(assets, "font.ttf"));
    build({sx, main: fileURLToPath(new URL("secure.sx", import.meta.url)), out, assets});
    const browser = await firefox.launch({executablePath: process.env.FIREFOX});
    try {
        await check(browser);
        console.log("Firefox", browser.version(), "passed the SX secret field check");
    } finally {
        await browser.close();
    }
} finally {
    rmSync(work, {recursive: true, force: true});
}

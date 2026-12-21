import assert from "node:assert/strict";
import {createRequire} from "node:module";
import {mkdirSync, mkdtempSync, rmSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join, resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const {chromium} = createRequire(import.meta.url)("playwright");
const library = process.env.SX_STDLIB_PATH ?? fileURLToPath(new URL("../../library", import.meta.url));
const {build} = await import(pathToFileURL(resolve(library, "modules/platform/browser/build.mjs")));
const sx = process.argv[2] ?? process.env.SX ?? "sx";
const main = fileURLToPath(new URL("platform.sx", import.meta.url));
const highmem = fileURLToPath(new URL("highmem.sx", import.meta.url));
const work = mkdtempSync(join(tmpdir(), "sx-browser-check-"));
const out = join(work, "site");
const highOut = join(work, "highmem");
const assets = join(work, "assets");

async function check(browser) {
    const page = await browser.newPage({
        viewport: {width: 400, height: 600}, hasTouch: true, deviceScaleFactor: 2, reducedMotion: "reduce",
    });
    const output = [], errors = [];
    page.on("pageerror", e => errors.push(e.message));
    page.on("console", event => {
        if (event.type() === "error") errors.push(event.text());
        if (event.type() === "log") output.push(event.text());
    });
    await page.route("http://sx.test/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name === "/") {
            return route.fulfill({contentType: "text/html", body: `
                <style>body,canvas {margin:0; width:100vw; height:100vh; display:block}</style>
                <canvas></canvas>
                <script type="module">
                    import {start} from "./host.js";
                    const canvas = document.querySelector("canvas");
                    window.contacts = [];
                    canvas.addEventListener("pointerdown", e => contacts.push(e.pointerId));
                    window.app = await start(canvas);
                </script>`});
        }
        return route.fulfill({path: join(out, name)});
    });
    async function expect(line) {
        if (!output.includes(line)) {
            await page.waitForEvent("console", {predicate: e => e.text() === line, timeout: 5000})
                .catch(() => assert.fail(JSON.stringify({expected: line, errors, output})));
        }
    }
    await page.goto("http://sx.test/");
    await expect("storage and assets true");
    await expect("motion true");
    await expect("paint 800 1200 2.0 255 0 255 0 893");
    await page.evaluate(() => window.app.memory.grow(2));
    await page.setViewportSize({width: 700, height: 950});
    await expect("paint 1400 1900 2.0 255 0 255 0 893");

    await page.mouse.move(43, 77);
    await page.mouse.down();
    await page.mouse.move(123, 177);
    await page.mouse.up();
    const [mouse] = await page.evaluate(() => window.contacts);
    await expect(`down ${mouse} 43.0 77.0 .mouse`);
    await expect(`move ${mouse} 80.0 100.0`);
    await expect(`up ${mouse}`);

    const cdp = await page.context().newCDPSession(page);
    const touch = (type, touchPoints) => cdp.send("Input.dispatchTouchEvent", {type, touchPoints});
    await touch("touchStart", [{x: 12, y: 184, id: 1}, {x: 212, y: 184, id: 2}]);
    await touch("touchMove", [{x: 12, y: 230, id: 1}, {x: 285, y: 184, id: 2}]);
    await touch("touchCancel", []);
    const [, left, right] = await page.evaluate(() => window.contacts);
    assert.notEqual(left, right);
    await expect(`down ${left} 12.0 184.0 .touch`);
    await expect(`down ${right} 212.0 184.0 .touch`);
    await expect(`move ${left} 0.0 46.0`);
    await expect(`move ${right} 73.0 0.0`);
    await expect(`cancel ${left}`);
    await expect(`cancel ${right}`);

    await page.keyboard.press("Control+Shift+KeyZ");
    await expect("key .redo");
    await page.keyboard.press("Enter");
    await expect("key .enter");
    await page.keyboard.insertText("café");
    await expect("text café");

    const transition = (type, persisted) => page.evaluate(([type, persisted]) => {
        window.dispatchEvent(new PageTransitionEvent(type, {persisted}));
    }, [type, persisted]);
    await transition("pagehide", true);
    await expect("background");
    await transition("pageshow", true);
    await expect("foreground");
    await transition("pagehide", false);
    await expect("bye 893");
    assert.deepEqual(errors, []);
    await page.close();
}

async function checkHighMemory(browser) {
    const page = await browser.newPage({viewport: {width: 320, height: 240}, deviceScaleFactor: 1});
    const output = [], errors = [];
    page.on("pageerror", e => errors.push(e.message));
    page.on("console", event => {
        if (event.type() === "error") errors.push(event.text());
        if (event.type() === "log") output.push(event.text());
    });
    await page.route("http://sx.test/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name === "/") {
            return route.fulfill({contentType: "text/html", body: `
                <style>body,canvas {margin:0; width:100vw; height:100vh; display:block}</style>
                <canvas></canvas>
                <script type="module">
                    import {start} from "./host.js";
                    window.opened = [];
                    window.open = url => { window.opened.push(url); return null; };
                    window.app = await start(document.querySelector("canvas"));
                </script>`});
        }
        return route.fulfill({path: join(highOut, name)});
    });
    async function expect(line) {
        if (!output.includes(line)) {
            await page.waitForEvent("console", {predicate: e => e.text() === line, timeout: 5000})
                .catch(() => assert.fail(JSON.stringify({expected: line, errors, output})));
        }
    }
    await page.goto("http://sx.test/");
    await expect("high log true");
    await expect("high paint 320 240 68 170 204 0");
    assert.equal(await page.title(), "HighMem");
    assert.deepEqual(await page.evaluate(() => window.opened), ["https://example.test/high"]);
    assert.ok(await page.evaluate(() => window.app.memory.buffer.byteLength > 0x80000000));

    await page.keyboard.press("Enter");
    await expect("high key .enter");
    await page.keyboard.insertText("high-copy");
    await expect("high text high-copy");

    await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent("pagehide", {persisted: false})));
    await expect("high bye");
    assert.equal(errors.length, 1);
    assert.match(errors[0], /missing_symbol/);
    await page.close();
}

try {
    mkdirSync(assets);
    writeFileSync(join(assets, "text"), "bundle");
    writeFileSync(join(assets, "source"), "omit");
    build({sx, main, out, assets, exclude: ["assets/source"]});
    build({sx, main: highmem, out: highOut, assets, exclude: ["assets/source"]});
    const browser = await chromium.launch({executablePath: process.env.CHROMIUM, args: ["--enable-unsafe-swiftshader"]});
    try {
        await check(browser);
        await checkHighMemory(browser);
        console.log("Chromium", browser.version(), "passed the SX browser platform checks");
    } finally {
        await browser.close();
    }
} finally {
    rmSync(work, {recursive: true, force: true});
}

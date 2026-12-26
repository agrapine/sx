import assert from "node:assert/strict";
import {createRequire} from "node:module";
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join, resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const {chromium} = createRequire(import.meta.url)("playwright");
const library = process.env.SX_STDLIB_PATH ?? fileURLToPath(new URL("../../library", import.meta.url));
const {build} = await import(pathToFileURL(resolve(library, "modules/platform/browser/build.mjs")));
const sx = process.argv[2] ?? process.env.SX ?? "sx";
const main = fileURLToPath(new URL("platform.sx", import.meta.url));
const highmem = fileURLToPath(new URL("highmem.sx", import.meta.url));
const audioClient = fileURLToPath(new URL("audio.sx", import.meta.url));
const golden = new URL("expected/fractional-canvas.png", import.meta.url);
const work = mkdtempSync(join(tmpdir(), "sx-browser-check-"));
const out = join(work, "site");
const highOut = join(work, "highmem");
const audioOut = join(work, "audio");
const assets = join(work, "assets");

function launch(...args) {
    return chromium.launch({executablePath: process.env.CHROMIUM, args: ["--enable-unsafe-swiftshader", ...args]});
}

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
                <div style="position:fixed; top:0; right:0; width:10px; height:10px"></div>
                <script type="module">
                    import {start} from "./host.js";
                    const canvas = document.querySelector("canvas");
                    window.contacts = [];
                    Object.defineProperty(navigator, "userAgentData", {value: {platform: "Linux"}});
                    navigator.keyboard = {getLayoutMap: async () => new Map([["BracketRight", "+"]])};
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

    const turn = (deltaMode, deltaX, deltaY) => page.evaluate(init =>
        document.querySelector("canvas").dispatchEvent(new WheelEvent("wheel", {...init, cancelable: true})), {deltaMode, deltaX, deltaY});
    await turn(0, 3, 12.5);
    await expect("scroll .moved -3.0 -12.5");
    await turn(1, 2, 1);
    await expect("scroll .step -2.0 -1.0");
    await turn(2, 1, -1);
    await expect("scroll .moved -700.0 950.0");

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

    const pick = async () => {
        const [chooser] = await Promise.all([page.waitForEvent("filechooser"), page.keyboard.press("Tab")]);
        return chooser;
    };
    const chooser = await pick();
    assert.ok(chooser.isMultiple());
    assert.equal(await chooser.element().getAttribute("accept"), "image/*,text/plain");
    await chooser.setFiles([
        {name: "café.txt", mimeType: "text/plain", buffer: Buffer.from("Meeting at nine")},
        {name: "empty.unheard-of", mimeType: "", buffer: Buffer.alloc(0)},
    ]);
    await expect("picked 2");
    await expect(`file café.txt text/plain 15 "Meeting at nine" moved true deleted true`);
    await expect(`file empty.unheard-of application/octet-stream 0 "" moved true deleted true`);
    const any = await pick();
    assert.ok(!any.isMultiple());
    assert.equal(await any.element().getAttribute("accept"), "");
    await any.element().dispatchEvent("cancel");
    await expect("picked 0");
    assert.equal(await page.locator("input[type=file]").count(), 0);

    const drag = (type, x, y, data) => cdp.send("Input.dispatchDragEvent", {
        type, x, y, data: {items: [], dragOperationsMask: 1, ...data},
    });
    const files = {files: [join(assets, "text"), assets]};
    await drag("dragEnter", 40, 60, files);
    await drag("dragOver", 40, 60, files);
    await expect("drop over 40.0 60.0");
    await drag("dragOver", 695, 5, files);
    await expect("drop exit");
    await drag("dragEnter", 140, 160, files);
    await drag("dragOver", 140, 160, files);
    await drag("drop", 140, 160, files);
    await expect(`file text application/octet-stream 6 "bundle" moved true deleted true`);
    await expect("dropped 1 at 140.0 160.0");
    const text = {items: [{mimeType: "text/plain", data: "Ship it"}]};
    await drag("dragEnter", 20, 30, text);
    await drag("dragOver", 20, 30, text);
    await drag("drop", 20, 30, text);
    await expect("dropped text Ship it");
    await expect("dropped 1 at 20.0 30.0");

    await page.keyboard.press("Control+Shift+KeyZ");
    await expect("key .redo");
    // The key of a character prints the character's code.
    await page.keyboard.press("Control+KeyK");
    await expect("key .char(107)");
    await page.keyboard.press("Meta+Shift+Digit1");
    await expect("key .char(49)");
    await page.keyboard.press("Control+Comma");
    await expect("key .char(44)");
    await page.keyboard.press("Control+Shift+BracketLeft");
    await expect("key .char(91)");
    // The layout gives this key "+" without Shift.
    await page.keyboard.press("Control+Shift+BracketRight");
    await expect("key .char(43)");
    await page.keyboard.press("Shift+Slash");
    await expect("key .char(47)");
    const release = init => page.evaluate(init => document.querySelector("canvas").dispatchEvent(
        new KeyboardEvent("keyup", {...init, bubbles: true})), init);
    // An input method composes with two keys, Option gives one another sign,
    // and one is of a keyboard on the screen.
    await release({key: "q", code: "KeyQ", isComposing: true});
    await release({key: "w", code: "KeyW", keyCode: 229});
    await release({key: "@", code: "KeyL", altKey: true});
    await release({key: "x", code: ""});
    // A Cyrillic layout gives the key of N no Latin letter.
    await release({key: "т", code: "KeyN"});
    await expect("key .char(110)");
    for (const char of ["q", "w", "@", "l", "x"]) {
        assert.ok(!output.includes(`key .char(${char.charCodeAt(0)})`));
    }
    for (const [key, name] of [["Home", "home"], ["End", "end"], ["PageUp", "pageUp"], ["PageDown", "pageDown"]]) {
        await page.keyboard.press(key);
        await expect(`key .${name}`);
    }
    await page.keyboard.press("Enter");
    await expect("key .enter");
    await page.keyboard.insertText("café");
    await expect("text café");
    await page.keyboard.press("KeyV");
    await expect("key .char(118)");
    assert.equal(output.filter(line => line === "text v").length, 1);
    await page.mouse.click(43, 77);
    await page.keyboard.insertText("tea");
    await expect("text tea");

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

// The key of a command is Command on a Mac and Control on the other systems:
// for the editing chords, and for a shortcut and what a menu shows for it.
async function checkCommandKey(browser) {
    for (const [system, held, other, label] of [["macOS", "Meta", "Control", "⌘K"], ["Windows", "Control", "Meta", "Ctrl+K"]]) {
        const page = await browser.newPage({viewport: {width: 320, height: 240}});
        const output = [];
        page.on("console", event => output.push(event.text()));
        await page.addInitScript(system => {
            Object.defineProperty(navigator, "userAgentData", {value: {platform: system}});
        }, system);
        await page.route("http://sx.test/**", route => {
            const name = new URL(route.request().url()).pathname;
            if (name === "/") {
                return route.fulfill({contentType: "text/html", body: `
                    <canvas></canvas>
                    <script type="module">
                        import {start} from "./host.js";
                        await start(document.querySelector("canvas"));
                    </script>`});
            }
            return route.fulfill({path: join(out, name)});
        });
        const pressed = async (key, line) => {
            const from = output.length;
            await page.keyboard.press(key);
            await page.waitForFunction(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => done(true)))));
            // The modifier goes up as a key of no meaning.
            assert.deepEqual(output.slice(from).filter(l => l !== "key .unknown"), line, `${system} ${key}`);
        };
        await page.goto("http://sx.test/");
        await page.waitForEvent("console", {predicate: e => e.text().startsWith("paint "), timeout: 5000});
        await pressed(`${held}+KeyA`, ["key .selectAll"]);
        await pressed(`${other}+KeyA`, ["key .char(97)"]);
        await pressed(`${held}+KeyK`, ["key .char(107)", `shortcut ${label}`]);
        await page.waitForFunction(() => document.querySelector("[aria-live=polite]").textContent === "Searching", null, {timeout: 5000});
        await pressed(`${other}+KeyK`, ["key .char(107)"]);
        await page.close();
    }
}

// An app that rests draws only for what happens, and for the time that it asked for.
async function checkRest(browser) {
    const page = await browser.newPage({viewport: {width: 320, height: 240}});
    const output = [];
    page.on("console", event => output.push(event.text()));
    await page.route("http://sx.test/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name === "/") {
            return route.fulfill({contentType: "text/html", body: `
                <style>body {margin: 0} canvas {width: 100vw; height: 100vh; display: block}</style>
                <canvas></canvas>
                <script type="module">
                    import {start} from "./host.js";
                    await start(document.querySelector("canvas"));
                </script>`});
        }
        return route.fulfill({path: join(out, name)});
    });
    const frames = async () => {
        const [line] = await Promise.all([
            page.waitForEvent("console", {predicate: e => e.text().startsWith("frames "), timeout: 5000}),
            page.keyboard.press("KeyF"),
        ]);
        return Number(line.text().split(" ")[1]);
    };
    await page.goto("http://sx.test/");
    await page.waitForEvent("console", {predicate: e => e.text().startsWith("paint "), timeout: 5000});
    const runs = await frames();
    await page.waitForTimeout(500);
    assert.ok(await frames() - runs > 10, "an app that does not rest has a frame at each refresh");

    await page.keyboard.press("KeyR");
    const before = await frames();
    await page.waitForTimeout(1000);
    // A press and a release of the key.
    assert.ok(await frames() - before <= 3, "an app that rests draws nothing by itself");

    const due = page.waitForEvent("console", {predicate: e => e.text().endsWith("at the time"), timeout: 5000});
    await page.keyboard.press("KeyT");
    await due;
    // A drag from another app brings no pointer event with it.
    const over = page.waitForEvent("console", {predicate: e => e.text() === "drop over 20.0 30.0", timeout: 5000});
    await page.evaluate(() => {
        const dataTransfer = new DataTransfer();
        dataTransfer.items.add("words", "text/plain");
        document.querySelector("canvas").dispatchEvent(new DragEvent("dragover", {clientX: 20, clientY: 30, dataTransfer}));
    });
    await over;
    const resized = await frames();
    await page.setViewportSize({width: 300, height: 200});
    await page.waitForEvent("console", {predicate: e => e.text().startsWith("paint 300 200"), timeout: 5000});
    assert.ok(await frames() - resized <= 5);
    await page.close();
}

async function checkFractionalSize() {
    // Emulated density snaps the canvas to whole CSS pixels.
    const browser = await launch("--force-device-scale-factor=1.5");
    const page = await browser.newPage({viewport: null});
    const output = [];
    page.on("console", event => output.push(event.text()));
    await page.route("http://sx.test/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name === "/") {
            return route.fulfill({contentType: "text/html", body: `
                <style>body {margin:0} canvas {width:100.4px; height:50.4px; display:block; outline:none}</style>
                <canvas></canvas>
                <script type="module">
                    import {start} from "./host.js";
                    await start(document.querySelector("canvas"));
                    requestAnimationFrame(() => requestAnimationFrame(() => { window.painted = true; }));
                </script>`});
        }
        return route.fulfill({path: join(out, name)});
    });
    await page.goto("http://sx.test/");
    await page.waitForFunction(() => window.painted, {timeout: 5000});
    const shot = await page.screenshot({clip: {x: 0, y: 0, width: 104, height: 54}});
    const size = await page.evaluate(() => {
        const {width, height} = document.querySelector("canvas");
        return [width, height];
    });
    const paint = output.find(line => line.startsWith("paint "));
    const changed = await page.evaluate(async images => {
        const [a, b] = await Promise.all(images.map(async base64 => {
            const image = new Image();
            image.src = "data:image/png;base64," + base64;
            await image.decode();
            const canvas = new OffscreenCanvas(image.width, image.height);
            const context = canvas.getContext("2d");
            context.drawImage(image, 0, 0);
            return context.getImageData(0, 0, image.width, image.height);
        }));
        if (a.width !== b.width || a.height !== b.height) return "size";
        let count = 0;
        for (let i = 0; i < a.data.length; i += 4) {
            if ([0, 1, 2, 3].some(c => a.data[i + c] !== b.data[i + c])) count++;
        }
        return count;
    }, [shot.toString("base64"), readFileSync(golden).toString("base64")]);
    if (changed !== 0) {
        const actual = join(tmpdir(), "fractional-canvas.actual.png");
        writeFileSync(actual, shot);
        assert.fail(JSON.stringify({changed, actual, canvas: size, paint}));
    }
    assert.deepEqual(paint.split(" ").slice(1, 3).map(Number), size);
    await browser.close();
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

async function checkAudio(browser) {
    const imports = JSON.parse(readFileSync(join(audioOut, "imports.json"), "utf8"));
    for (const name of ["sx_audio_open", "sx_audio_pause", "sx_audio_resume", "sx_audio_close"]) {
        assert.ok(imports.includes(name), "missing audio import " + name);
    }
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
                    const NativeAudioContext = window.AudioContext;
                    window.audioLog = {contexts: [], blocks: []};
                    window.AudioContext = class extends NativeAudioContext {
                        constructor(...args) {
                            super(...args);
                            window.audioLog.contexts.push(this);
                        }
                        createBufferSource() {
                            const node = super.createBufferSource();
                            const origStart = node.start.bind(node);
                            node.start = (when, ...rest) => {
                                const buf = node.buffer;
                                if (buf) {
                                    window.audioLog.blocks.push({
                                        rate: buf.sampleRate,
                                        length: buf.length,
                                        channels: buf.numberOfChannels,
                                        left: buf.getChannelData(0)[0],
                                        right: buf.getChannelData(1)[0],
                                        when,
                                    });
                                }
                                return origStart(when, ...rest);
                            };
                            return node;
                        }
                    };
                    window.app = await start(document.querySelector("canvas"));
                </script>`});
        }
        return route.fulfill({path: join(audioOut, name)});
    });
    async function expect(line) {
        if (!output.includes(line)) {
            await page.waitForEvent("console", {predicate: e => e.text() === line, timeout: 5000})
                .catch(() => assert.fail(JSON.stringify({expected: line, errors, output})));
        }
    }
    await page.goto("http://sx.test/");
    await expect("audio ready");
    assert.equal(await page.evaluate(() => typeof window.app.exports.sx_audio_render), "function");
    assert.equal(await page.evaluate(() => window.audioLog.blocks.length), 0);

    await page.mouse.click(40, 40);
    await page.waitForFunction(() => window.audioLog.blocks.length >= 3, {timeout: 5000});
    await expect("clock ok");
    const initial = await page.evaluate(() => window.audioLog.blocks.slice(0, 3));
    for (const b of initial) {
        assert.equal(b.rate, 48000);
        assert.equal(b.length, 512);
        assert.equal(b.channels, 2);
        assert.ok(Math.abs(b.left - 0.25) < 1e-4, JSON.stringify(b));
        assert.ok(Math.abs(b.right + 0.5) < 1e-4, JSON.stringify(b));
    }

    await page.keyboard.press("ArrowLeft");
    await expect("audio paused");
    await page.waitForFunction(() => window.audioLog.contexts[0].state === "suspended", {timeout: 5000});
    const pausedAt = await page.evaluate(() => window.audioLog.blocks.length);
    await page.waitForTimeout(80);
    assert.equal(await page.evaluate(() => window.audioLog.blocks.length), pausedAt);

    await page.keyboard.press("ArrowRight");
    await expect("audio resumed");
    await page.waitForFunction(n => window.audioLog.contexts[0].state === "running" && window.audioLog.blocks.length > n, pausedAt, {timeout: 5000});
    const resumed = await page.evaluate(() => window.audioLog.blocks.at(-1));
    assert.ok(Math.abs(resumed.left - 0.25) < 1e-4);
    assert.ok(Math.abs(resumed.right + 0.5) < 1e-4);

    await page.keyboard.press("Escape");
    await expect("audio closed 0");
    await page.waitForFunction(() => window.audioLog.contexts[0].state === "closed", {timeout: 5000});
    const closedAt = await page.evaluate(() => window.audioLog.blocks.length);
    await page.waitForTimeout(80);
    assert.equal(await page.evaluate(() => window.audioLog.blocks.length), closedAt);

    await page.keyboard.press("Enter");
    await expect("custom opened");
    await page.waitForFunction(n => window.audioLog.blocks.length >= n + 2, closedAt, {timeout: 5000});
    const custom = await page.evaluate(() => window.audioLog.blocks.at(-1));
    assert.equal(custom.rate, 48000);
    assert.equal(custom.length, 256);
    assert.equal(custom.channels, 2);
    assert.ok(Math.abs(custom.left + 0.25) < 1e-4);
    assert.ok(Math.abs(custom.right - 0.5) < 1e-4);

    await page.keyboard.press("Tab");
    await expect("custom closed true 0");
    await page.waitForFunction(() => window.audioLog.contexts[1].state === "closed", {timeout: 5000});

    await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent("pagehide", {persisted: false})));
    await expect("audio bye 0");
    assert.deepEqual(errors, []);
    await page.close();
}

try {
    mkdirSync(assets);
    writeFileSync(join(assets, "text"), "bundle");
    writeFileSync(join(assets, "source"), "omit");
    build({sx, main, out, assets, exclude: ["assets/source"]});
    build({sx, main: highmem, out: highOut, assets, exclude: ["assets/source"]});
    build({sx, main: audioClient, out: audioOut, assets, exclude: ["assets/source"]});
    const browser = await launch();
    try {
        await check(browser);
        await checkCommandKey(browser);
        await checkRest(browser);
        await checkFractionalSize();
        await checkHighMemory(browser);
        await checkAudio(browser);
        console.log("Chromium", browser.version(), "passed the SX browser platform checks");
    } finally {
        await browser.close();
    }
} finally {
    rmSync(work, {recursive: true, force: true});
}

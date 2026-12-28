// What the user types into the texts of a page (tests/typing_app.sx) in Chromium: keys, an
// input method, the clipboard and the keyboard of a phone.
import assert from "node:assert/strict";
import {createRequire} from "node:module";
import {copyFileSync, mkdirSync, mkdtempSync, rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join, resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const {chromium} = createRequire(import.meta.url)("playwright");
const library = process.env.SX_STDLIB_PATH ?? fileURLToPath(new URL("../../library", import.meta.url));
const {build} = await import(pathToFileURL(resolve(library, "modules/platform/browser/build.mjs")));
const sx = process.argv[2] ?? process.env.SX ?? "sx";
const work = mkdtempSync(join(tmpdir(), "sx-browser-typing-"));
const out = join(work, "site"), assets = join(work, "assets");

async function open(browser, system) {
    const context = await browser.newContext({viewport: {width: 400, height: 300}, permissions: ["clipboard-read", "clipboard-write"]});
    const page = await context.newPage();
    const output = [], errors = [];
    page.on("pageerror", e => errors.push(e.message));
    page.on("console", event => {
        if (event.type() === "error") errors.push(event.text());
        if (event.type() === "log") output.push(event.text());
    });
    await page.addInitScript(system => {
        Object.defineProperty(navigator, "userAgentData", {value: {platform: system}});
    }, system);
    // Frames wait while the page is held, as behind a slow one.
    await page.addInitScript(() => {
        const next = window.requestAnimationFrame.bind(window), waiting = [];
        let held = false;
        window.requestAnimationFrame = act => held ? waiting.push(act) : next(act);
        window.hold = on => { held = on; if (!on) for (const act of waiting.splice(0)) next(act); };
    });
    await page.route("http://localhost/**", route => {
        const name = new URL(route.request().url()).pathname;
        if (name !== "/") return route.fulfill({path: join(out, name)});
        return route.fulfill({contentType: "text/html", body: `
            <style>body,canvas {margin:0; width:100vw; height:100vh; display:block}</style>
            <canvas></canvas>
            <script type="module">
                import {start} from "./host.js";
                window.app = await start(document.querySelector("canvas"));
            </script>`});
    });
    await page.goto("http://localhost/");
    const cdp = await context.newCDPSession(page);
    const frames = () => page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(done)))));
    // The texts once `act` is done: the last line that the page printed.
    const after = async (act, line) => {
        await act();
        await frames();
        assert.equal(output.at(-1), line, JSON.stringify({errors, output}));
    };
    const word = (text, start = text.length, end = start) => cdp.send("Input.imeSetComposition", {text, selectionStart: start, selectionEnd: end});
    const done = text => cdp.send("Input.insertText", {text});
    // The app says its texts in its first frame, and hears of nothing before it.
    while (!output.length && !errors.length) await frames();
    return {page, output, after, word, done, press: key => page.keyboard.press(key), frames,
        close: async () => { assert.deepEqual(errors, []); await context.close(); }};
}

const NOTE = [40, 58], MESSAGE = [40, 88], NAME = [40, 25];

async function checkKeys(browser) {
    const {page, after, press, close} = await open(browser, "macOS");
    await after(() => page.mouse.click(...NAME), "| | |");
    await after(() => page.keyboard.type("Ada Lovelace"), "Ada Lovelace| | |");
    await after(() => press("Alt+ArrowLeft"), "Ada |Lovelace | |");
    await after(() => press("Shift+Meta+ArrowRight"), "Ada [Lovelace] | |");
    await after(() => press("Backspace"), "Ada | | |");
    await after(() => press("Alt+Backspace"), "| | |");
    await after(() => press("Meta+KeyZ"), "Ada | | |");
    await after(() => press("Meta+KeyZ"), "Ada [Lovelace] | |");
    await after(() => press("Enter"), "name sent");
    // The field sent the focus on.
    await after(() => page.keyboard.type("one"), "Ada [Lovelace] one| |");
    await after(() => press("Enter"), "Ada [Lovelace] one/| |");
    await after(() => page.keyboard.type("two"), "Ada [Lovelace] one/two| |");
    await after(() => press("ArrowUp"), "Ada [Lovelace] one|/two |");
    await after(() => press("Delete"), "Ada [Lovelace] one|two |");
    await after(() => press("Meta+KeyK"), "search");
    await close();
}

async function checkInputMethod(browser) {
    const {page, output, after, word, done, press, close} = await open(browser, "macOS");
    await after(() => page.mouse.click(...MESSAGE), "| | |");
    // Japanese: a conversion with its first clause selected, then the word.
    await after(() => word("にほん"), "| | {にほん|}");
    await after(() => word("日本語", 0, 2), "| | {[日本]語}");
    await after(() => done("日本語"), "| | 日本語|");
    // Korean: each syllable is typed as the next one begins, and Return, which the
    // input method leaves, sends the last one with the rest.
    await after(() => word("ㅎ"), "| | 日本語{ㅎ|}");
    await after(() => word("하"), "| | 日本語{하|}");
    await after(() => done("하"), "| | 日本語하|");
    await after(() => word("ㄴ"), "| | 日本語하{ㄴ|}");
    await after(async () => { await done("ㄴ"); await press("Enter"); }, "| | |");
    assert.ok(output.includes("message sent 日本語하ㄴ|"));
    await after(() => word("녕"), "| | {녕|}");
    // A press elsewhere ends the word, and the input method starts over.
    await after(() => page.mouse.click(...NOTE), "| | 녕|");
    await after(() => word("a"), "| {a|} 녕|");
    await after(() => done("a"), "| a| 녕|");
    await close();
}

// What is typed before the app had a frame for the Return in front of it.
async function checkBehindReturn(browser) {
    const {page, output, after, word, done, press, close} = await open(browser, "macOS");
    const hold = on => page.evaluate(on => window.hold(on), on);
    await after(() => page.mouse.click(...MESSAGE), "| | |");
    await after(() => page.keyboard.type("hi"), "| | hi|");
    await after(async () => { await hold(true); await press("Enter"); await word("か"); await hold(false); }, "| | {か|}");
    await after(() => word("かき"), "| | {かき|}");
    await after(() => done("書き"), "| | 書き|");
    await after(async () => { await hold(true); await press("Enter"); await word("か"); await done("火"); await word("み"); await hold(false); }, "| | 火{み|}");
    await after(() => done("水"), "| | 火水|");
    assert.deepEqual(output.filter(line => line.startsWith("message sent")), ["message sent hi|", "message sent 書き|"]);
    await close();
}

async function checkClipboard(browser) {
    const {page, after, press, close} = await open(browser, "Linux");
    await after(() => page.mouse.click(...NOTE), "| | |");
    await page.evaluate(() => navigator.clipboard.writeText("a\r\nb"));
    const paste = text => page.evaluate(text => {
        const data = new DataTransfer();
        data.setData("text/plain", text);
        document.activeElement.dispatchEvent(new ClipboardEvent("paste", {clipboardData: data, bubbles: true, cancelable: true}));
    }, text);
    await after(() => paste("a\r\nb"), "| a/b| |");
    await after(() => press("Control+KeyA"), "| [a/b] |");
    const cut = () => page.evaluate(() => {
        const data = new DataTransfer();
        document.activeElement.dispatchEvent(new ClipboardEvent("cut", {clipboardData: data, bubbles: true, cancelable: true}));
        return data.getData("text/plain");
    });
    let held;
    await after(async () => { held = await cut(); }, "| | |");
    assert.equal(held, "a\nb");
    await after(() => press("Control+KeyZ"), "| [a/b] |");
    await close();
}

// The keyboard of a phone reads the page's editor, and changes it as it likes.
async function checkEditor(browser) {
    const {page, output, after, close} = await open(browser, "Android");
    await after(() => page.mouse.click(...MESSAGE), "| | |");
    await after(() => page.keyboard.insertText("teh cat 👍"), "| | teh cat 👍|");
    const editor = () => page.evaluate(() => {
        const {value, selectionStart, selectionEnd, tagName, enterKeyHint} = document.activeElement;
        return [value, selectionStart, selectionEnd, tagName, enterKeyHint];
    });
    assert.deepEqual(await editor(), ["teh cat 👍", 10, 10, "TEXTAREA", "enter"]);
    const correct = (from, to, text) => page.evaluate(([from, to, text]) => {
        const editor = document.activeElement;
        editor.setRangeText(text, from, to, "end");
        editor.dispatchEvent(new InputEvent("input", {inputType: "insertReplacementText", data: text, bubbles: true}));
    }, [from, to, text]);
    await after(() => correct(0, 3, "the"), "| | the| cat 👍");
    // Its space bar moves the caret.
    await after(() => page.evaluate(() => document.activeElement.setSelectionRange(7, 7)), "| | the cat| 👍");
    // Its return key breaks the line, where a hardware one sends.
    await after(() => page.evaluate(() => {
        const init = {inputType: "insertLineBreak", bubbles: true, cancelable: true};
        document.activeElement.dispatchEvent(new InputEvent("beforeinput", init));
    }), "| | the cat/| 👍");
    assert.ok(!output.some(line => line.startsWith("message sent")));
    assert.deepEqual((await editor()).slice(0, 3), ["the cat\n 👍", 8, 8]);
    await close();
}

// The app empties a long text between two frames, and the keyboard goes on with the
// editor, which still has a part from the middle of it.
async function checkShorterText(browser) {
    const {page, after, word, done, press, frames, close} = await open(browser, "Android");
    const long = "👩‍👩‍👧 ".repeat(200);
    const hold = on => page.evaluate(on => window.hold(on), on);
    // Runs `act` on the editor, whose text went before the frame that tells it.
    const cleared = async act => {
        await page.keyboard.insertText(long);
        await press("ArrowLeft");
        await frames();
        const part = await page.evaluate(() => document.activeElement.value.length);
        assert.ok(part > 0 && part < long.length);
        await hold(true);
        await page.evaluate(() => window.app.exports.clear_message());
        await act();
        await hold(false);
    };
    await after(() => page.mouse.click(...MESSAGE), "| | |");
    await after(() => cleared(() => page.evaluate(() => {
        document.activeElement.setSelectionRange(9, 18);
        document.dispatchEvent(new Event("selectionchange"));
    })), "| | |");
    await after(() => cleared(() => done("a")), "| | a|");
    await after(() => cleared(() => word("か")), "| | {か|}");
    await after(() => done("か"), "| | か|");
    await close();
}

try {
    mkdirSync(assets);
    copyFileSync(new URL("../../examples/ui/fonts/roboto-variable-subset.ttf", import.meta.url), join(assets, "font.ttf"));
    build({sx, main: fileURLToPath(new URL("../typing_app.sx", import.meta.url)), out, assets,
        flags: ["--flag", "flags.bounds=true", "--lflags", "--export=clear_message"]});
    const browser = await chromium.launch({executablePath: process.env.CHROMIUM, args: ["--enable-unsafe-swiftshader"]});
    try {
        await checkKeys(browser);
        await checkInputMethod(browser);
        await checkClipboard(browser);
        await checkBehindReturn(browser);
        await checkEditor(browser);
        await checkShorterText(browser);
        console.log("Chromium", browser.version(), "passed the SX typing checks");
    } finally {
        await browser.close();
    }
} finally {
    rmSync(work, {recursive: true, force: true});
}

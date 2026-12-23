import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const sx = process.argv[2] ?? process.env.SX ?? "sx";
const library = process.env.SX_STDLIB_PATH ?? fileURLToPath(new URL("../../library", import.meta.url));
const {runtime} = await import(pathToFileURL(join(library, "modules/platform/browser/runtime.js")));
const main = fileURLToPath(new URL("runtime.sx", import.meta.url));
const limit = 4 * 1024 * 1024;
const work = mkdtempSync(join(tmpdir(), "sx-browser-runtime-"));

function check(opt) {
    const list = join(work, "imports.txt");
    const wasm = join(work, "runtime.wasm");
    const host = {};
    const env = runtime(host);
    writeFileSync(list, Object.keys(env).join("\n") + "\n");
    const flags = ["--allow-undefined-file=" + list, "--max-memory=" + limit,
        "-z stack-size=1048576", "--export=reserve", "--export=release", "--export=__multi3"];
    execFileSync(sx, ["build", main, "--target", "wasm32-none", "--opt", opt,
        ...flags.flatMap(flag => ["--lflags", flag]), "-o", wasm],
        {env: {...process.env, SX_STDLIB_PATH: library}, stdio: "inherit"});
    const module = new WebAssembly.Module(readFileSync(wasm));
    const {exports} = new WebAssembly.Instance(module, {env});
    const {reserve, release, memory, __multi3} = exports;
    host.memory = memory;
    assert.equal(exports.main(), 0);

    const zero = reserve(0n, 64n);
    assert.ok(zero);
    assert.equal(zero % 64, 0);
    release(zero);
    assert.equal(reserve(8n, 3n), 0);
    assert.equal(reserve(-1n, 8n), 0);
    assert.equal(reserve(1n << 32n, 8n), 0);

    const initial = memory.buffer.byteLength;
    const a = reserve(200000n, 4096n);
    const b = reserve(200000n, 8n);
    const live = reserve(16n, 16n);
    assert.ok(a && b && live);
    assert.equal(a % 4096, 0);
    assert.ok(memory.buffer.byteLength > initial);
    const marker = 0xabcdef1234567890n;
    new DataView(memory.buffer).setBigUint64(live, marker, true);
    assert.equal(reserve(BigInt(limit), 16n), 0);
    release(a);
    release(b);
    const combined = reserve(390000n, 4096n);
    assert.equal(combined, a);
    new Uint8Array(memory.buffer, combined, 390000).fill(0xa5);
    assert.equal(new DataView(memory.buffer).getBigUint64(live, true), marker);

    // Clang returns a Wasm i128 result through the first pointer argument.
    const left = 0xff52af824f4adcdba4acc03dde211435n;
    const right = 0x832888532c3ae8546305e8757d3b392bn;
    __multi3(live, left, left >> 64n, right, right >> 64n);
    const words = new BigUint64Array(memory.buffer, live, 2);
    assert.equal(words[0] | (words[1] << 64n), BigInt.asUintN(128, left * right));
    release(combined);
    release(live);

    const grown = memory.buffer.byteLength;
    assert.equal(exports.main(), 0);
    assert.equal(memory.buffer.byteLength, grown);
    assert.equal(env.roundf(-1.5), -2);
}

try {
    check("0");
    check("2");
} finally {
    rmSync(work, {recursive: true, force: true});
}

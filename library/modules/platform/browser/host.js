import {runtime} from "./runtime.js";
import {io} from "./io.js";
import {platform} from "./platform.js";
import {gl} from "./gl.js";
import {audio} from "./audio.js";

export function bindings(host) {
    return {...runtime(host), ...io(host), ...audio(host), ...platform(host), ...gl(host)};
}

export function checkImports(module, env) {
    return WebAssembly.Module.imports(module).map(({module, name, kind}) => {
        if (module !== "env" || kind !== "function" ||
            !Object.hasOwn(env, name) || typeof env[name] !== "function") {
            throw new Error("Unexpected Wasm import " + module + "." + name);
        }
        return name;
    });
}

async function load(path) {
    const response = await fetch(new URL(path, import.meta.url));
    if (!response.ok) throw new Error(path + " returned HTTP " + response.status);
    return response;
}

async function loadAssets() {
    const [index, bytes] = await Promise.all([
        load("assets.json").then(r => r.json()),
        load("assets.bin").then(r => r.arrayBuffer()),
    ]);
    const assets = new Map();
    for (const [name, offset, length] of index) {
        assets.set(name, new Uint8Array(bytes, offset, length));
    }
    return assets;
}

export async function start(canvas) {
    const [module, assets] = await Promise.all([
        load("app.wasm").then(r => r.arrayBuffer()).then(bytes => WebAssembly.compile(bytes)),
        loadAssets(),
    ]);
    const host = {canvas, assets, files: new Map()};
    const env = bindings(host);
    checkImports(module, env);
    const instance = await WebAssembly.instantiate(module, {env});
    host.exports = instance.exports;
    host.memory = instance.exports.memory;
    host.exports.main(0, 0);
    return host;
}

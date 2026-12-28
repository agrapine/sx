import {execFileSync} from "node:child_process";
import {copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync} from "node:fs";
import {basename, join, resolve} from "node:path";
import {tmpdir} from "node:os";
import {fileURLToPath} from "node:url";
import {bindings, checkImports} from "./host.js";

function bundle(dir, exclude, output) {
    const index = [], files = [];
    let offset = 0;
    function walk(path, prefix) {
        for (const item of readdirSync(path, {withFileTypes: true}).sort((a,b) => a.name.localeCompare(b.name, "en"))) {
            const name = prefix + "/" + item.name;
            if (item.name.startsWith(".") || exclude.includes(name)) continue;
            const source = join(path, item.name);
            if (item.isDirectory()) walk(source, name);
            else if (item.isFile()) {
                const bytes = readFileSync(source);
                files.push(bytes);
                index.push([name, offset, bytes.length]);
                offset += bytes.length;
            }
        }
    }
    walk(dir, basename(dir));
    writeFileSync(join(output, "assets.bin"), Buffer.concat(files));
    writeFileSync(join(output, "assets.json"), JSON.stringify(index));
    console.log("Bundled", files.length, "assets,", offset, "bytes");
}

// `flags` are more arguments of `sx build`.
export function build({sx, main, out, assets, exclude = [], flags: more = []}) {
    const env = bindings({});
    const work = mkdtempSync(join(tmpdir(), "sx-browser-"));
    const library = fileURLToPath(new URL("../../../", import.meta.url));
    try {
        const list = join(work, "imports.txt");
        writeFileSync(list, Object.keys(env).join("\n") + "\n");
        const wasm = join(work, "app.wasm");
        const flags = ["-z stack-size=4194304", "--allow-undefined-file=" + list,
            "--export=sx_browser_frame", "--export=sx_browser_pointer", "--export=sx_browser_key",
            "--export=sx_browser_wheel", "--export=sx_browser_visibility",
            "--export=sx_browser_replace", "--export=sx_browser_return", "--export=sx_browser_compose",
            "--export=sx_browser_settle", "--export=sx_browser_select", "--export=sx_browser_selected",
            "--export=sx_browser_drag", "--export=sx_browser_file", "--export=sx_browser_drop_text",
            "--export=sx_browser_picked", "--export=sx_browser_dropped",
            "--export=sx_browser_shutdown", "--export-if-defined=sx_audio_render"];
        execFileSync(sx, ["build", main, "--target", "wasm32-none", "--opt", "2", "--flag", "flags.shield=false",
            ...flags.flatMap(flag => ["--lflags", flag]), ...more, "-o", wasm],
            {env: {...process.env, SX_STDLIB_PATH: library}, stdio: "inherit"});
        const module = new WebAssembly.Module(readFileSync(wasm));
        const imports = checkImports(module, env).sort();
        mkdirSync(out, {recursive: true});
        bundle(assets, exclude, out);
        copyFileSync(wasm, join(out, "app.wasm"));
        for (const name of ["index.html", "host.js", "io.js", "platform.js", "gl.js", "runtime.js", "audio.js"]) {
            copyFileSync(new URL(name, import.meta.url), join(out, name));
        }
        writeFileSync(join(out, "imports.json"), JSON.stringify(imports, null, 2) + "\n");
        console.log("Validated", imports.length, "env imports in", resolve(out, "app.wasm"));
    } finally {
        rmSync(work, {recursive: true, force: true});
    }
}

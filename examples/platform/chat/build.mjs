// Builds the chat for a browser into a folder, with the page of this folder
// around it. A browser gives an app no font, so the build bundles one.
//
//   SX_STDLIB_PATH=<sx>/library node build.mjs <folder> <font.ttf>
import {copyFileSync, mkdirSync, mkdtempSync, rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const [out, font] = process.argv.slice(2);
const {build} = await import(pathToFileURL(process.env.SX_STDLIB_PATH + "/modules/platform/browser/build.mjs"));
const work = mkdtempSync(join(tmpdir(), "chat-"));
const assets = join(work, "assets");
mkdirSync(assets);
copyFileSync(font, join(assets, "font.ttf"));
const main = fileURLToPath(new URL("../a-chat-in-a-page-of-its-own-runs-in-a-browser.sx", import.meta.url));
build({sx: process.env.SX ?? "sx", main, out, assets});
copyFileSync(new URL("index.html", import.meta.url), join(out, "index.html"));
rmSync(work, {recursive: true});

import {webglContext} from "./gl.js";

const encode = new TextEncoder();
const decode = new TextDecoder();

function modifiers(e) {
    return +e.shiftKey | e.ctrlKey << 1 | e.altKey << 2 | e.metaKey << 3;
}

// The signs of the US layout, by the code of their keys.
const SIGNS = {
    Backquote: "`", Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Backslash: "\\",
    Semicolon: ";", Quote: "'", Comma: ",", Period: ".", Slash: "/",
};

export function platform(host) {
    const {canvas} = host;
    let live, listeners, request, sizes, transfer, visible;
    // Where the user types: a field of the page of one line, one of more, and the
    // one of them that has the focus. It holds the text around the caret, which
    // the keyboard reads and edits. `known` is the text and the selection that the
    // app has too.
    let line, area, input;
    let known = {text: "", start: 0, end: 0};
    // The word that an input method composes: where it is, and what was there.
    let word;
    // Enter that went to the input method.
    let held;
    let handed = 0, over = false;
    // The timer of the next frame, how long after this one it is due, whether a
    // frame runs now, and whether something happened since it began.
    let timer, due = 0, drawing = false, woken = false;
    // The character that the layout gives each key without a modifier, by the
    // key's code, where the browser tells it.
    let layout;
    const contacts = new Map();
    const keys = new Map();

    function send(bytes, callback) {
        transfer = bytes;
        try {
            callback(bytes.length);
        } finally {
            transfer = undefined;
        }
    }

    // The character of a key without Shift. A digit's key is its digit in each
    // layout, and a letter's key is the US layout's letter where the layout
    // gives one of another script.
    function keyChar(e) {
        const typed = e.key.toLowerCase();
        if (/^[a-z0-9]$/.test(typed)) return typed;
        const [, place, digit] = /^(?:Key([A-Z])|Digit([0-9]))$/.exec(e.code) ?? [];
        if (digit) return digit;
        const letter = place?.toLowerCase();
        const plain = e.shiftKey || e.altKey
            ? layout?.get(e.code) ?? SIGNS[e.code] ?? (e.altKey && letter || typed) : typed;
        return letter && !/^[\p{ASCII}\p{Script=Latin}]$/u.test(plain) ? letter : plain;
    }

    // The name of a key, or its character. Empty for a key that stands for no
    // character of its own.
    function keyName(e) {
        const named = e.key.length > 1 && e.key !== "Dead";
        if (named || e.key === " ") return e.key;
        if (e.getModifierState("AltGraph")) return "";
        const char = keyChar(e);
        if (e.ctrlKey || e.metaKey) return char;
        // An input method takes a key of the code 229. A soft keyboard's key
        // has no place on a board.
        const typed = e.keyCode !== 229 && e.code && e.key !== "Dead";
        return typed && (!e.altKey || char === e.key.toLowerCase()) ? char : "";
    }

    const editors = () => [line, area];
    // Whether a key comes from a keyboard on the screen.
    const onScreen = e => !e.code || keyboardHeight() > 0;
    const keyboardHeight = () => editors().includes(document.activeElement) && window.visualViewport
        ? Math.max(0, innerHeight - visualViewport.height - visualViewport.offsetTop) : 0;

    function key(e) {
        const typing = editors().includes(e.target);
        if (!typing && e.target !== canvas && e.target !== document.body) return;
        const down = e.type === "keydown";
        if (down) {
            host.onGesture?.();
            held = undefined;
        }
        const composed = e.isComposing || word || e.keyCode === 229;
        if (typing && e.key === "Enter") {
            // Return behind a word of Korean breaks the line too, once the word is
            // done. That of a screen keyboard is an edit alone.
            if (down && composed && !onScreen(e)) held = e;
            if (composed || onScreen(e)) return;
        }
        if (e.isComposing) return;
        // Firefox opens its quick find at "/" and "'".
        if (!typing && ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", " ", "Tab", "/", "'"].includes(e.key)) {
            e.preventDefault();
        }
        if (sendKey(e, down)) e.preventDefault();
    }

    // Whether the app alone gets the key.
    function sendKey(e, down) {
        // Physical keys keep their identity when Shift or the keyboard layout changes.
        if (!keys.has(e.code)) keys.set(e.code, keys.size + 1);
        let own;
        send(encode.encode(keyName(e)), length => {
            own = host.exports.sx_browser_key(e.timeStamp, modifiers(e), keys.get(e.code), length, down, e.repeat);
        });
        return own;
    }

    // What of the text `known` became another in the editor, whose caret stands
    // behind it: from where, up to where, and the text that is there now.
    function changed(now, caret) {
        const was = known.text;
        const half = (s, i) => i > 0 && i < s.length && /[\uD800-\uDBFF]/.test(s[i - 1]) && /[\uDC00-\uDFFF]/.test(s[i]);
        let tail = 0;
        while (tail < was.length && tail < now.length - caret && was[was.length - 1 - tail] === now[now.length - 1 - tail]) tail++;
        while (half(was, was.length - tail) || half(now, now.length - tail)) tail--;
        let head = 0;
        while (head < was.length - tail && head < now.length - tail && was[head] === now[head]) head++;
        while (half(was, head) || half(now, head)) head--;
        return {from: head, to: was.length - tail, text: now.slice(head, now.length - tail)};
    }

    function know() { known = {text: input.value, start: input.selectionStart, end: input.selectionEnd}; }

    function replace(e, {from, to, text}, pasted) {
        let kept;
        send(encode.encode(text), length => { kept = host.exports.sx_browser_replace(e.timeStamp, from, to, length, pasted); });
        if (!kept) input.value = "";
        know();
    }

    function before(e) {
        if (e.isComposing || e.inputType === "insertCompositionText") return;
        if (e.inputType === "insertLineBreak" || e.inputType === "insertParagraph") {
            e.preventDefault();
            if (held) sendKey(held, true);
            else host.exports.sx_browser_return(e.timeStamp);
            held = undefined;
        } else if (e.inputType === "deleteContentBackward" && input.value === "") {
            replace(e, {from: 0, to: 0, text: ""});
        }
    }

    function edited(e) {
        if (word) return compose(e, word.text);
        if (e.isComposing) return;
        const now = changed(input.value, input.selectionEnd);
        if (now.from !== now.to || now.text) replace(e, now, false);
    }

    // The input method composes over what is selected, or over the word in front
    // of the caret, as a phone's keyboard does that changes a word again.
    function composeStart(e) {
        const {selectionStart: start, selectionEnd: end} = input;
        const from = start === end ? Math.max(0, start - e.data.length) : start;
        word = {from, to: start === end ? start : end, text: e.data};
    }

    function compose(e, text) {
        word ??= {from: known.start, to: known.end, text};
        word.text = text;
        const at = i => Math.min(Math.max(i - word.from, 0), text.length);
        // The browser puts the word in after it tells of it.
        const there = input.value.startsWith(text, word.from);
        send(encode.encode(text), length => host.exports.sx_browser_compose(e.timeStamp, word.from, word.to, length,
            there ? at(input.selectionStart) : text.length, there ? at(input.selectionEnd) : text.length));
    }

    function composeEnd(e) {
        if (!word) return;
        compose(e, e.data);
        word = undefined;
        host.exports.sx_browser_settle(e.timeStamp);
        know();
    }

    // The keyboard moved the caret, as a finger on its space bar does.
    function selected() {
        if (!input || document.activeElement !== input || word || input.value !== known.text) return;
        const {selectionStart: start, selectionEnd: end} = input;
        if (start === known.start && end === known.end) return;
        host.exports.sx_browser_select(start, end);
        know();
    }

    let clip;
    function copy(e) {
        clip = undefined;
        host.exports.sx_browser_selected(e.type === "cut");
        if (clip === undefined) return;
        e.clipboardData.setData("text/plain", clip);
        e.preventDefault();
    }

    function paste(e) {
        const text = e.clipboardData.getData("text/plain");
        e.preventDefault();
        if (text) replace(e, {from: known.start, to: known.end, text}, true);
    }

    function pointer(e, action = e.type) {
        const id = e.pointerId;
        const down = action === "pointerdown", up = action === "pointerup";
        const cancel = action === "pointercancel", leave = action === "pointerleave";
        const touch = e.pointerType === "touch";
        const prev = contacts.get(id);
        if ((up || cancel) && !prev) return;
        if (leave && (touch || prev)) return;
        if (down) {
            host.onGesture?.();
            if (!editors().includes(document.activeElement)) canvas.focus({preventScroll: true});
            if (canvas.hasPointerCapture(id) === false && e.isTrusted) canvas.setPointerCapture(id);
        }
        const rect = canvas.getBoundingClientRect();
        const x = e.clientX - rect.left, y = e.clientY - rect.top;
        const dx = prev ? x - prev.x : down ? 0 : e.movementX;
        const dy = prev ? y - prev.y : down ? 0 : e.movementY;
        if (up || cancel) contacts.delete(id);
        else if (down || prev) contacts.set(id, {x, y, e});
        host.exports.sx_browser_pointer(
            e.timeStamp, modifiers(e), id, touch, e.pointerType === "pen", e.button,
            x, y, dx, dy, down, up, cancel, leave, !prev && !down,
        );
    }

    function releaseAll() {
        for (const {e} of contacts.values()) pointer(e, "pointercancel");
    }

    function wheel(e) {
        e.preventDefault();
        const rect = canvas.getBoundingClientRect();
        const page = e.deltaMode === WheelEvent.DOM_DELTA_PAGE ? {x: rect.width, y: rect.height} : {x: 1, y: 1};
        host.exports.sx_browser_wheel(e.timeStamp, modifiers(e),
            e.clientX - rect.left, e.clientY - rect.top,
            -e.deltaX * page.x, -e.deltaY * page.y, e.deltaMode !== WheelEvent.DOM_DELTA_LINE);
    }

    // Hands the app the bytes of `files`, each at a path of its own. A file that
    // the browser cannot read, such as a folder, is left out.
    async function handOver(files, end) {
        const {signal} = listeners;
        const read = await Promise.all(files.map(file => file.arrayBuffer().catch(() => null)));
        if (signal.aborted) return;
        files.forEach((file, i) => {
            if (!read[i]) return;
            const path = "/items/" + ++handed + "/" + file.name;
            host.files.set(path, {bytes: new Uint8Array(read[i]), changed: file.lastModified});
            const [p, n, t] = [path, file.name, file.type].map(s => encode.encode(s));
            send(encode.encode(path + file.name + file.type), () => host.exports.sx_browser_file(p.length, n.length, t.length));
        });
        end();
    }

    function pick(accept, multiple) {
        const picker = document.createElement("input");
        picker.type = "file";
        picker.multiple = multiple;
        // `accept` has no name for every file.
        picker.accept = accept.split(",").includes("*/*") ? "" : accept;
        picker.style.display = "none";
        const end = () => {
            picker.remove();
            handOver([...picker.files], () => host.exports.sx_browser_picked());
        };
        picker.addEventListener("change", end);
        picker.addEventListener("cancel", end);
        // iOS drops a picker that is not in the page before the user is done.
        document.body.append(picker);
        picker.click();
    }

    function drag(e) {
        const {types} = e.dataTransfer;
        if (!types.includes("Files") && !types.includes("text/plain")) return;
        e.preventDefault();
        const rect = canvas.getBoundingClientRect();
        const x = e.clientX - rect.left, y = e.clientY - rect.top;
        over = e.type === "dragover";
        if (over) {
            e.dataTransfer.dropEffect = "copy";
            host.exports.sx_browser_drag(true, x, y);
            return;
        }
        const files = [...e.dataTransfer.files];
        const text = files.length ? "" : e.dataTransfer.getData("text/plain");
        handOver(files, () => {
            if (text) send(encode.encode(text), length => host.exports.sx_browser_drop_text(length));
            host.exports.sx_browser_dropped(x, y);
        });
    }

    function dragLeave() {
        if (over) host.exports.sx_browser_drag(false, 0, 0);
        over = false;
    }

    function dispose() {
        cancelAnimationFrame(request);
        clearTimeout(timer);
        listeners?.abort();
        sizes?.disconnect();
        line?.remove();
        area?.remove();
        live?.remove();
        contacts.clear();
        keys.clear();
    }

    function shutdown() {
        dispose();
        host.exports.sx_browser_shutdown();
        host.onShutdown?.();
    }

    function frame() {
        request = undefined;
        due = 0;
        woken = false;
        drawing = true;
        const runs = host.exports.sx_browser_frame();
        drawing = false;
        if (woken) due = 0;
        if (runs) schedule();
        else shutdown();
    }

    // Asks the browser for the frame that is due.
    function schedule() {
        clearTimeout(timer);
        // A hidden document can receive no further animation frames.
        if (!visible || request !== undefined || due === Infinity) return;
        if (due > 0) timer = setTimeout(wake, Math.min(due, 0x7fffffff));
        else request = requestAnimationFrame(frame);
    }

    // Something happened that a frame reads.
    function wake() {
        woken = true;
        due = 0;
        if (!drawing) schedule();
    }

    function visibility(show) {
        if (show === visible) return;
        visible = show;
        cancelAnimationFrame(request);
        request = undefined;
        if (!show) releaseAll();
        host.exports.sx_browser_visibility(show);
        host.onVisibility?.(show);
        if (show) wake();
        else frame();
    }

    function start() {
        line = document.createElement("input");
        area = document.createElement("textarea");
        for (const editor of editors()) {
            editor.style.cssText = "position:fixed;top:0;left:0;width:1px;height:1px;opacity:0;pointer-events:none;font-size:16px;padding:0;border:0;resize:none;white-space:pre;overflow:hidden";
            editor.tabIndex = -1;
            document.body.append(editor);
        }
        live = document.createElement("div");
        live.setAttribute("aria-live", "polite");
        live.style.cssText = "position:fixed;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)";
        document.body.append(live);
        navigator.keyboard?.getLayoutMap().then(map => { layout = map; }, () => {});
        listeners = new AbortController();
        const {signal} = listeners;
        for (const type of ["pointerdown", "pointermove", "pointerup", "pointercancel", "pointerleave"]) {
            canvas.addEventListener(type, pointer, {signal});
        }
        canvas.addEventListener("lostpointercapture", e => pointer(e, "pointercancel"), {signal});
        // A press takes the focus from the editor while the user types into it.
        canvas.addEventListener("mousedown", e => {
            if (editors().includes(document.activeElement)) e.preventDefault();
        }, {signal});
        canvas.addEventListener("wheel", wheel, {signal, passive: false});
        canvas.addEventListener("dragover", drag, {signal});
        canvas.addEventListener("dragleave", dragLeave, {signal});
        canvas.addEventListener("drop", drag, {signal});
        canvas.addEventListener("contextmenu", e => e.preventDefault(), {signal});
        window.addEventListener("keydown", key, {signal});
        window.addEventListener("keyup", key, {signal});
        window.addEventListener("blur", releaseAll, {signal});
        for (const editor of editors()) {
            editor.addEventListener("beforeinput", before, {signal});
            editor.addEventListener("input", edited, {signal});
            editor.addEventListener("compositionstart", composeStart, {signal});
            editor.addEventListener("compositionupdate", e => compose(e, e.data), {signal});
            editor.addEventListener("compositionend", composeEnd, {signal});
            editor.addEventListener("copy", copy, {signal});
            editor.addEventListener("cut", copy, {signal});
            editor.addEventListener("paste", paste, {signal});
        }
        document.addEventListener("selectionchange", selected, {signal});
        document.addEventListener("visibilitychange", () => visibility(!document.hidden), {signal});
        window.addEventListener("pagehide", e => e.persisted ? visibility(false) : shutdown(), {signal});
        window.addEventListener("pageshow", () => visibility(!document.hidden), {signal});
        // What a frame reads of the page beside the events: the size of the canvas
        // and its density, the room that a keyboard takes, and Reduce Motion.
        sizes = new ResizeObserver(wake);
        sizes.observe(canvas);
        window.addEventListener("resize", wake, {signal});
        window.visualViewport?.addEventListener("resize", wake, {signal});
        matchMedia("(prefers-reduced-motion: reduce)").addEventListener("change", wake, {signal});
        const density = () => {
            matchMedia(`(resolution: ${devicePixelRatio}dppx)`).addEventListener("change", () => {
                density();
                wake();
            }, {signal, once: true});
        };
        density();
        visible = true;
        if (document.hidden) visibility(false);
        else wake();
    }

    return {
        sx_browser_init(ptr, len) {
            if (!webglContext(canvas)) return false;
            document.title = decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
            canvas.tabIndex = 0;
            canvas.style.touchAction = "none";
            return true;
        },
        sx_browser_size(width, height, pixelW, pixelH) {
            const rect = canvas.getBoundingClientRect();
            const w = Math.max(1, rect.width), h = Math.max(1, rect.height);
            const pw = Math.max(1, Math.round(w * devicePixelRatio)), ph = Math.max(1, Math.round(h * devicePixelRatio));
            if (canvas.width !== pw) canvas.width = pw;
            if (canvas.height !== ph) canvas.height = ph;
            const data = new DataView(host.memory.buffer);
            data.setFloat32(width >>> 0, w, true);
            data.setFloat32(height >>> 0, h, true);
            data.setInt32(pixelW >>> 0, pw, true);
            data.setInt32(pixelH >>> 0, ph, true);
        },
        sx_browser_copy(ptr) {
            new Uint8Array(host.memory.buffer, ptr >>> 0, transfer.length).set(transfer);
        },
        sx_browser_start: start,
        sx_browser_dispose: dispose,
        sx_browser_keyboard(show, secure, number, email, lines, returns, capitals, corrects, content) {
            word = undefined;
            if (!show) return input?.blur();
            input = lines ? area : line;
            line.type = secure ? "password" : "text";
            input.inputMode = number ? "numeric" : email ? "email" : "text";
            input.enterKeyHint = ["enter", "go", "next", "search", "send", "done"][returns];
            input.autocapitalize = ["none", "words", "sentences", "characters"][capitals];
            input.spellcheck = !!corrects;
            input.setAttribute("autocorrect", corrects ? "on" : "off");
            input.autocomplete = ["off", "username", "current-password", "one-time-code"][content];
            input.focus({preventScroll: true});
        },
        // The text around the caret, in UTF-8, what of it is selected in UTF-16
        // units, and the box of the caret in the canvas. With `ends` the word that
        // the input method composes is over.
        sx_browser_editor(ptr, len, start, end, x, y, height, ends) {
            if (!input) return;
            const {left, top} = canvas.getBoundingClientRect();
            input.style.left = `${left + x}px`;
            input.style.top = `${top + y}px`;
            input.style.height = `${Math.max(1, height)}px`;
            const text = decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
            if (ends && document.activeElement === input) {
                // The browser gives the word up as the editor loses the focus.
                word = undefined;
                input.blur();
                input.value = text;
                input.focus({preventScroll: true});
            }
            if (word) return;
            if (input.value !== text) input.value = text;
            if (input.selectionStart !== start || input.selectionEnd !== end) input.setSelectionRange(start, end);
            known = {text, start, end};
        },
        sx_browser_clip(ptr, len) {
            clip = decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
        },
        sx_browser_pick(ptr, len, multiple) {
            pick(decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0)), !!multiple);
        },
        sx_browser_keyboard_height: keyboardHeight,
        sx_browser_motion: () => matchMedia("(prefers-reduced-motion: reduce)").matches,
        // Whether the system is Apple's, where the key of a command is Command.
        sx_browser_apple: () => /^(mac|iphone|ipad|ios)/i.test(navigator.userAgentData?.platform || navigator.platform),
        sx_browser_touch: () => matchMedia("(any-pointer: coarse)").matches || navigator.maxTouchPoints > 0,
        sx_browser_badge(count) {
            const promise = count > 0 ? navigator.setAppBadge?.(count) : navigator.clearAppBadge?.();
            promise?.catch(() => {});
        },
        sx_browser_rest(ms) { due = ms; },
        sx_browser_wake: wake,
        // A screen reader says what comes into a live region.
        sx_browser_announce(ptr, len) {
            live.textContent = "";
            const text = decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
            requestAnimationFrame(() => { live.textContent = text; });
        },
        sx_browser_open_url(ptr) {
            const bytes = new Uint8Array(host.memory.buffer, ptr >>> 0);
            window.open(decode.decode(bytes.subarray(0, bytes.indexOf(0))), "_blank", "noopener,noreferrer");
        },
    };
}

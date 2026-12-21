import {webglContext} from "./gl.js";

const encode = new TextEncoder();
const decode = new TextDecoder();

function modifiers(e) {
    return +e.shiftKey | e.ctrlKey << 1 | e.altKey << 2 | e.metaKey << 3;
}

export function platform(host) {
    const {canvas} = host;
    let input, listeners, request, transfer, visible;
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

    function key(e) {
        if (e.target !== input && e.target !== canvas && e.target !== document.body) return;
        const down = e.type === "keydown";
        if (down) host.onGesture?.();
        if (e.isComposing) return;
        if (e.target !== input && ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", " ", "Tab"].includes(e.key)) {
            e.preventDefault();
        }
        // Physical keys keep their identity when Shift or the keyboard layout changes.
        if (!keys.has(e.code)) keys.set(e.code, keys.size + 1);
        const name = e.key.length === 1 ? e.key.toLowerCase() : e.key;
        send(encode.encode(name), length => host.exports.sx_browser_key(
            e.timeStamp, modifiers(e), keys.get(e.code), length, down, e.repeat,
        ));
    }

    function text(e) {
        const composing = e.type === "compositionupdate";
        if (!composing && e.isComposing) return;
        const value = composing ? e.data : e.inputType === "insertLineBreak" ? "\n" : e.data ?? "";
        send(encode.encode(value), length => host.exports.sx_browser_text(
            e.timeStamp, length, composing,
            e.inputType === "deleteContentBackward", e.inputType === "deleteContentForward",
        ));
        if (!composing) e.preventDefault();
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
            if (document.activeElement !== input) canvas.focus({preventScroll: true});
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
        const scale = e.deltaMode === WheelEvent.DOM_DELTA_PAGE ? rect.height : 1;
        host.exports.sx_browser_wheel(e.timeStamp, modifiers(e),
            e.clientX - rect.left, e.clientY - rect.top,
            -e.deltaX * scale, -e.deltaY * scale, e.deltaMode === WheelEvent.DOM_DELTA_PIXEL);
    }

    function dispose() {
        cancelAnimationFrame(request);
        listeners?.abort();
        input?.remove();
        contacts.clear();
        keys.clear();
    }

    function shutdown() {
        dispose();
        host.exports.sx_browser_shutdown();
        host.onShutdown?.();
    }

    function frame() {
        if (!host.exports.sx_browser_frame()) {
            shutdown();
            return;
        }
        if (visible) request = requestAnimationFrame(frame);
    }

    function visibility(show) {
        if (show === visible) return;
        visible = show;
        cancelAnimationFrame(request);
        if (!show) releaseAll();
        host.exports.sx_browser_visibility(show);
        host.onVisibility?.(show);
        // A hidden document can receive no further animation frames.
        if (show) request = requestAnimationFrame(frame);
        else frame();
    }

    function start() {
        input = document.createElement("input");
        input.style.cssText = "position:fixed;top:0;left:0;width:1px;height:1px;opacity:0;pointer-events:none;font-size:16px";
        input.tabIndex = -1;
        document.body.append(input);
        listeners = new AbortController();
        const {signal} = listeners;
        for (const type of ["pointerdown", "pointermove", "pointerup", "pointercancel", "pointerleave"]) {
            canvas.addEventListener(type, pointer, {signal});
        }
        canvas.addEventListener("lostpointercapture", e => pointer(e, "pointercancel"), {signal});
        canvas.addEventListener("wheel", wheel, {signal, passive: false});
        canvas.addEventListener("contextmenu", e => e.preventDefault(), {signal});
        window.addEventListener("keydown", key, {signal});
        window.addEventListener("keyup", key, {signal});
        window.addEventListener("blur", releaseAll, {signal});
        input.addEventListener("beforeinput", text, {signal});
        input.addEventListener("compositionupdate", text, {signal});
        document.addEventListener("visibilitychange", () => visibility(!document.hidden), {signal});
        window.addEventListener("pagehide", e => e.persisted ? visibility(false) : shutdown(), {signal});
        window.addEventListener("pageshow", () => visibility(!document.hidden), {signal});
        visible = true;
        if (document.hidden) visibility(false);
        else request = requestAnimationFrame(frame);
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
            // A windowed canvas truncates fractional backing pixels. The GL
            // viewport and the full-screen surface snap to the nearest pixel.
            const snap = document.fullscreenElement ? Math.round : Math.floor;
            const pw = Math.max(1, snap(w * devicePixelRatio)), ph = Math.max(1, snap(h * devicePixelRatio));
            if (canvas.width !== pw) canvas.width = pw;
            if (canvas.height !== ph) canvas.height = ph;
            const data = new DataView(host.memory.buffer);
            data.setFloat32(width >>> 0, w, true);
            data.setFloat32(height >>> 0, h, true);
            data.setInt32(pixelW >>> 0, Math.max(1, Math.round(w * devicePixelRatio)), true);
            data.setInt32(pixelH >>> 0, Math.max(1, Math.round(h * devicePixelRatio)), true);
        },
        sx_browser_copy(ptr) {
            new Uint8Array(host.memory.buffer, ptr >>> 0, transfer.length).set(transfer);
        },
        sx_browser_start: start,
        sx_browser_dispose: dispose,
        sx_browser_keyboard(show, secure, number, email) {
            if (show) {
                input.type = secure ? "password" : email ? "email" : "text";
                input.inputMode = number ? "numeric" : email ? "email" : "text";
                input.focus({preventScroll: true});
            } else {
                input.blur();
            }
        },
        sx_browser_keyboard_height: () => document.activeElement === input && window.visualViewport
            ? Math.max(0, innerHeight - visualViewport.height - visualViewport.offsetTop) : 0,
        sx_browser_motion: () => matchMedia("(prefers-reduced-motion: reduce)").matches,
        sx_browser_touch: () => matchMedia("(any-pointer: coarse)").matches || navigator.maxTouchPoints > 0,
        sx_browser_badge(count) {
            const promise = count > 0 ? navigator.setAppBadge?.(count) : navigator.clearAppBadge?.();
            promise?.catch(() => {});
        },
        sx_browser_open_url(ptr) {
            const bytes = new Uint8Array(host.memory.buffer, ptr >>> 0);
            window.open(decode.decode(bytes.subarray(0, bytes.indexOf(0))), "_blank", "noopener,noreferrer");
        },
    };
}

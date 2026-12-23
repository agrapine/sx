const decode = new TextDecoder();
const encode = new TextEncoder();

export function webglContext(canvas) {
    return canvas?.getContext("webgl2", {alpha: true, antialias: false, depth: true});
}

export function gl(host) {
    const ctx = webglContext(host.canvas);
    const names = new WeakMap();
    const objects = new Map([[0, null]]);
    const uniforms = new Map();
    let next = 1;
    let buffer, bytes, words, uwords, floats;

    // memory.grow detaches every view of the previous buffer.
    function refresh() {
        if (buffer === host.memory.buffer) return;
        buffer = host.memory.buffer;
        bytes = new Uint8Array(buffer);
        words = new Int32Array(buffer);
        uwords = new Uint32Array(buffer);
        floats = new Float32Array(buffer);
    }

    function string(ptr, length) {
        const start = ptr >>> 0;
        const end = length >= 0 ? start + length : bytes.indexOf(0, start);
        return decode.decode(bytes.subarray(start, end));
    }

    function add(object) {
        if (object === null) return 0;
        const id = next++;
        objects.set(id, object);
        names.set(object, id);
        return id;
    }

    function release(program) {
        const entries = uniforms.get(program);
        if (!entries) return;
        for (const id of entries.values()) objects.delete(id);
        uniforms.delete(program);
    }

    function infoLog(log, capacity, length, out) {
        refresh();
        let size = 0;
        const dst = out >>> 0;
        if (capacity > 0) {
            size = encode.encodeInto(log ?? "", bytes.subarray(dst, dst + capacity - 1)).written;
            bytes[dst + size] = 0;
        }
        if (length) words[length >>> 2] = size;
    }

    function pixels(type, ptr) {
        refresh();
        const start = ptr >>> 0;
        switch (type) {
            case ctx.UNSIGNED_BYTE: return bytes.subarray(start);
            case ctx.BYTE: return new Int8Array(buffer, start);
            case ctx.FLOAT: return floats.subarray(start >>> 2);
            case ctx.INT: return words.subarray(start >>> 2);
            case ctx.SHORT: return new Int16Array(buffer, start);
            case ctx.HALF_FLOAT:
            case ctx.UNSIGNED_SHORT:
            case ctx.UNSIGNED_SHORT_5_6_5:
            case ctx.UNSIGNED_SHORT_4_4_4_4:
            case ctx.UNSIGNED_SHORT_5_5_5_1: return new Uint16Array(buffer, start);
            default: return uwords.subarray(start >>> 2);
        }
    }

    const imports = {
        glCreateShader: type => add(ctx.createShader(type)),
        glShaderSource(id, count, strings, lengths) {
            refresh();
            let source = "";
            const strBase = strings >>> 2;
            const lenBase = lengths >>> 2;
            for (let i = 0; i < count; ++i) {
                source += string(uwords[strBase + i], lengths ? words[lenBase + i] : undefined);
            }
            ctx.shaderSource(objects.get(id), source);
        },
        glCompileShader(id) {
            const shader = objects.get(id);
            ctx.compileShader(shader);
            if (!ctx.getShaderParameter(shader, ctx.COMPILE_STATUS)) console.error(ctx.getShaderInfoLog(shader));
        },
        glGetShaderiv(id, name, out) {
            refresh();
            words[out >>> 2] = ctx.getShaderParameter(objects.get(id), name);
        },
        glGetShaderInfoLog: (id, capacity, length, out) =>
            infoLog(ctx.getShaderInfoLog(objects.get(id)), capacity, length, out),
        glDeleteShader(id) {
            ctx.deleteShader(objects.get(id));
            objects.delete(id);
        },
        glCreateProgram: () => add(ctx.createProgram()),
        glAttachShader: (program, shader) => ctx.attachShader(objects.get(program), objects.get(shader)),
        glLinkProgram(id) {
            release(id);
            const program = objects.get(id);
            ctx.linkProgram(program);
            if (!ctx.getProgramParameter(program, ctx.LINK_STATUS)) console.error(ctx.getProgramInfoLog(program));
            uniforms.set(id, new Map());
        },
        glGetProgramiv(id, name, out) {
            refresh();
            words[out >>> 2] = ctx.getProgramParameter(objects.get(id), name);
        },
        glGetProgramInfoLog: (id, capacity, length, out) =>
            infoLog(ctx.getProgramInfoLog(objects.get(id)), capacity, length, out),
        glDeleteProgram(id) {
            release(id);
            ctx.deleteProgram(objects.get(id));
            objects.delete(id);
        },
        glUseProgram: id => ctx.useProgram(objects.get(id)),
        glGetUniformLocation(program, ptr) {
            refresh();
            const name = string(ptr);
            const entries = uniforms.get(program);
            if (!entries.has(name)) {
                const location = ctx.getUniformLocation(objects.get(program), name);
                // OpenGL specifies -1 for an inactive uniform.
                entries.set(name, location === null ? -1 : add(location));
            }
            return entries.get(name);
        },
        glUniform1f: (id, value) => ctx.uniform1f(objects.get(id) ?? null, value),
        glUniform1i: (id, value) => ctx.uniform1i(objects.get(id) ?? null, value),
        glUniform3f: (id, x, y, z) => ctx.uniform3f(objects.get(id) ?? null, x, y, z),
        glUniform4fv(id, count, ptr) {
            refresh();
            const start = ptr >>> 2;
            ctx.uniform4fv(objects.get(id) ?? null, floats.subarray(start, start + 4 * count));
        },
        glUniformMatrix4fv(id, count, transpose, ptr) {
            refresh();
            const start = ptr >>> 2;
            ctx.uniformMatrix4fv(objects.get(id) ?? null, !!transpose, floats.subarray(start, start + 16 * count));
        },
        glGetUniformBlockIndex(program, ptr) {
            refresh();
            return ctx.getUniformBlockIndex(objects.get(program), string(ptr));
        },
        glUniformBlockBinding: (program, index, binding) =>
            ctx.uniformBlockBinding(objects.get(program), index, binding),
        glBufferData(target, size, ptr, usage) {
            refresh();
            const start = ptr >>> 0;
            const len = size >>> 0;
            ctx.bufferData(target, start ? bytes.subarray(start, start + len) : len, usage);
        },
        glBufferSubData(target, offset, size, ptr) {
            refresh();
            const start = ptr >>> 0;
            const len = size >>> 0;
            ctx.bufferSubData(target, offset >>> 0, bytes.subarray(start, start + len));
        },
        glVertexAttribPointer: (index, size, type, normalized, stride, offset) =>
            ctx.vertexAttribPointer(index, size, type, !!normalized, stride, offset >>> 0),
        glDrawElements: (mode, count, type, offset) =>
            ctx.drawElements(mode, count, type, offset >>> 0),
        glDrawElementsInstanced: (mode, count, type, offset, instances) =>
            ctx.drawElementsInstanced(mode, count, type, offset >>> 0, instances),
        glBindBufferBase: (target, index, id) => ctx.bindBufferBase(target, index, objects.get(id)),
        glBindVertexArray: id => ctx.bindVertexArray(objects.get(id)),
        glTexImage2D: (target, level, format, w, h, border, source, type, ptr) =>
            ctx.texImage2D(target, level, format, w, h, border, source, type, ptr ? pixels(type, ptr) : null),
        glTexSubImage2D: (target, level, x, y, w, h, format, type, ptr) =>
            ctx.texSubImage2D(target, level, x, y, w, h, format, type, pixels(type, ptr)),
        glReadPixels: (x, y, w, h, format, type, ptr) => ctx.readPixels(x, y, w, h, format, type, pixels(type, ptr)),
        glSamplerParameteri: (id, pname, value) => ctx.samplerParameteri(objects.get(id), pname, value),
        glFramebufferTexture2D: (target, attachment, textureTarget, id, level) =>
            ctx.framebufferTexture2D(target, attachment, textureTarget, objects.get(id), level),
        glFramebufferRenderbuffer: (target, attachment, renderTarget, id) =>
            ctx.framebufferRenderbuffer(target, attachment, renderTarget, objects.get(id)),
        glGetRenderbufferParameteriv(target, pname, out) {
            refresh();
            words[out >>> 2] = ctx.getRenderbufferParameter(target, pname);
        },
        glGetIntegerv(name, out) {
            refresh();
            const value = ctx.getParameter(name);
            if (ArrayBuffer.isView(value) || Array.isArray(value)) words.set(value, out >>> 2);
            else words[out >>> 2] = names.get(value) ?? value;
        },
        glInvalidateFramebuffer(target, count, ptr) {
            refresh();
            ctx.invalidateFramebuffer(target, uwords.subarray(ptr >>> 2, (ptr >>> 2) + count));
        },
        glFenceSync: (condition, flags) => add(ctx.fenceSync(condition, flags)),
        glClientWaitSync: (id, flags, timeout) => ctx.clientWaitSync(objects.get(id), flags, Number(timeout)),
        glDeleteSync(id) {
            ctx.deleteSync(objects.get(id));
            objects.delete(id);
        },
    };

    for (const kind of ["Buffer", "Texture", "Framebuffer", "Renderbuffer", "Sampler", "VertexArray"]) {
        imports["glGen" + kind + "s"] = (count, ptr) => {
            refresh();
            for (let i = 0; i < count; ++i) uwords[(ptr >>> 2) + i] = add(ctx["create" + kind]());
        };
        imports["glDelete" + kind + "s"] = (count, ptr) => {
            refresh();
            for (let i = 0; i < count; ++i) {
                const id = uwords[(ptr >>> 2) + i];
                if (!id || !objects.has(id)) continue;
                ctx["delete" + kind](objects.get(id));
                objects.delete(id);
            }
        };
        if (kind !== "VertexArray") {
            imports["glBind" + kind] = (target, id) => ctx["bind" + kind](target, objects.get(id));
        }
    }
    for (const name of [
        "clearColor", "clear", "enable", "disable", "viewport", "flush", "finish", "drawArrays", "lineWidth",
        "enableVertexAttribArray", "depthFunc", "scissor", "texParameteri", "blendFunc",
        "blendFuncSeparate", "cullFace", "activeTexture", "pixelStorei",
        "vertexAttribDivisor", "depthMask", "checkFramebufferStatus", "blitFramebuffer", "getError", "generateMipmap",
        "renderbufferStorage",
    ]) {
        imports["gl" + name[0].toUpperCase() + name.slice(1)] = (...args) => ctx[name](...args);
    }
    return imports;
}

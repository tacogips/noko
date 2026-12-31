"use strict";

const { createHash, randomBytes } = require("node:crypto");
const fs = require("node:fs");
const Module = require("node:module");
const path = require("node:path");

const LIMIT = 15360;
const RECIPE = ["pack.cjs", "package.json", "package-lock.json"];
const MANIFEST_HASH = "def27978db089dc37c7d0a3d63406229e3ad39c78ab53a5bd00af2a1e716ecc0";
const LOCK_HASH = "ea8f33e4f27ec0c3cc67e7eeed63ed7001d52e544efeccb253488787e1f4f617";
const START = "/*replay:start*/";
const END = "/*replay:end*/";
const TAGS = new Set(("html head body meta title style script header main section div h1 h2 h3 " +
    "p small strong span pre form label input select option button").split(" "));
const ATTRS = new Set(("lang charset name content class id role for type disabled size maxlength " +
    "autocomplete spellcheck tabindex hidden").split(" "));

function requireThat(condition, message) {
    if (!condition) throw new Error(message);
}

function digest(bytes, encoding = "hex") {
    return createHash("sha256").update(bytes).digest(encoding);
}

function read(file, label) {
    try {
        requireThat(fs.lstatSync(file).isFile(), label + ": expected a regular file");
        return fs.readFileSync(file);
    } catch (error) {
        if (error.code) throw new Error(label + ": " + error.code);
        throw error;
    }
}

function utf8(bytes, label) {
    let text;
    try {
        text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
    } catch {
        throw new Error(label + ": malformed UTF-8");
    }
    requireThat(!text.startsWith("\uFEFF") && !/[\r\0]/.test(text), label + ": BOM, CR or NUL");
    return text;
}

function inside(root, file) {
    const relative = path.relative(root, file);
    return relative !== "" && relative !== ".." && !relative.startsWith("../") && !path.isAbsolute(relative);
}

function preparedFiles(root) {
    // The coordinator retains this manifest independently of the prepared tree.
    const manifest = process.env.NOKO_BROWSER_MODULE_MANIFEST;
    requireThat(manifest && path.isAbsolute(manifest), "expected absolute NOKO_BROWSER_MODULE_MANIFEST");
    const modules = path.join(__dirname, "node_modules");
    requireThat(fs.lstatSync(modules, { throwIfNoEntry: false })?.isDirectory(), "missing prepared node_modules");
    const inventory = fs.realpathSync(manifest);
    requireThat(!inside(root, inventory) && !inside(modules, inventory), "manifest must be outside checkout and modules");
    const lines = utf8(read(manifest, "prepared manifest"), "prepared manifest").split("\n");
    requireThat(lines.pop() === "" && lines.length > 0, "prepared manifest: expected LF-terminated records");
    const files = new Map();
    const dirs = new Set();
    let previous = "";
    for (const line of lines) {
        const row = /^([a-f0-9]{64})  (node_modules\/[\x20-\x7e]+)$/.exec(line);
        requireThat(row, "prepared manifest: expected SHA-256 and relative module path");
        const [, hash, file] = row;
        const parts = file.split("/");
        requireThat(file > previous && !file.includes("\\") &&
            parts.every(part => part && part !== "." && part !== "..") &&
            !parts.includes(".bin") && !parts.includes(".package-lock.json") &&
            !parts.slice(1).includes("node_modules"),
        "prepared manifest: unsorted, duplicate or invalid path");
        files.set(file, hash);
        for (let i = 1; i < parts.length; i++) dirs.add(parts.slice(0, i).join("/"));
        previous = file;
    }

    const verified = new Set();
    function checkDirectory(relative) {
        requireThat(dirs.delete(relative), "prepared tree: unexpected directory");
        for (const entry of fs.readdirSync(path.join(__dirname, relative), { withFileTypes: true })) {
            const child = relative + "/" + entry.name;
            if (entry.isDirectory()) {
                checkDirectory(child);
            } else {
                requireThat(entry.isFile() && files.has(child), "prepared tree: unexpected file or link");
                const absolute = path.join(__dirname, child);
                requireThat(fs.lstatSync(absolute).nlink === 1, "prepared tree: hard-linked file");
                requireThat(digest(read(absolute, "prepared module file")) === files.get(child),
                    "prepared tree: file digest mismatch");
                files.delete(child);
                verified.add(absolute);
            }
        }
    }
    checkDirectory("node_modules");
    requireThat(files.size === 0 && dirs.size === 0, "prepared tree: missing files or directories");
    return verified;
}

function localTools(root, lockBytes) {
    const verified = preparedFiles(root);
    const { packages } = JSON.parse(lockBytes);
    const names = new Set();
    for (const [key, entry] of Object.entries(packages)) {
        if (key === "") continue;
        const file = path.join(__dirname, key, "package.json");
        requireThat(verified.has(file), "prepared tree: missing locked package");
        const installed = JSON.parse(read(file, "installed package record"));
        requireThat(key === "node_modules/" + installed.name && entry.version === installed.version,
            "prepared tree: installed package name or version differs from lock");
        const dependencies = Object.entries(installed.dependencies ?? {});
        const expected = entry.dependencies ?? {};
        requireThat(dependencies.length === Object.keys(expected).length &&
            dependencies.every(([name, range]) => expected[name] === range),
        "prepared tree: installed dependency edges differ from lock");
        names.add(installed.name);
    }
    for (const file of verified) {
        const parts = path.relative(__dirname, file).split(path.sep);
        const packageEnd = parts[1].startsWith("@") ? 3 : 2;
        requireThat(parts.length > packageEnd && names.has(parts.slice(1, packageEnd).join("/")),
            "prepared tree: file outside locked packages");
    }
    return { verified, terserVersion: packages["node_modules/terser"].version };
}

async function withLocalTools(root, lock, action) {
    const { verified, terserVersion } = localTools(root, lock);
    const resolve = Module._resolveFilename;
    // Guard transitive CommonJS loads too. The prepared package graph is read-only.
    Module._resolveFilename = function (request, ...args) {
        const file = resolve.call(this, request, ...args);
        requireThat(Module.isBuiltin(file) || verified.has(file), "module resolution escaped verified tree");
        return file;
    };
    try {
        const acorn = require("acorn");
        const { minify } = require("terser");
        return await action(acorn, minify, terserVersion);
    } finally {
        Module._resolveFilename = resolve;
    }
}

function document(bytes, label) {
    const html = utf8(bytes, label);
    requireThat(html.endsWith("\n") && !html.endsWith("\n\n"), label + ": expected one terminal LF");
    const raw = [...html.matchAll(/<\/?(?:style|script)(?=[\t\n\f />]|$)/gi)];
    const delimiters = ["<style>", "</style>", "<script>", "</script>"];
    requireThat(raw.length === delimiters.length &&
        raw.every(({ index }, slot) => html.startsWith(delimiters[slot], index)),
    label + ": expected one bare style pair followed by one bare script pair");

    const tags = /<!--(?:[^]*?)-->|<!doctype html>|<\/?[a-zA-Z][a-zA-Z0-9-]*(?:"[^"]*"|'[^']*'|[^<>"'])*>/gy;
    const attrs = /[\t\n\f ]+([a-zA-Z][a-zA-Z0-9_-]*)(?:[\t\n\f ]*=[\t\n\f ]*(?:"([^"]*)"|'([^']*)'|([^\t\n\f "'=<>`]+)))?/gy;
    let blocks = 0;
    let inSelect = false;
    for (let cursor = html.indexOf("<"); cursor !== -1; cursor = html.indexOf("<", cursor)) {
        tags.lastIndex = cursor;
        const match = tags.exec(html);
        requireThat(match, label + ": malformed HTML tag");
        cursor = tags.lastIndex;
        const tag = match[0];
        if (tag === "<!doctype html>") continue;
        if (tag.startsWith("<!--")) {
            requireThat(!/--!?[>]|<!--|^>|^->/.test(tag.slice(4, -3)), label + ": ambiguous HTML comment");
            continue;
        }
        const name = /^<\/?([a-zA-Z][a-zA-Z0-9-]*)/.exec(tag)[1].toLowerCase();
        requireThat(TAGS.has(name), label + ": unexpected HTML element");
        if (name === "style" || name === "script") {
            const slot = 2 * blocks;
            requireThat(!inSelect && slot < 4 && match.index === raw[slot].index && tag === delimiters[slot],
                label + ": ambiguous raw text boundary");
            cursor = raw[slot + 1].index + delimiters[slot + 1].length;
            blocks++;
            continue;
        }
        if (tag.startsWith("</")) {
            requireThat(new RegExp("^</" + name + "[\\t\\n\\f ]*>$", "i").test(tag),
                label + ": malformed closing tag");
            if (name === "select") {
                requireThat(inSelect, label + ": unexpected HTML closing context");
                inSelect = false;
            }
            continue;
        }
        if (name === "select") {
            requireThat(!inSelect, label + ": ambiguous HTML context");
            inSelect = true;
        }
        const seen = new Set();
        const tail = tag.slice(name.length + 1, -1);
        let at = 0;
        while (at < tail.length && !/^[\t\n\f ]*$/.test(tail.slice(at))) {
            attrs.lastIndex = at;
            const attr = attrs.exec(tail);
            requireThat(attr, label + ": malformed HTML attribute");
            const key = attr[1].toLowerCase();
            requireThat(!seen.has(key) && (ATTRS.has(key) || key.startsWith("aria-")),
                label + ": unexpected or duplicate HTML attribute");
            seen.add(key);
            if (key === "charset") {
                requireThat(name === "meta" && (attr[2] ?? attr[3] ?? attr[4])?.toLowerCase() === "utf-8",
                    label + ": unexpected document charset");
            }
            at = attrs.lastIndex;
        }
        if (name === "title") {
            // Title is RCDATA in HTML. Treating markup inside it as elements would
            // allow a raw-text pair that the browser never sees.
            const close = html.indexOf("<", cursor);
            requireThat(close !== -1 && html.startsWith("</title>", close), label + ": ambiguous title");
            cursor = close + "</title>".length;
        }
    }
    requireThat(!inSelect && blocks === 2, label + ": raw text pair hidden in markup");
    const offsets = raw.map(({ index }) => Buffer.byteLength(html.slice(0, index)));
    const style = bytes.subarray(offsets[0] + delimiters[0].length, offsets[1]);
    const start = offsets[2] + delimiters[2].length;
    const end = offsets[3];
    const script = bytes.subarray(start, end);
    const css = style.toString("utf8").replace(/\/\*[^]*?\*\//g, "");
    requireThat(style.length && script.length && !script.includes("<!--") &&
        !/[\\]/.test(css) && !/@(?!media\b)/i.test(css) &&
        !/\b(?:url|src|image|-?webkit-image-set|image-set)\s*\(/i.test(css),
    label + ": empty block or resource syntax");
    return { html, start, end, style, script };
}

function visit(node, callback, parents = []) {
    callback(node, parents);
    parents.push(node);
    for (const child of Object.values(node)) {
        if (Array.isArray(child)) {
            for (const item of child) if (item?.type) visit(item, callback, parents);
        } else if (child?.type) {
            visit(child, callback, parents);
        }
    }
    parents.pop();
}

const FUNCTIONS = new Set(["FunctionDeclaration", "FunctionExpression", "ArrowFunctionExpression"]);
const SCOPES = new Set(["Program", "BlockStatement", "SwitchStatement", "ForStatement",
    "ForInStatement", "ForOfStatement", "CatchClause", ...FUNCTIONS]);

function propertyName(node, parent) {
    return parent && !parent.computed && (
        (parent.type === "MemberExpression" && parent.property === node) ||
        (parent.type === "Property" && parent.key === node));
}

function checkClosed(program, label) {
    const declarations = new Map();
    const bindingIds = new Set();
    function declare(pattern, scope) {
        if (!pattern) return;
        switch (pattern.type) {
            case "Identifier":
                if (!declarations.has(scope)) declarations.set(scope, new Set());
                declarations.get(scope).add(pattern.name);
                bindingIds.add(pattern);
                break;
            case "ObjectPattern":
                for (const entry of pattern.properties) declare(entry.value ?? entry.argument, scope);
                break;
            case "ArrayPattern":
                for (const entry of pattern.elements) declare(entry, scope);
                break;
            case "AssignmentPattern":
                declare(pattern.left, scope);
                break;
            case "RestElement":
                declare(pattern.argument, scope);
                break;
            default:
                throw new Error(label + ": unsupported reducer binding");
        }
    }
    visit(program, (node, parents) => {
        if (FUNCTIONS.has(node.type)) {
            const scope = node.type === "FunctionDeclaration" ? parents.at(-1) : node;
            declare(node.id, scope);
            for (const param of node.params) declare(param, node);
        } else if (node.type === "VariableDeclaration") {
            const scope = parents.findLast(parent => node.kind === "var" ?
                parent.type === "Program" || FUNCTIONS.has(parent.type) : SCOPES.has(parent.type));
            for (const entry of node.declarations) declare(entry.id, scope);
        } else if (node.type === "CatchClause") {
            declare(node.param, node);
        }
    });
    const globals = new Set(["Object", "Array", "undefined", "NaN", "Infinity"]);
    visit(program, (node, parents) => {
        if (node.type !== "Identifier" || bindingIds.has(node) || propertyName(node, parents.at(-1))) return;
        requireThat(globals.has(node.name) || parents.some(parent => declarations.get(parent)?.has(node.name)),
            label + ": reducer references a binding outside its slice");
    });
}

function reducer(page, parse, label) {
    const text = page.script.toString("utf8");
    const start = text.indexOf(START);
    const end = text.indexOf(END);
    requireThat(page.html.split(START).length === 2 && page.html.split(END).length === 2 &&
        start !== -1 && end > start, label + ": expected unique ordered reducer markers");
    requireThat(/^\s*\(\s*(?:\(\s*\)\s*=>|function\s*\(\s*\))\s*\{\s*(['"])use strict\1\s*;\s*$/
        .test(text.slice(0, start)), label + ": reducer must start the script's strict IIFE");
    const tail = end + END.length;
    let program;
    try {
        program = parse(text, { ecmaVersion: 2022 });
        checkClosed(parse('"use strict";\n' + text.slice(start, tail), { ecmaVersion: 2022 }), label);
    } catch (error) {
        if (error instanceof SyntaxError) throw new Error(label + ": invalid JavaScript or non-standalone reducer");
        throw error;
    }
    const call = program.body[0]?.expression;
    const statements = call?.callee?.body?.body;
    requireThat(program.body.length === 1 && call?.type === "CallExpression" &&
        call.arguments.length === 0 && statements?.[0]?.directive === "use strict" &&
        statements.slice(1).every(node => (node.start >= start && node.end <= end) || node.start >= tail),
    label + ": replay markers must enclose complete IIFE statements");
    const binding = statements.find(node => node.type === "FunctionDeclaration" && node.id.name === "reduce");
    requireThat(binding && binding.start > start && binding.end <= end &&
        binding.params.map(node => node.name).join(",") === "s,e", label + ": missing marked function reduce(s,e)");

    const calls = [];
    visit(program, (node, parents) => {
        if (node.type !== "Identifier" || node.name !== "reduce") return;
        const parent = parents.at(-1);
        if (node === binding.id || propertyName(node, parent)) return;
        requireThat(node.start >= tail && parent.type === "CallExpression" &&
            parent.callee === node && parent.arguments.length === 2, label + ": unexpected reduce binding or reference");
        const nested = parents.filter(ancestor => FUNCTIONS.has(ancestor.type)).length > 1;
        if (nested) {
            requireThat(parent.arguments[0].type === "Identifier" && parent.arguments[0].name === "s",
                label + ": production update must use the current reducer state");
        } else {
            requireThat(parent.arguments.every(arg => arg.type === "Literal" && arg.value === null),
                label + ": production init must pass null state and event");
        }
        calls.push(nested);
    });
    requireThat(calls.length === 2 && calls.includes(true) && calls.includes(false),
        label + ": expected production reduce init and update");
    return { slice: page.script.subarray(Buffer.byteLength(text.slice(0, start)),
        Buffer.byteLength(text.slice(0, tail))), binding, text };
}

function mutationEdits({ slice, binding, text }) {
    const ticket = [], complete = [], revoke = [];
    const literal = (node, value) => node?.type === "Literal" && node.value === value;
    visit(binding, (node, parents) => {
        if (node.type === "BinaryExpression" && ["!==", "==="].includes(node.operator) &&
            [node.left, node.right].some(arg => literal(arg, "current"))) {
            const gate = parents.at(-1);
            const rejecting = node.operator === "!==";
            const stage = gate?.left === node ? gate.right : gate?.left;
            requireThat(gate?.type === "LogicalExpression" && gate.operator === (rejecting ? "||" : "&&") &&
                stage?.type === "BinaryExpression" && stage.operator === (rejecting ? "===" : "!==") &&
                [stage.left, stage.right].some(arg => literal(arg, "none")) &&
                [stage.left, stage.right].some(arg => arg.type === "MemberExpression" && !arg.computed &&
                    arg.object.name === "s" && arg.property.name === "stage"),
            "packed reducer: ticket mutation must preserve the stage guard");
            ticket.push(node);
        }
        if (node.type === "SwitchStatement" && node.cases.some(entry => literal(entry.test, "complete")))
            complete.push(node.discriminant);
        if (node.type === "ObjectExpression") {
            const [reset, detail] = node.properties;
            if (node.properties.length === 2 && reset.type === "SpreadElement" &&
                reset.argument.type === "CallExpression" && reset.argument.arguments[0]?.name === "s" &&
                literal(reset.argument.arguments[1], "blocked") &&
                literal(reset.argument.arguments[2], "revoked") && detail.type === "Property" &&
                !detail.computed && detail.key.name === "detail") revoke.push([node, detail.value]);
        }
    });
    requireThat(ticket.length === 1 && complete.length === 1 && revoke.length === 1 &&
        complete[0].type === "Identifier", "packed reducer: mutation anchors changed");
    const cut = node => text.slice(node.start, node.end);
    const [reset, detail] = revoke[0];
    const ticketTest = cut(ticket[0]);
    const op = cut(complete[0]);
    const ticketAfter = ticket[0].operator === "!==" ?
        `("complete"!==${op}&&${ticketTest})` : `("complete"===${op}||${ticketTest})`;
    const edits = {
        ticketEdit: [ticketTest, ticketAfter],
        revokeEdit: [cut(reset), text.slice(reset.start, detail.start) + "s.detail" + text.slice(detail.end, reset.end)],
    };
    for (const [before, after] of Object.values(edits)) {
        requireThat(before !== after && slice.toString("utf8").split(before).length === 2,
            "packed reducer: mutation edit must match exactly once");
    }
    return edits;
}

function receipt(hashes, scriptCsp, styleCsp) {
    return Buffer.from("package webcli\n\n" +
        "// Browser asset recipe v1\n" +
        "// source-sha256 " + hashes.source + "\n" +
        "// recipe-sha256 " + hashes.recipe + "\n" +
        "// document-sha256 " + hashes.document + "\n" +
        "// reducer-sha256 " + hashes.reducer + "\n\n" +
        '@(private)\nbrowser_script_csp :: "' + scriptCsp + '"\n' +
        '@(private)\nbrowser_style_csp :: "' + styleCsp + '"\n');
}

function writePair(outputs) {
    const pending = new Map();
    try {
        for (const [file, bytes] of outputs) {
            const temp = file + "." + randomBytes(12).toString("hex") + ".tmp";
            const fd = fs.openSync(temp, "wx", 0o644);
            pending.set(file, temp);
            try {
                fs.writeFileSync(fd, bytes);
            } finally {
                fs.closeSync(fd);
            }
        }
        for (const [file, temp] of pending) {
            fs.renameSync(temp, file);
            pending.delete(file);
        }
    } finally {
        for (const temp of pending.values()) fs.unlinkSync(temp);
    }
}

async function main() {
    const [option, requestedRoot, mode] = process.argv.slice(2);
    requireThat(process.argv.length === 5 && option === "--root" && path.isAbsolute(requestedRoot) &&
        (mode === "--write" || mode === "--compare"), "usage: node ./pack.cjs --root ABSOLUTE_CHECKOUT --write|--compare");
    requireThat(process.execArgv.length === 0 && !Object.keys(process.env).some(key =>
        /^(?:NODE_OPTIONS|NODE_PATH|NODE_V8_COVERAGE|NODE_COMPILE_CACHE|npm_config_.*)$/i.test(key)),
    "clear Node preload/search, cache, coverage and npm overrides");
    const root = fs.realpathSync(requestedRoot);
    requireThat(__dirname === fs.realpathSync(process.cwd()) && !inside(root, __dirname) && root !== __dirname,
        "run the copied packer from private scratch outside the checkout");
    const inputs = RECIPE.map(file => {
        const copy = read(path.join(__dirname, file), file);
        requireThat(copy.equals(read(path.join(root, "scripts/browser", file), file)), file + ": scratch differs from checkout");
        return copy;
    });
    const [packerHash, manifestHash, lockHash] = inputs.map(bytes => digest(bytes));
    requireThat(manifestHash === MANIFEST_HASH && lockHash === LOCK_HASH, "manifest or portable lock differs from pin");

    const webcli = path.join(root, "odin/webcli");
    requireThat(fs.realpathSync(webcli) === webcli, "browser output directory must be inside checkout");
    const source = read(path.join(webcli, "browser.src.html"), "browser source");
    const page = document(source, "browser source");
    await withLocalTools(root, inputs[2], async ({ parse }, minify, terserVersion) => {
        reducer(page, parse, "browser source");
        let code;
        try {
            ({ code } = await minify(page.script.toString("utf8"), {
                ecma: 2022, compress: { passes: 3 }, mangle: { reserved: ["s", "e", "reduce"] },
                format: { comments: /^replay:/ },
            }));
        } catch {
            throw new Error("browser script: Terser failed");
        }
        requireThat(typeof code === "string" && code.length > 0, "browser script: Terser emitted no code");
        const body = Buffer.concat([source.subarray(0, page.start), Buffer.from(code), source.subarray(page.end)]);
        requireThat(body.length <= LIMIT, "browser document: " + body.length + " bytes exceeds " + LIMIT);
        const packed = document(body, "packed browser");
        requireThat(packed.start === page.start && packed.end === page.start + Buffer.byteLength(code) &&
            packed.style.equals(page.style), "packed browser: raw text boundary changed");
        const marked = reducer(packed, parse, "packed browser");
        const edits = mutationEdits(marked);
        const hashes = {
            source: digest(source), recipe: digest(packerHash + manifestHash + lockHash),
            document: digest(body), reducer: digest(marked.slice),
        };
        const scriptCsp = "sha256-" + digest(packed.script, "base64");
        const styleCsp = "sha256-" + digest(packed.style, "base64");
        const generated = receipt(hashes, scriptCsp, styleCsp);
        const outputs = new Map([
            [path.join(webcli, "browser.html"), body],
            [path.join(webcli, "browser_asset_darwin.odin"), generated],
        ]);
        for (const file of outputs.keys()) {
            const stat = fs.lstatSync(file, { throwIfNoEntry: false });
            requireThat(!stat || stat.isFile(), "browser output: expected a regular file");
        }
        if (mode === "--write") {
            writePair(outputs);
        } else {
            for (const [file, bytes] of outputs) {
                const label = path.basename(file);
                requireThat(bytes.equals(read(file, label)), label + ": regeneration differs");
            }
        }
        console.log(JSON.stringify({
            mode: mode.slice(2), node: process.version, terser: terserVersion, recipeVersion: 1,
            packerHash, manifestHash, lockHash, ...hashes, receipt: digest(generated),
            scriptCsp, styleCsp,
            bytes: { markup: body.length - packed.style.length - packed.script.length,
                style: packed.style.length, script: packed.script.length, document: body.length,
                reducer: marked.slice.length, receipt: generated.length },
            ...edits,
        }));
    });
}

main().catch(error => {
    console.error("FAIL browser pack: " + (error.code ?? error.message));
    process.exitCode = 1;
});

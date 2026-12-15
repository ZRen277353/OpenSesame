const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

function renderStatus(data) {
    const elements = new Map();
    const document = {
        hidden: true,
        addEventListener() {},
        getElementById(id) {
            if (!elements.has(id)) {
                elements.set(id, {
                    textContent: "", checked: false, disabled: false,
                    classList: { toggle() {}, add() {}, remove() {} },
                    addEventListener() {},
                });
            }
            return elements.get(id);
        },
    };
    const window = {
        clearTimeout() {}, setTimeout() {}, setInterval() {},
        ksu: { exec(command, options, callback) { window[callback](0, "", ""); } },
    };
    const context = vm.createContext({ document, window });
    const source = fs.readFileSync(path.join(__dirname, "../module/webroot/app.js"), "utf8");
    vm.runInContext(source, context);
    context.input = data;
    vm.runInContext("applyStatus(input)", context);
    return elements;
}

const active = { loaded: "1", active_hooks_defend: "1", hooks_defend: "1" };

test("device report never presents an already loaded target as waiting", () => {
    const els = renderStatus({ ...active, hooks_defend_state: "target_unobserved" });
    assert.match(els.get("hooksDefendHint").textContent, /已加载.*未覆盖.*更新/);
    assert.doesNotMatch(els.get("hooksDefendHint").textContent, /等待/);
    assert.match(els.get("masterHint").textContent, /已启用/);
});

test("disabled request counts are not presented as verified bypass success", () => {
    const els = renderStatus({ ...active, hooks_defend_state: "requests_disabled",
        hooks_defend_session_blocked: "3", hooks_defend_blocked: "20",
        running_version: "0.4.1", hooks_defend_missed: "2" });
    const hint = els.get("hooksDefendHint").textContent;
    assert.match(hint, /本轮.*3.*请实测/);
    assert.match(hint, /v0\.4\.1/);
    assert.match(hint, /漏过 2 次/);
    assert.doesNotMatch(hint, /已解除|已成功/);
});

test("setup failure and initialization race remain visible", () => {
    const failure = renderStatus({ ...active, hooks_defend_state: "error", hooks_defend_error: "-22" });
    assert.match(failure.get("hooksDefendHint").textContent, /安装失败.*-22/);
    const race = renderStatus({ ...active, hooks_defend_state: "incomplete" });
    assert.match(race.get("hooksDefendHint").textContent, /竞态.*不完整/);
});

test("missing new diagnostics prompts replacement of the independently loaded ko", () => {
    const els = renderStatus(active);
    assert.match(els.get("hooksDefendHint").textContent, /缺少时序状态.*更新/);
});


test("post-load handling is shown without claiming a verified bypass", () => {
    const els = renderStatus({ ...active, hooks_defend_state: "late_requests_disabled",
        hooks_defend_preexisting: "1", hooks_defend_late_disabled: "4",
        hooks_defend_late_error: "0", running_version: "0.5.0" });
    const hint = els.get("hooksDefendHint").textContent;
    assert.match(hint, /后置停用 4 个现有加载探针.*请实测/);
    assert.match(hint, /v0\.5\.0/);
    assert.doesNotMatch(hint, /请提前|已解除|已成功/);
});

test("late failures and partial results remain explicit", () => {
    const failure = renderStatus({ ...active, hooks_defend_state: "late_error",
        hooks_defend_late_error: "-95" });
    assert.match(failure.get("hooksDefendHint").textContent, /后置处理失败.*-95/);
    const partial = renderStatus({ ...active, hooks_defend_state: "late_requests_disabled",
        hooks_defend_late_disabled: "2", hooks_defend_late_error: "-28" });
    assert.match(partial.get("hooksDefendHint").textContent, /后置停用 2.*部分处理错误 -28/);
});

#!/usr/bin/env node
"use strict";

/**
 * 无头生成 v86 快照(state/v86state.bin), 无需打开浏览器。
 *
 * 流程与 packages/runtime/README.md 的 Cold boot 章节完全一致:
 *   冷启动(与 index.html ?boot=true 相同的参数)
 *   → 等待 root shell(inittab 已配置 /bin/login -f root 自动登录)
 *   → echo 3 > /proc/sys/vm/drop_caches && echo 3 > /proc/sys/kernel/printk
 *     && reset && psql -U postgres -d ivorysql -p 1521
 *   → 等待 psql 提示符 → emulator.save_state() → 写入 state/v86state.bin
 *
 * 之后由 release-ivorysql.sh(或 update-v86state.sh) 用 zstd 压缩为 .zst。
 *
 * 用法(在 packages/runtime 目录下):
 *   node scripts/gen-v86state.js [--quiet] [--boot-timeout 秒] [--cmd-timeout 秒] [--out 文件]
 *
 * 前置: build-ivorysql.sh 已完成(update-img.sh 已同步 filesystem/ 并更新 index.html)。
 * 使用仓库自带的 lib/libv86.js + lib/v86.wasm, 保证快照与线上恢复方版本一致。
 */

const fs = require("fs");
const path = require("path");

const RUNTIME_DIR = path.resolve(__dirname, "..");

// ---------------------------- 参数 ----------------------------
const argv = process.argv.slice(2);
function argValue(name, def) {
    const i = argv.indexOf(name);
    return i !== -1 && i + 1 < argv.length ? argv[i + 1] : def;
}
const QUIET = argv.includes("--quiet");
const BOOT_TIMEOUT_MS = parseInt(argValue("--boot-timeout", "900"), 10) * 1000;
const CMD_TIMEOUT_MS = parseInt(argValue("--cmd-timeout", "600"), 10) * 1000;
const OUT_FILE = argValue("--out", path.join(RUNTIME_DIR, "state", "v86state.bin"));
// 无头(node)环境下 IO-APIC 定时器中断不通, 内核会 panic:
//   "Kernel panic - not syncing: IO-APIC + timer doesn't work!"
// 追加 noapic 走传统 PIC 即可正常启动。
// 注意: 这只影响快照生成时的这次引导, 快照恢复后内核跑在 PIC 模式,
// 对在线体验无影响; 线上 ?boot=true 冷启动路径仍用 index.html 的原始 cmdline。
// 传 --append-cmdline "" 可关闭。
const APPEND_CMDLINE = argValue("--append-cmdline", "noapic");

function die(msg) {
    console.error("\n[gen-v86state] ERROR: " + msg);
    process.exit(1);
}

// ---------------------------- 产物定位 ----------------------------
const FS_JSON = path.join(RUNTIME_DIR, "filesystem", "filesystem.json");
if (!fs.existsSync(FS_JSON)) {
    die("找不到 filesystem/filesystem.json, 请先执行 ./build-ivorysql.sh");
}
const fsJson = JSON.parse(fs.readFileSync(FS_JSON, "utf8"));
const bzEntry = (fsJson.fsroot || []).find((e) => e[0] === "bzImage");
if (!bzEntry || !bzEntry[6]) {
    die("filesystem.json 中找不到 bzImage 条目");
}
const BZIMAGE = path.join(RUNTIME_DIR, "filesystem", bzEntry[6]);
const BIOS = path.join(RUNTIME_DIR, "bios", "seabios.bin");
for (const f of [BZIMAGE, BIOS, path.join(RUNTIME_DIR, "lib", "v86.wasm")]) {
    if (!fs.existsSync(f)) die("缺少文件: " + f);
}

// ---------------------------- v86 实例 ----------------------------
// 内核 cmdline 与 index.html 冷启动分支保持一字不差
const CMDLINE = "rw root=host9p rootfstype=9p rootflags=version=9p2000.L,trans=virtio,cache=loose quiet acpi=off console=ttyS0 tsc=reliable mitigations=off random.trust_cpu=on nowatchdog page_poison=on";
// 快照前置命令与 README Cold boot 章节一致(恢复方假设 psql 已在运行)
const SETUP_CMD = "echo 3 > /proc/sys/vm/drop_caches && echo 3 > /proc/sys/kernel/printk && reset && psql -U postgres -d ivorysql -p 1521";

const { V86 } = require(path.join(RUNTIME_DIR, "lib", "libv86.js"));

const emulator = new V86({
    wasm_path: path.join(RUNTIME_DIR, "lib", "v86.wasm"),
    memory_size: 128 * 1024 * 1024,
    vga_memory_size: 2 * 1024 * 1024,
    filesystem: {
        basefs: FS_JSON,
        baseurl: path.join(RUNTIME_DIR, "filesystem") + "/",
    },
    bios: { url: BIOS },
    bzimage: { url: BZIMAGE },
    cmdline: (CMDLINE + (APPEND_CMDLINE ? " " + APPEND_CMDLINE : "")).trim(),
    autostart: true,
    disable_keyboard: true,
    disable_mouse: true,
    disable_speaker: true,
    acpi: true,
});

// ---------------------------- 串口监听 ----------------------------
// 累积最近的串口输出(ring), 匹配用剥离 ANSI 转义后的文本
let tailRaw = "";
const TAIL_MAX = 8192;
emulator.add_listener("serial0-output-byte", (byte) => {
    const ch = String.fromCharCode(byte);
    if (!QUIET) process.stdout.write(ch);
    tailRaw += ch;
    if (tailRaw.length > TAIL_MAX) tailRaw = tailRaw.slice(-TAIL_MAX >> 1);
});

function tailPlain() {
    return tailRaw.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "");
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(pattern, timeoutMs, what) {
    const re = pattern instanceof RegExp ? pattern : new RegExp(pattern);
    const start = Date.now();
    while (!re.test(tailPlain())) {
        if (Date.now() - start > timeoutMs) {
            console.error("\n[gen-v86state] 最近串口输出(供排查):\n" + tailPlain().slice(-1500));
            die(`等待 ${what} 超时(${Math.round(timeoutMs / 1000)}s)`);
        }
        await sleep(500);
    }
}

// ---------------------------- 主流程 ----------------------------
(async () => {
    const t0 = Date.now();
    const sec = () => Math.round((Date.now() - t0) / 1000) + "s";

    console.log(`[gen-v86state] 冷启动中(bzImage: ${bzEntry[6]}, 最长等待 ${BOOT_TIMEOUT_MS / 1000}s)...`);
    // 周期性回车促发提示符输出(对内核启动无害, shell 出现后即可得到回显)
    const poke = setInterval(() => emulator.serial0_send("\n"), 15000);
    await waitFor(/#\s*$/, BOOT_TIMEOUT_MS, "系统启动 / root shell 提示符");
    clearInterval(poke);
    await sleep(2000); // 等待启动收尾(inittab 的 once 任务等)

    console.log(`\n\n[gen-v86state] shell 就绪(${sec()}), 执行快照前置命令`);
    emulator.serial0_send(SETUP_CMD + "\n");
    await waitFor(/ivorysql=#\s*$/, CMD_TIMEOUT_MS, "psql 提示符(ivorysql=#)");

    console.log(`\n[gen-v86state] psql 就绪(${sec()}), 保存快照...`);
    await sleep(1500); // 让最后一屏输出落定
    const state = await emulator.save_state();
    fs.mkdirSync(path.dirname(OUT_FILE), { recursive: true });
    fs.writeFileSync(OUT_FILE, Buffer.from(state));
    console.log(`[gen-v86state] 已写入 ${OUT_FILE} (${(state.byteLength / 1024 / 1024).toFixed(1)} MiB, 耗时 ${sec()})`);

    await emulator.destroy();
    process.exit(0);
})().catch((e) => {
    console.error(e);
    try { emulator.destroy(); } catch (_) { /* 忽略 */ }
    process.exit(1);
});

process.on("SIGINT", () => {
    console.error("\n[gen-v86state] 中断");
    try { emulator.destroy(); } catch (_) { /* 忽略 */ }
    process.exit(130);
});

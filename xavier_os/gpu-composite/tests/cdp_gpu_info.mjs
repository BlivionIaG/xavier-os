// cdp_gpu_info.mjs <port> : asks a running Chromium (--remote-debugging-port=<port>) for SystemInfo.getInfo over the DevTools protocol
// (node >= 22 has a global WebSocket) and prints what chrome://gpu would show: the GL strings, the per-feature status
// (gpu_compositing, rasterization, webgl, ...) and the GPU devices. Ours; no dependency.
const port = process.argv[2] || "9222";
const ver = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
const ws = new WebSocket(ver.webSocketDebuggerUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let id = 0;
const pending = new Map();
ws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && pending.has(d.id)) pending.get(d.id)(d); };
const call = (method, params = {}) => new Promise((res) => { const i = ++id; pending.set(i, res); ws.send(JSON.stringify({ id: i, method, params })); });
const r = await call("SystemInfo.getInfo");
const gpu = r.result?.gpu ?? {};
console.log("browser:", ver.Browser);
console.log("gl_renderer:", gpu.auxAttributes?.glRenderer, "| gl_vendor:", gpu.auxAttributes?.glVendor, "| gl_version:", gpu.auxAttributes?.glVersion);
console.log("devices:", JSON.stringify(gpu.devices));
console.log("features:");
for (const [k, v] of Object.entries(gpu.featureStatus ?? {})) console.log("  " + k + ": " + v);
console.log("driver_bug_workarounds:", (gpu.driverBugWorkarounds ?? []).length);
console.log("aux:", JSON.stringify(gpu.auxAttributes));
ws.close();
process.exit(0);

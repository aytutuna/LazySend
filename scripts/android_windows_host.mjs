// Pairs the Android app on the connected emulator with a Rust host on this PC (LazyKit's cross example, which runs the host the
// Windows app runs) and moves a text and a file each way. The host's port is forwarded with adb reverse: through the emulator's own
// 10.0.2.2 address a download of more than a few hundred KB failed with a TLS decrypt error, which one in the same process does not.
//   node scripts/android_windows_host.mjs <path to the cross example binary>
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const work = join(root, ".scratch", "windows-host");
rmSync(work, { recursive: true, force: true });
mkdirSync(work, { recursive: true });
const outgoing = join(work, "from-windows.bin");
writeFileSync(outgoing, Buffer.alloc(Number(process.env.OUT_BYTES ?? 3 * 1024 * 1024), 7));

const host = spawn(resolve(process.argv[2]), ["host", `dir=${work}`], { stdio: ["pipe", "pipe", "inherit"] });
const seen = [];
let ready;
const lines = createInterface({ input: host.stdout });
lines.on("line", (line) => {
  const event = JSON.parse(line);
  seen.push(event);
  console.log(line);
  if (event.event === "ready") ready = event;
  if (event.event === "paired") {
    host.stdin.write(`text ${event.id} hello from Windows\n`);
    host.stdin.write(`file ${event.id} ${outgoing}\n`);
  }
});
while (!ready) await new Promise((r) => setTimeout(r, 50));

spawnSync("adb", ["reverse", `tcp:${ready.port}`, `tcp:${ready.port}`]);
const link = ready.uri;
// Asynchronous, so the host's lines are still answered while the test waits for what the host queues.
const adb = spawn("adb", [
  "shell", "am", "instrument", "-w", "-e", "class", "com.lazysend.lazysend.link.GuestOnRustTest#theWindowsHostPairsAndExchangesFiles",
  "-e", "windowsLink", `'${link}'`, "com.lazysend.lazysend.debug.test/androidx.test.runner.AndroidJUnitRunner",
]);
let report = "";
adb.stdout.on("data", (chunk) => (report += chunk));
await new Promise((r) => adb.on("close", r));
console.log(report);
spawnSync("adb", ["reverse", "--remove", `tcp:${ready.port}`]);
host.stdin.end("quit\n");
await new Promise((r) => host.on("close", r));

const text = seen.some((e) => e.event === "text" && e.text === "hello Windows");
const file = seen.some((e) => e.event === "file" && e.size === 5 * 1024 * 1024);
console.log(`the host got the text: ${text}, the file: ${file}`);
process.exit(report.includes("OK (1 test)") && text && file ? 0 : 1);

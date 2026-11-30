// Runs the Android app on the connected emulator against things on this computer, which are outside the emulator and so on a
// path that is not loopback.
//   node scripts/android_windows_host.mjs <cross example binary> [reverse|nat]
//     pairs the app with a Rust host (LazyKit's cross example, which runs the host the Windows app runs) and moves a text and a
//     file each way. With reverse (the default) the host's port is forwarded with adb reverse; with nat the app goes to the
//     emulator's own 10.0.2.2 address.
//   node scripts/android_windows_host.mjs tcp
//     sends 4 MB each way through 10.0.2.2 over plain TCP and compares SHA-256, to tell a fault of that path from one of the link.
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { createServer } from "node:net";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const work = join(root, ".scratch", "windows-host");
const runner = "com.lazysend.lazysend.debug.test/androidx.test.runner.AndroidJUnitRunner";
rmSync(work, { recursive: true, force: true });
mkdirSync(work, { recursive: true });
// Android 17 asks an app that targets it for this before it may reach a computer on the network; older systems do not know it.
spawnSync("adb", ["shell", "pm", "grant", "com.lazysend.lazysend.debug", "android.permission.ACCESS_LOCAL_NETWORK"]);

// Asynchronous, so what the host or the server prints is still answered while the test runs.
async function instrument(test, args) {
  const extra = Object.entries(args).flatMap(([k, v]) => ["-e", k, `'${v}'`]);
  const adb = spawn("adb", ["shell", "am", "instrument", "-w", "-e", "class", test, ...extra, runner]);
  let report = "";
  adb.stdout.on("data", (chunk) => (report += chunk));
  await new Promise((r) => adb.on("close", r));
  console.log(report);
  return report.includes("OK (1 test)");
}

async function plainTcp() {
  const size = 4 * 1024 * 1024;
  const pattern = Buffer.alloc(size, 0);
  for (let i = 0; i < size; i++) pattern[i] = (i * 31 + (i >> 8)) & 0xff;
  const sent = createHash("sha256").update(pattern).digest("hex");
  let received = "";
  const server = createServer((socket) => {
    const hash = createHash("sha256");
    let bytes = 0;
    socket.on("data", (chunk) => {
      hash.update(chunk);
      bytes += chunk.length;
    });
    socket.on("end", () => {
      received = `${bytes} ${hash.digest("hex")}`;
      socket.end();
    });
    // In pieces the size of a TLS record, each sent at once, as the link's host sends a file, not in one write.
    socket.setNoDelay(true);
    let at = 0;
    const next = () => {
      if (at >= size) return;
      socket.write(pattern.subarray(at, at + 16389));
      at += 16389;
      setImmediate(next);
    };
    next();
  });
  await new Promise((r) => server.listen(0, process.env.BIND ?? "127.0.0.1", r));
  const port = server.address().port;
  const ok = await instrument("com.lazysend.lazysend.link.EmulatorNetworkTest#plainTcpThroughTheEmulatorNetworkDeliversEveryByteBothWays", {
    tcpPort: port,
  });
  server.close();
  const upload = received === `${size} ${sent}`;
  console.log(`the computer got the upload intact: ${upload}`);
  return ok && upload;
}

async function linkToHost(cross, path) {
  const outgoing = join(work, "from-windows.bin");
  writeFileSync(outgoing, Buffer.alloc(Number(process.env.OUT_BYTES ?? 3 * 1024 * 1024), 7));
  const host = spawn(resolve(cross), ["host", `dir=${work}`], { stdio: ["pipe", "pipe", "inherit"] });
  const seen = [];
  let ready;
  createInterface({ input: host.stdout }).on("line", (line) => {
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
  let link = ready.uri;
  if (path === "nat") link = link.replace("127.0.0.1", "10.0.2.2");
  else spawnSync("adb", ["reverse", `tcp:${ready.port}`, `tcp:${ready.port}`]);
  const ok = await instrument("com.lazysend.lazysend.link.GuestOnRustTest#theWindowsHostPairsAndExchangesFiles", { windowsLink: link });
  if (path !== "nat") spawnSync("adb", ["reverse", "--remove", `tcp:${ready.port}`]);
  host.stdin.end("quit\n");
  await new Promise((r) => host.on("close", r));
  const text = seen.some((e) => e.event === "text" && e.text === "hello Windows");
  const file = seen.some((e) => e.event === "file" && e.size === 5 * 1024 * 1024);
  console.log(`the host got the text: ${text}, the file: ${file}`);
  return ok && text && file;
}

const [first, second] = process.argv.slice(2);
const passed = first === "tcp" ? await plainTcp() : await linkToHost(first, second ?? "reverse");
process.exit(passed ? 0 : 1);

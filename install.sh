#!/bin/bash
set -e

echo "=========================================="
echo "  ⚡ Updating MinxPanel Pro (Live API)    "
echo "=========================================="

mkdir -p /data/panel /data/server /data/backups /data/java /data/tunnels

# 1. Install Java 21 if missing
cd /data/java
if [ ! -d "jdk21" ]; then
  curl -sL "https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse" -o jdk21.tar.gz
  tar -xzf jdk21.tar.gz && mv jdk-21* jdk21 && rm -f jdk21.tar.gz
fi

# 2. Install Node.js dependencies
cd /data/panel
npm init -y >/dev/null 2>&1
npm install express multer adm-zip >/dev/null 2>&1

# 3. Write Updated Backend (server.js)
cat << 'EOF_SERVER' > /data/panel/server.js
const express = require("express");
const fs = require("fs");
const path = require("path");
const { spawn, execSync } = require("child_process");
const multer = require("multer");
const AdmZip = require("adm-zip");
const https = require("https");
const http = require("http");

const app = express();
app.use(express.json({ limit: "50mb" }));

const SERVER_DIR = "/data/server";
const BACKUP_DIR = "/data/backups";
const JAVA_DIR = "/data/java";
const TUNNEL_DIR = "/data/tunnels";
const CONFIG_FILE = "/data/panel/config.json";

[SERVER_DIR, BACKUP_DIR, JAVA_DIR, TUNNEL_DIR].forEach(d => fs.mkdirSync(d, { recursive: true }));

let config = {
  ram: "2048M",
  javaPath: "/data/java/jdk21/bin/java",
  mcVersion: "Unknown",
  port: 25565,
  playitKey: "",
  minekubeCmd: ""
};
if (fs.existsSync(CONFIG_FILE)) {
  try { config = { ...config, ...JSON.parse(fs.readFileSync(CONFIG_FILE, "utf8")) }; } catch (e) {}
}
const saveConfig = () => fs.writeFileSync(CONFIG_FILE, JSON.stringify(config, null, 2));

let mcProcess = null;
let playitProcess = null;
let minekubeProcess = null;
let serverStatus = "OFFLINE";
let consoleLogs = ["[MinxPanel] Control Panel Initialized. Ready to launch server."];
let tunnelLogs = ["[Tunnel] No tunnel running."];
let onlinePlayers = [];

const addLog = (line) => {
  const clean = line.toString().trim();
  if (!clean) return;
  consoleLogs.push(clean);
  if (consoleLogs.length > 500) consoleLogs.shift();
  if (clean.includes("Done (") && clean.includes("For help, type")) serverStatus = "ONLINE";
  const joinMatch = clean.match(/(\w+)\[\/.*\] logged in/);
  if (joinMatch && !onlinePlayers.includes(joinMatch[1])) onlinePlayers.push(joinMatch[1]);
  const leftMatch = clean.match(/(\w+) lost connection/);
  if (leftMatch) onlinePlayers = onlinePlayers.filter(p => p !== leftMatch[1]);
};

const addTunnelLog = (line) => {
  const clean = line.toString().trim();
  if (!clean) return;
  tunnelLogs.push(clean);
  if (tunnelLogs.length > 100) tunnelLogs.shift();
};

function downloadFile(fileUrl, destPath) {
  return new Promise((resolve, reject) => {
    const get = (urlStr) => {
      const client = urlStr.startsWith("https") ? https : http;
      client.get(urlStr, { headers: { "User-Agent": "Mozilla/5.0" } }, (res) => {
        if ([301, 302, 303, 307, 308].includes(res.statusCode) && res.headers.location) {
          return get(new URL(res.headers.location, urlStr).href);
        }
        if (res.statusCode !== 200) return reject(new Error("HTTP " + res.statusCode));
        const file = fs.createWriteStream(destPath);
        res.pipe(file);
        file.on("finish", () => file.close(resolve));
      }).on("error", reject);
    };
    get(fileUrl);
  });
}

// STATUS & CONSOLE
app.get("/api/status", (req, res) => {
  res.json({
    status: serverStatus,
    players: onlinePlayers,
    logs: consoleLogs,
    tunnelLogs,
    playitRunning: !!playitProcess,
    minekubeRunning: !!minekubeProcess,
    config
  });
});

app.post("/api/power", (req, res) => {
  const { action } = req.body;
  if (action === "start") {
    if (mcProcess) return res.json({ error: "Server already running" });
    const jarPath = path.join(SERVER_DIR, "server.jar");
    if (!fs.existsSync(jarPath)) return res.json({ error: "server.jar not found! Install a version first." });
    fs.writeFileSync(path.join(SERVER_DIR, "eula.txt"), "eula=true\n");
    serverStatus = "STARTING";
    onlinePlayers = [];
    addLog("[MinxPanel] Starting Minecraft Server...");
    mcProcess = spawn(config.javaPath, [`-Xmx${config.ram}`, `-Xms512M`, "-jar", "server.jar", "nogui"], { cwd: SERVER_DIR });
    mcProcess.stdout.on("data", (d) => d.toString().split("\n").forEach(addLog));
    mcProcess.stderr.on("data", (d) => d.toString().split("\n").forEach(addLog));
    mcProcess.on("close", (code) => {
      addLog(`[MinxPanel] Server stopped (code ${code}).`);
      mcProcess = null;
      serverStatus = "OFFLINE";
      onlinePlayers = [];
    });
    return res.json({ ok: true });
  }
  if (action === "stop" && mcProcess) {
    mcProcess.stdin.write("stop\n");
    return res.json({ ok: true });
  }
  if (action === "restart" && mcProcess) {
    serverStatus = "RESTARTING";
    mcProcess.stdin.write("stop\n");
    return res.json({ ok: true });
  }
  res.json({ ok: true });
});

app.post("/api/command", (req, res) => {
  const { cmd } = req.body;
  if (!mcProcess) return res.json({ error: "Server is offline" });
  addLog(`> ${cmd}`);
  mcProcess.stdin.write(cmd + "\n");
  res.json({ ok: true });
});

// LIVE PAPERMC VERSIONS LIST (AUTO-FETCH ALL VERSIONS + NEW ONES)
app.get("/api/versions/list", async (req, res) => {
  try {
    const r = await fetch("https://api.papermc.io/v2/projects/paper");
    const data = await r.json();
    // Reverse so newest (26.3, 26.2, 26.1.2, 26.1, 1.21.11...) appear first
    const versions = (data.versions || []).slice().reverse();
    res.json({ versions });
  } catch (e) {
    res.status(500).json({ error: "Failed to fetch PaperMC versions: " + e.message });
  }
});

app.post("/api/version/install", async (req, res) => {
  try {
    const { version, url } = req.body;
    let dlUrl = url;
    if (!dlUrl) {
      const apiRes = await fetch(`https://api.papermc.io/v2/projects/paper/versions/${version}/builds`);
      const data = await apiRes.json();
      if (!data.builds || !data.builds.length) return res.status(400).json({ error: "Version not found on PaperMC" });
      const latest = data.builds[data.builds.length - 1];
      dlUrl = `https://api.papermc.io/v2/projects/paper/versions/${version}/builds/${latest.build}/downloads/${latest.downloads.application.name}`;
    }
    await downloadFile(dlUrl, path.join(SERVER_DIR, "server.jar"));
    config.mcVersion = version;
    saveConfig();
    res.json({ ok: true, version });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/java/install", async (req, res) => {
  try {
    const { javaVer } = req.body;
    const targetDir = path.join(JAVA_DIR, `jdk${javaVer}`);
    if (!fs.existsSync(targetDir)) {
      const url = `https://api.adoptium.net/v3/binary/latest/${javaVer}/ga/linux/x64/jdk/hotspot/normal/eclipse`;
      const tgz = path.join(JAVA_DIR, `jdk${javaVer}.tar.gz`);
      await downloadFile(url, tgz);
      fs.mkdirSync(targetDir, { recursive: true });
      execSync(`tar -xzf "${tgz}" -C "${targetDir}" --strip-components=1 && rm "${tgz}"`);
    }
    config.javaPath = path.join(targetDir, "bin/java");
    saveConfig();
    res.json({ ok: true, javaPath: config.javaPath });
  } catch (e) { res.status(400).json({ error: "Java " + req.body.javaVer + " install failed: " + e.message }); }
});

// TUNNELS: PLAYIT.GG & MINEKUBE
app.post("/api/tunnel/playit", async (req, res) => {
  try {
    const { action, secretKey } = req.body;
    if (action === "stop") {
      if (playitProcess) { playitProcess.kill(); playitProcess = null; }
      addTunnelLog("[Playit.gg] Stopped.");
      return res.json({ ok: true });
    }
    if (playitProcess) return res.json({ error: "Playit.gg already running!" });
    if (secretKey !== undefined) { config.playitKey = secretKey.trim(); saveConfig(); }

    const binPath = path.join(TUNNEL_DIR, "playit-linux-amd64");
    if (!fs.existsSync(binPath)) {
      addTunnelLog("[Playit.gg] Downloading playit agent...");
      await downloadFile("https://github.com/playit-cloud/playit-agent/releases/latest/download/playit-linux-amd64", binPath);
      fs.chmodSync(binPath, 0o755);
    }
    const args = config.playitKey ? ["--secret", config.playitKey] : [];
    addTunnelLog("[Playit.gg] Starting tunnel" + (config.playitKey ? " with Secret Key..." : " (check claim link below)..."));
    playitProcess = spawn(binPath, args, { cwd: TUNNEL_DIR });
    playitProcess.stdout.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    playitProcess.stderr.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    playitProcess.on("close", () => { playitProcess = null; addTunnelLog("[Playit.gg] Exited."); });
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/tunnel/minekube", async (req, res) => {
  try {
    const { action, customCmd } = req.body;
    if (action === "stop") {
      if (minekubeProcess) { minekubeProcess.kill(); minekubeProcess = null; }
      addTunnelLog("[MineKube] Stopped.");
      return res.json({ ok: true });
    }
    if (minekubeProcess) return res.json({ error: "MineKube tunnel already running!" });
    if (!customCmd || !customCmd.trim()) return res.json({ error: "Please enter your MineKube Gate/Connect command or token!" });

    config.minekubeCmd = customCmd.trim();
    saveConfig();

    const gateBin = path.join(TUNNEL_DIR, "gate");
    if (!fs.existsSync(gateBin) && customCmd.includes("gate")) {
      addTunnelLog("[MineKube] Downloading MineKube Gate binary...");
      await downloadFile("https://github.com/minekube/gate/releases/latest/download/gate_linux_amd64", gateBin);
      fs.chmodSync(gateBin, 0o755);
    }
    addTunnelLog("[MineKube] Starting MineKube connection...");
    minekubeProcess = spawn("/bin/bash", ["-c", `export PATH=${TUNNEL_DIR}:$PATH; ${config.minekubeCmd}`], { cwd: TUNNEL_DIR });
    minekubeProcess.stdout.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    minekubeProcess.stderr.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    minekubeProcess.on("close", () => { minekubeProcess = null; addTunnelLog("[MineKube] Exited."); });
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// FILE MANAGER
const upload = multer({ dest: "/tmp/uploads/" });
const safePath = (rel = "") => {
  const resolved = path.resolve(SERVER_DIR, rel.replace(/^\/+/, ""));
  if (!resolved.startsWith(SERVER_DIR)) throw new Error("Invalid path");
  return resolved;
};

app.get("/api/files", (req, res) => {
  try {
    const dir = safePath(req.query.path || "");
    const items = fs.readdirSync(dir).map(name => {
      const full = path.join(dir, name);
      const stat = fs.statSync(full);
      return { name, isDir: stat.isDirectory(), size: stat.size, mtime: stat.mtime };
    }).sort((a, b) => b.isDir - a.isDir || a.name.localeCompare(b.name));
    res.json({ path: req.query.path || "", items });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.get("/api/files/read", (req, res) => {
  try { res.json({ content: fs.readFileSync(safePath(req.query.path), "utf8") }); }
  catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/write", (req, res) => {
  try { fs.writeFileSync(safePath(req.body.path), req.body.content, "utf8"); res.json({ ok: true }); }
  catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/upload", upload.array("files"), (req, res) => {
  try {
    const targetDir = safePath(req.body.path || "");
    for (const f of req.files) fs.renameSync(f.path, path.join(targetDir, f.originalname));
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/url-download", async (req, res) => {
  try {
    const { url, dir, filename } = req.body;
    const targetDir = safePath(dir || "");
    const name = filename || path.basename(new URL(url).pathname) || "downloaded.file";
    await downloadFile(url, path.join(targetDir, name));
    res.json({ ok: true, name });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/delete", (req, res) => {
  try {
    for (const item of req.body.items) fs.rmSync(safePath(item), { recursive: true, force: true });
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/rename", (req, res) => {
  try { fs.renameSync(safePath(req.body.oldPath), safePath(req.body.newPath)); res.json({ ok: true }); }
  catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/archive", (req, res) => {
  try {
    const { items, zipName, dir } = req.body;
    const zip = new AdmZip();
    for (const item of items) {
      const full = safePath(item);
      if (fs.statSync(full).isDirectory()) zip.addLocalFolder(full, path.basename(full));
      else zip.addLocalFile(full);
    }
    zip.writeZip(path.join(safePath(dir || ""), zipName || `archive-${Date.now()}.zip`));
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/files/extract", (req, res) => {
  try {
    const full = safePath(req.body.path);
    new AdmZip(full).extractAllTo(path.dirname(full), true);
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.get("/api/files/download", (req, res) => {
  try { res.download(safePath(req.query.path)); }
  catch (e) { res.status(400).json({ error: e.message }); }
});

// PLUGIN MANAGER
app.get("/api/plugins/search", async (req, res) => {
  try {
    const q = encodeURIComponent(req.query.q || "");
    const r = await fetch(`https://api.modrinth.com/v2/search?query=${q}&facets=[["categories:paper","categories:spigot"],["project_type:mod"]]&limit=20`);
    const data = await r.json();
    res.json(data.hits || []);
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.get("/api/plugins/versions/:id", async (req, res) => {
  try {
    const r = await fetch(`https://api.modrinth.com/v2/project/${req.params.id}/version`);
    const data = await r.json();
    res.json(data.map(v => ({
      id: v.id,
      name: v.name,
      version_number: v.version_number,
      game_versions: v.game_versions,
      loaders: v.loaders,
      file: v.files[0],
      compatible: config.mcVersion === "Unknown" ? true : v.game_versions.includes(config.mcVersion)
    })));
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/plugins/install", async (req, res) => {
  try {
    const { url, filename } = req.body;
    const pluginsDir = path.join(SERVER_DIR, "plugins");
    fs.mkdirSync(pluginsDir, { recursive: true });
    await downloadFile(url, path.join(pluginsDir, filename));
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// SERVER PROPERTIES
app.get("/api/properties", (req, res) => {
  const propFile = path.join(SERVER_DIR, "server.properties");
  const defaults = {
    "motd": "A MinxPanel Minecraft Server",
    "online-mode": "false",
    "gamemode": "survival",
    "difficulty": "normal",
    "max-players": "20",
    "pvp": "true",
    "allow-flight": "true",
    "view-distance": "8",
    "simulation-distance": "6",
    "spawn-protection": "0",
    "white-list": "false",
    "enable-command-block": "true",
    "level-seed": "",
    "level-type": "minecraft:normal"
  };
  if (fs.existsSync(propFile)) {
    fs.readFileSync(propFile, "utf8").split("\n").forEach(line => {
      if (!line || line.startsWith("#") || !line.includes("=")) return;
      const idx = line.indexOf("=");
      defaults[line.slice(0, idx).trim()] = line.slice(idx + 1).trim();
    });
  }
  res.json(defaults);
});

app.post("/api/properties", (req, res) => {
  const propFile = path.join(SERVER_DIR, "server.properties");
  const lines = ["#Minecraft server properties (Managed by MinxPanel)"];
  for (const [k, v] of Object.entries(req.body)) lines.push(`${k}=${v}`);
  fs.writeFileSync(propFile, lines.join("\n") + "\n");
  res.json({ ok: true });
});

// BACKUPS
app.get("/api/backups", (req, res) => {
  const files = fs.readdirSync(BACKUP_DIR).filter(f => f.endsWith(".zip")).map(name => {
    const stat = fs.statSync(path.join(BACKUP_DIR, name));
    return { name, size: stat.size, mtime: stat.mtime };
  }).sort((a, b) => b.mtime - a.mtime);
  res.json(files);
});

app.post("/api/backups/create", (req, res) => {
  try {
    const zip = new AdmZip();
    fs.readdirSync(SERVER_DIR).forEach(item => {
      const full = path.join(SERVER_DIR, item);
      if (fs.statSync(full).isDirectory()) zip.addLocalFolder(full, item);
      else zip.addLocalFile(full);
    });
    const name = `backup-${new Date().toISOString().replace(/[:.]/g, "-")}.zip`;
    zip.writeZip(path.join(BACKUP_DIR, name));
    res.json({ ok: true, name });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/backups/import-link", async (req, res) => {
  try {
    let { url, name } = req.body;
    if (url.includes("mediafire.com/file/")) {
      const html = await (await fetch(url)).text();
      const match = html.match(/https:\/\/download[0-9]+\.mediafire\.com\/[^"']+/);
      if (match) url = match[0];
    }
    const gdMatch = url.match(/drive\.google\.com\/file\/d\/([^/]+)/);
    if (gdMatch) url = `https://drive.google.com/uc?export=download&id=${gdMatch[1]}`;
    const fileName = (name && name.endsWith(".zip") ? name : `imported-${Date.now()}.zip`);
    await downloadFile(url, path.join(BACKUP_DIR, fileName));
    res.json({ ok: true, name: fileName });
  } catch (e) { res.status(400).json({ error: "Link analyze/download failed: " + e.message }); }
});

app.post("/api/backups/restore", (req, res) => {
  try {
    if (mcProcess) return res.status(400).json({ error: "Stop the server before restoring!" });
    const backupFile = path.join(BACKUP_DIR, path.basename(req.body.name));
    if (!fs.existsSync(backupFile)) return res.status(404).json({ error: "Backup not found" });
    fs.readdirSync(SERVER_DIR).forEach(f => fs.rmSync(path.join(SERVER_DIR, f), { recursive: true, force: true }));
    new AdmZip(backupFile).extractAllTo(SERVER_DIR, true);
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/backups/delete", (req, res) => {
  fs.rmSync(path.join(BACKUP_DIR, path.basename(req.body.name)), { force: true });
  res.json({ ok: true });
});

// SETTINGS
app.post("/api/settings", (req, res) => {
  config = { ...config, ...req.body };
  saveConfig();
  res.json({ ok: true, config });
});

app.get("/", (req, res) => res.sendFile(path.join(__dirname, "index.html")));

app.listen(8080, () => console.log("MinxPanel running on port 8080"));
EOF_SERVER

# 4. Write Updated Premium Dark UI (index.html)
cat << 'EOF_HTML' > /data/panel/index.html
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>MinxPanel — Premium Minecraft Control</title>
<style>
  :root {
    --bg: #0b0e14; --card: #131822; --card2: #1a2130; --border: #252f42;
    --accent: #6366f1; --accent-hover: #4f46e5; --green: #10b981;
    --red: #ef4444; --yellow: #f59e0b; --text: #f1f5f9; --muted: #94a3b8;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; font-family: "Inter", system-ui, sans-serif; }
  body { background: var(--bg); color: var(--text); display: flex; flex-direction: column; min-height: 100vh; }
  header { background: var(--card); border-bottom: 1px solid var(--border); padding: 14px 20px; display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 10px; }
  .brand { font-size: 1.25rem; font-weight: 800; background: linear-gradient(90deg, #818cf8, #38bdf8); -webkit-background-clip: text; -webkit-text-fill-color: transparent; }
  .status-bar { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
  .badge { padding: 5px 12px; border-radius: 20px; font-size: 0.8rem; font-weight: 700; background: var(--card2); border: 1px solid var(--border); }
  .badge.ONLINE { color: var(--green); border-color: var(--green); }
  .badge.OFFLINE { color: var(--red); border-color: var(--red); }
  .badge.STARTING, .badge.RESTARTING { color: var(--yellow); border-color: var(--yellow); }
  nav { display: flex; gap: 6px; padding: 10px 20px; background: #0f131c; border-bottom: 1px solid var(--border); overflow-x: auto; }
  nav button { background: transparent; color: var(--muted); border: none; padding: 9px 15px; border-radius: 8px; cursor: pointer; font-weight: 600; white-space: nowrap; transition: 0.2s; }
  nav button.active, nav button:hover { background: var(--accent); color: #fff; }
  main { padding: 20px; max-width: 1200px; width: 100%; margin: 0 auto; flex: 1; }
  .tab { display: none; }
  .tab.active { display: block; }
  .btn { padding: 9px 15px; border-radius: 8px; border: none; font-weight: 600; cursor: pointer; color: #fff; background: var(--accent); transition: 0.2s; font-size: 0.88rem; }
  .btn:hover { background: var(--accent-hover); }
  .btn-green { background: var(--green); } .btn-red { background: var(--red); } .btn-yellow { background: var(--yellow); color: #000; } .btn-dark { background: var(--card2); border: 1px solid var(--border); }
  .card { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 16px; margin-bottom: 16px; }
  .console-box { background: #06080c; border: 1px solid var(--border); border-radius: 10px; height: 340px; overflow-y: auto; padding: 12px; font-family: monospace; font-size: 0.85rem; line-height: 1.5; color: #cbd5e1; margin-bottom: 12px; }
  .row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; margin-bottom: 12px; }
  input, select, textarea { background: var(--card2); border: 1px solid var(--border); color: var(--text); padding: 9px 12px; border-radius: 8px; outline: none; font-size: 0.9rem; }
  input[type="text"], input[type="number"], select { flex: 1; min-width: 160px; }
  .file-row { display: flex; align-items: center; justify-content: space-between; padding: 10px 12px; border-bottom: 1px solid var(--border); gap: 10px; }
  .file-row:hover { background: var(--card2); }
  .dots-menu { position: relative; }
  .dropdown { display: none; position: absolute; right: 0; top: 32px; background: var(--card2); border: 1px solid var(--border); border-radius: 8px; z-index: 50; min-width: 140px; box-shadow: 0 10px 25px rgba(0,0,0,0.5); }
  .dropdown.show { display: block; }
  .dropdown button { width: 100%; text-align: left; background: none; border: none; color: var(--text); padding: 9px 12px; cursor: pointer; font-size: 0.85rem; }
  .dropdown button:hover { background: var(--accent); }
  .prop-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(240px, 1fr)); gap: 12px; }
  .prop-box { background: var(--card2); border: 1px solid var(--border); border-radius: 10px; padding: 14px; display: flex; flex-direction: column; gap: 8px; }
  .prop-box label { font-size: 0.82rem; color: var(--muted); font-weight: 700; text-transform: uppercase; }
  .modal { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.75); z-index: 100; align-items: center; justify-content: center; padding: 16px; }
  .modal.show { display: flex; }
  .modal-content { background: var(--card); border: 1px solid var(--border); border-radius: 12px; max-width: 600px; width: 100%; max-height: 85vh; overflow-y: auto; padding: 20px; }
  .compat-yes { color: var(--green); font-weight: 700; } .compat-no { color: var(--red); font-weight: 700; }
</style>
</head>
<body>
<header>
  <div class="brand">⚡ MinxPanel Pro</div>
  <div class="status-bar">
    <span id="statusBadge" class="badge OFFLINE">OFFLINE</span>
    <span id="playerBadge" class="badge">👥 0 Online</span>
    <span id="verBadge" class="badge">MC: Unknown</span>
  </div>
</header>

<nav>
  <button class="active" onclick="showTab('console', this)">💻 Console</button>
  <button onclick="showTab('files', this)">📁 Files</button>
  <button onclick="showTab('versions', this)">📦 Versions & Java</button>
  <button onclick="showTab('plugins', this)">🧩 Plugins</button>
  <button onclick="showTab('properties', this)">⚙️ Properties</button>
  <button onclick="showTab('backups', this)">💾 Backups</button>
  <button onclick="showTab('settings', this)">🌐 Tunnels & Settings</button>
</nav>

<main>
  <div id="tab-console" class="tab active">
    <div class="row">
      <button class="btn btn-green" onclick="power('start')">▶ Start</button>
      <button class="btn btn-yellow" onclick="power('restart')">🔄 Restart</button>
      <button class="btn btn-red" onclick="power('stop')">⏹ Stop</button>
      <button class="btn btn-dark" onclick="quickOp()">👑 Give OP</button>
      <button class="btn btn-dark" onclick="sendCmd('gamerule keepInventory true')">🎒 KeepInv: ON</button>
      <button class="btn btn-dark" onclick="sendCmd('gamerule keepInventory false')">🎒 KeepInv: OFF</button>
    </div>
    <div id="consoleBox" class="console-box"></div>
    <div class="row">
      <input type="text" id="cmdInput" placeholder="Enter Minecraft console command (e.g. say Hello)..." onkeydown="if(event.key==='Enter') runInputCmd()">
      <button class="btn" onclick="runInputCmd()">Send</button>
    </div>
  </div>

  <div id="tab-files" class="tab">
    <div class="row">
      <button class="btn btn-dark" onclick="loadFiles('')">🏠 Root</button>
      <span id="currentPath" style="color:var(--muted);font-weight:600">/</span>
      <div style="flex:1"></div>
      <input type="file" id="fileUpload" multiple style="display:none" onchange="uploadFiles()">
      <button class="btn" onclick="document.getElementById('fileUpload').click()">⬆ Upload</button>
      <button class="btn btn-dark" onclick="urlDownloadPrompt()">🔗 URL Download</button>
      <button class="btn btn-dark" onclick="bulkArchive()">🗜️ Zip Selected</button>
      <button class="btn btn-red" onclick="bulkDelete()">🗑️ Delete Selected</button>
    </div>
    <div class="card" style="padding:0">
      <div class="file-row" style="background:var(--card2);font-weight:700">
        <div><input type="checkbox" id="selectAll" onchange="toggleAll(this.checked)"> Name</div>
        <div>Actions</div>
      </div>
      <div id="fileList"></div>
    </div>
  </div>

  <div id="tab-versions" class="tab">
    <div class="card">
      <h3 style="margin-bottom:10px">☕ Java Runtime Version</h3>
      <div class="row">
        <button class="btn btn-dark" onclick="installJava(8)">Java 8</button>
        <button class="btn btn-dark" onclick="installJava(17)">Java 17</button>
        <button class="btn" onclick="installJava(21)">Java 21</button>
        <button class="btn btn-green" onclick="installJava(25)">Java 25 (For 26.x+)</button>
      </div>
    </div>
    <div class="card">
      <div class="row" style="justify-content:space-between">
        <h3>📦 All PaperMC Versions (Auto-Updated Live)</h3>
        <button class="btn btn-dark" onclick="loadPaperVersions()">🔄 Refresh List</button>
      </div>
      <div class="row">
        <select id="mcVerSelect"><option>Loading all PaperMC versions...</option></select>
        <button class="btn btn-green" onclick="installPaper(document.getElementById('mcVerSelect').value)">Install Selected Paper</button>
      </div>
      <div class="row">
        <input type="text" id="customVerInput" placeholder="Or paste custom Server JAR URL">
        <button class="btn" onclick="installCustomVer()">Install Custom JAR</button>
      </div>
    </div>
  </div>

  <div id="tab-plugins" class="tab">
    <div class="row">
      <input type="text" id="pluginSearch" placeholder="Search Paper / Spigot plugins (e.g. EssentialsX, LuckPerms, WorldEdit)...">
      <button class="btn" onclick="searchPlugins()">🔍 Search</button>
    </div>
    <div id="pluginResults"></div>
  </div>

  <div id="tab-properties" class="tab">
    <div class="row" style="justify-content:space-between">
      <h3>⚙️ Server Properties</h3>
      <button class="btn btn-green" onclick="saveProperties()">💾 Save Properties</button>
    </div>
    <div id="propGrid" class="prop-grid"></div>
  </div>

  <div id="tab-backups" class="tab">
    <div class="card">
      <h3 style="margin-bottom:10px">🔗 Smart Backup Link Importer (MediaFire / Google Drive / Direct URL)</h3>
      <div class="row">
        <input type="text" id="backupLink" placeholder="Paste MediaFire, Google Drive, or Direct .zip URL here...">
        <input type="text" id="backupLinkName" placeholder="Optional name (e.g. world-backup.zip)">
        <button class="btn" onclick="importBackupLink()">Analyze & Save to Backups</button>
      </div>
    </div>
    <div class="row" style="justify-content:space-between">
      <h3>💾 Saved Backups</h3>
      <button class="btn btn-green" onclick="createBackup()">+ Create New Backup</button>
    </div>
    <div id="backupList" class="card" style="padding:0"></div>
  </div>

  <div id="tab-settings" class="tab">
    <div class="card">
      <h3 style="margin-bottom:10px">🌐 Option 1: Playit.gg Direct Tunnel (Secret Key)</h3>
      <p style="color:var(--muted);font-size:0.85rem;margin-bottom:10px">Paste your Playit.gg Secret Key (from Docker/Agent setup) to connect directly without extra setup:</p>
      <div class="row">
        <input type="text" id="playitKeyInput" placeholder="Paste Playit.gg Secret Key here...">
        <button class="btn btn-green" onclick="controlPlayit('start')">▶ Connect Playit.gg</button>
        <button class="btn btn-red" onclick="controlPlayit('stop')">⏹ Stop</button>
      </div>
    </div>

    <div class="card">
      <h3 style="margin-bottom:10px">🚀 Option 2: MineKube / Alternative Tunnel</h3>
      <p style="color:var(--muted);font-size:0.85rem;margin-bottom:10px">If you don't want to use Playit.gg, enter your MineKube Gate/Connect command or token here:</p>
      <div class="row">
        <input type="text" id="minekubeCmdInput" placeholder="e.g. gate --token YOUR_MINEKUBE_TOKEN">
        <button class="btn btn-green" onclick="controlMinekube('start')">▶ Connect MineKube</button>
        <button class="btn btn-red" onclick="controlMinekube('stop')">⏹ Stop</button>
      </div>
    </div>

    <div class="card">
      <h3 style="margin-bottom:8px">📡 Live Tunnel Logs & Claim URL</h3>
      <div id="tunnelBox" class="console-box" style="height:160px"></div>
    </div>

    <div class="card">
      <h3 style="margin-bottom:12px">🛠️ Server RAM & Port Settings</h3>
      <div class="prop-grid">
        <div class="prop-box"><label>Max RAM Allocation</label><input type="text" id="setRam" value="2048M"></div>
        <div class="prop-box"><label>Server Port</label><input type="number" id="setPort" value="25565"></div>
      </div>
      <div class="row" style="margin-top:14px">
        <button class="btn btn-green" onclick="saveSettings()">Save Settings</button>
      </div>
    </div>
  </div>
</main>

<div id="pluginModal" class="modal">
  <div class="modal-content">
    <div class="row" style="justify-content:space-between">
      <h3 id="modalTitle">Select Plugin Version</h3>
      <button class="btn btn-red" onclick="document.getElementById('pluginModal').classList.remove('show')">✕</button>
    </div>
    <div id="modalVersions"></div>
  </div>
</div>

<div id="editorModal" class="modal">
  <div class="modal-content" style="max-width:800px">
    <div class="row" style="justify-content:space-between">
      <h3 id="editorTitle">Edit File</h3>
      <div>
        <button class="btn btn-green" onclick="saveEditedFile()">Save</button>
        <button class="btn btn-red" onclick="document.getElementById('editorModal').classList.remove('show')">✕</button>
      </div>
    </div>
    <textarea id="editorText" style="width:100%;height:360px;font-family:monospace"></textarea>
  </div>
</div>

<script>
let curDir = "", editingFile = "", loadedInitial = false;
function showTab(name, btn) {
  document.querySelectorAll(".tab").forEach(t => t.classList.remove("active"));
  document.querySelectorAll("nav button").forEach(b => b.classList.remove("active"));
  document.getElementById("tab-" + name).classList.add("active");
  btn.classList.add("active");
  if (name === "files") loadFiles(curDir);
  if (name === "versions") loadPaperVersions();
  if (name === "properties") loadProperties();
  if (name === "backups") loadBackups();
}

async function pollStatus() {
  try {
    const r = await (await fetch("/api/status")).json();
    const sb = document.getElementById("statusBadge");
    sb.textContent = r.status; sb.className = "badge " + r.status;
    document.getElementById("playerBadge").textContent = `👥 ${r.players.length} Online`;
    document.getElementById("verBadge").textContent = `MC: ${r.config.mcVersion}`;
    if (!loadedInitial) {
      document.getElementById("setRam").value = r.config.ram || "2048M";
      document.getElementById("playitKeyInput").value = r.config.playitKey || "";
      document.getElementById("minekubeCmdInput").value = r.config.minekubeCmd || "";
      loadedInitial = true;
    }
    const box = document.getElementById("consoleBox");
    box.innerHTML = r.logs.map(l => `<div>${l.replace(/</g,"&lt;")}</div>`).join("");
    box.scrollTop = box.scrollHeight;
    const tbox = document.getElementById("tunnelBox");
    if (tbox && r.tunnelLogs) {
      tbox.innerHTML = r.tunnelLogs.map(l => `<div>${l.replace(/</g,"&lt;")}</div>`).join("");
      tbox.scrollTop = tbox.scrollHeight;
    }
  } catch (e) {}
}
setInterval(pollStatus, 2000); pollStatus();

async function power(action) {
  const r = await (await fetch("/api/power", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({action}) })).json();
  if (r.error) alert(r.error);
}
async function sendCmd(cmd) {
  await fetch("/api/command", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({cmd}) });
}
function runInputCmd() {
  const inp = document.getElementById("cmdInput");
  if (inp.value.trim()) { sendCmd(inp.value.trim()); inp.value = ""; }
}
function quickOp() {
  const p = prompt("Enter Player Username to give OP:");
  if (p) sendCmd("op " + p);
}

// LIVE PAPER VERSIONS
async function loadPaperVersions() {
  const sel = document.getElementById("mcVerSelect");
  try {
    const r = await (await fetch("/api/versions/list")).json();
    if (r.versions && r.versions.length) {
      sel.innerHTML = r.versions.map(v => `<option value="${v}">Paper ${v}</option>`).join("");
    }
  } catch (e) { sel.innerHTML = "<option>Failed to load versions</option>"; }
}

// TUNNELS
async function controlPlayit(action) {
  const secretKey = document.getElementById("playitKeyInput").value;
  const r = await (await fetch("/api/tunnel/playit", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action, secretKey }) })).json();
  if (r.error) alert(r.error);
}
async function controlMinekube(action) {
  const customCmd = document.getElementById("minekubeCmdInput").value;
  const r = await (await fetch("/api/tunnel/minekube", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action, customCmd }) })).json();
  if (r.error) alert(r.error);
}

async function loadFiles(p) {
  curDir = p;
  document.getElementById("currentPath").textContent = "/" + p;
  const r = await (await fetch("/api/files?path=" + encodeURIComponent(p))).json();
  const list = document.getElementById("fileList");
  let html = p ? `<div class="file-row"><div style="cursor:pointer" onclick="loadFiles('${p.split('/').slice(0,-1).join('/')}')">⬅️ .. (Back)</div><div></div></div>` : "";
  r.items.forEach((it, idx) => {
    const full = p ? `${p}/${it.name}` : it.name;
    html += `<div class="file-row">
      <div style="display:flex;align-items:center;gap:10px">
        <input type="checkbox" class="fcheck" value="${full}">
        <span style="cursor:pointer" onclick="${it.isDir ? `loadFiles('${full}')` : `editFile('${full}')`}">${it.isDir ? "📁" : "📄"} ${it.name}</span>
      </div>
      <div class="dots-menu">
        <button class="btn btn-dark" onclick="toggleDrop(${idx})">⋮</button>
        <div id="drop-${idx}" class="dropdown">
          <button onclick="renameFile('${full}')">✏️ Rename</button>
          ${!it.isDir ? `<button onclick="window.open('/api/files/download?path=${encodeURIComponent(full)}')">⬇ Download</button>` : ""}
          ${it.name.endsWith(".zip") ? `<button onclick="extractFile('${full}')">📂 Extract</button>` : ""}
          <button onclick="archiveOne('${full}')">🗜️ Archive (.zip)</button>
          <button style="color:var(--red)" onclick="deleteItems(['${full}'])">🗑️ Delete</button>
        </div>
      </div>
    </div>`;
  });
  list.innerHTML = html || "<div style='padding:16px;color:var(--muted)'>Folder is empty.</div>";
}
function toggleDrop(i) { document.querySelectorAll(".dropdown").forEach(d => d.classList.remove("show")); document.getElementById("drop-" + i).classList.toggle("show"); }
function toggleAll(chk) { document.querySelectorAll(".fcheck").forEach(c => c.checked = chk); }
const getSelected = () => [...document.querySelectorAll(".fcheck:checked")].map(c => c.value);

async function uploadFiles() {
  const fd = new FormData();
  fd.append("path", curDir);
  for (const f of document.getElementById("fileUpload").files) fd.append("files", f);
  await fetch("/api/files/upload", { method: "POST", body: fd });
  loadFiles(curDir);
}
async function urlDownloadPrompt() {
  const url = prompt("Enter Direct Download URL:");
  if (!url) return;
  const filename = prompt("Save as filename (optional):");
  await fetch("/api/files/url-download", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, dir: curDir, filename }) });
  loadFiles(curDir);
}
async function deleteItems(items) {
  if (!items.length || !confirm("Delete selected items?")) return;
  await fetch("/api/files/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ items }) });
  loadFiles(curDir);
}
const bulkDelete = () => deleteItems(getSelected());
async function bulkArchive() {
  const items = getSelected(); if (!items.length) return alert("Select files first!");
  await fetch("/api/files/archive", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ items, dir: curDir }) });
  loadFiles(curDir);
}
const archiveOne = (item) => fetch("/api/files/archive", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ items: [item], dir: curDir }) }).then(() => loadFiles(curDir));
async function extractFile(p) {
  await fetch("/api/files/extract", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: p }) });
  loadFiles(curDir);
}
async function renameFile(oldPath) {
  const newName = prompt("New name:", oldPath.split("/").pop());
  if (!newName) return;
  const parts = oldPath.split("/"); parts[parts.length - 1] = newName;
  await fetch("/api/files/rename", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ oldPath, newPath: parts.join("/") }) });
  loadFiles(curDir);
}
async function editFile(p) {
  editingFile = p;
  const r = await (await fetch("/api/files/read?path=" + encodeURIComponent(p))).json();
  document.getElementById("editorTitle").textContent = p;
  document.getElementById("editorText").value = r.content;
  document.getElementById("editorModal").classList.add("show");
}
async function saveEditedFile() {
  await fetch("/api/files/write", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: editingFile, content: document.getElementById("editorText").value }) });
  document.getElementById("editorModal").classList.remove("show");
}

async function installJava(javaVer) {
  alert(`Installing Java ${javaVer}... Please wait 20 seconds.`);
  const r = await (await fetch("/api/java/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ javaVer }) })).json();
  alert(r.ok ? `Java ${javaVer} Activated!` : r.error);
}
async function installPaper(version) {
  alert(`Downloading Paper ${version}...`);
  const r = await (await fetch("/api/version/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ version }) })).json();
  alert(r.ok ? `Paper ${version} Installed!` : r.error);
}
function installCustomVer() {
  const val = document.getElementById("customVerInput").value.trim();
  if (!val) return;
  if (val.startsWith("http")) installPaperUrl("Custom", val);
  else installPaper(val);
}
async function installPaperUrl(version, url) {
  const r = await (await fetch("/api/version/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ version, url }) })).json();
  alert(r.ok ? "Installed!" : r.error);
}

async function searchPlugins() {
  const q = document.getElementById("pluginSearch").value;
  const hits = await (await fetch("/api/plugins/search?q=" + encodeURIComponent(q))).json();
  document.getElementById("pluginResults").innerHTML = hits.map(h => `
    <div class="card" style="display:flex;justify-content:space-between;align-items:center;gap:12px">
      <div><h4>${h.title}</h4><p style="color:var(--muted);font-size:0.85rem">${h.description}</p></div>
      <button class="btn" onclick="openPluginVersions('${h.project_id}', '${h.title.replace(/'/g,"")}')">Select Version</button>
    </div>`).join("");
}
async function openPluginVersions(id, title) {
  document.getElementById("modalTitle").textContent = title + " — Choose Version";
  document.getElementById("modalVersions").innerHTML = "Loading versions...";
  document.getElementById("pluginModal").classList.add("show");
  const vers = await (await fetch("/api/plugins/versions/" + id)).json();
  document.getElementById("modalVersions").innerHTML = vers.map(v => `
    <div class="file-row">
      <div>
        <strong>${v.version_number}</strong> <span style="color:var(--muted);font-size:0.8rem">(${v.game_versions.slice(-3).join(", ")})</span><br>
        <span class="${v.compatible ? 'compat-yes' : 'compat-no'}">${v.compatible ? '✅ Compatible with your server' : '❌ Incompatible version'}</span>
      </div>
      <button class="btn ${v.compatible ? 'btn-green' : 'btn-dark'}" onclick="installPlugin('${v.file.url}', '${v.file.filename}')">Install</button>
    </div>`).join("");
}
async function installPlugin(url, filename) {
  await fetch("/api/plugins/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, filename }) });
  alert(`Plugin ${filename} installed to /plugins!`);
  document.getElementById("pluginModal").classList.remove("show");
}

async function loadProperties() {
  const props = await (await fetch("/api/properties")).json();
  document.getElementById("propGrid").innerHTML = Object.entries(props).map(([k, v]) => {
    const isBool = v === "true" || v === "false";
    return `<div class="prop-box">
      <label>${k}</label>
      ${isBool ? `<select class="prop-inp" data-key="${k}"><option value="true" ${v==="true"?"selected":""}>True</option><option value="false" ${v==="false"?"selected":""}>False</option></select>`
               : `<input type="text" class="prop-inp" data-key="${k}" value="${v}">`}
    </div>`;
  }).join("");
}
async function saveProperties() {
  const body = {};
  document.querySelectorAll(".prop-inp").forEach(el => body[el.dataset.key] = el.value);
  await fetch("/api/properties", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify(body) });
  alert("server.properties saved!");
}

async function loadBackups() {
  const list = await (await fetch("/api/backups")).json();
  document.getElementById("backupList").innerHTML = list.map(b => `
    <div class="file-row">
      <div>📦 <strong>${b.name}</strong> <span style="color:var(--muted)">(${(b.size/1024/1024).toFixed(2)} MB)</span></div>
      <div class="row" style="margin:0">
        <button class="btn btn-green" onclick="restoreBackup('${b.name}')">♻️ Auto-Wipe & Restore</button>
        <button class="btn btn-red" onclick="deleteBackup('${b.name}')">🗑️</button>
      </div>
    </div>`).join("") || "<div style='padding:16px;color:var(--muted)'>No backups saved yet.</div>";
}
async function createBackup() {
  await fetch("/api/backups/create", { method: "POST" });
  loadBackups();
}
async function importBackupLink() {
  const url = document.getElementById("backupLink").value.trim();
  const name = document.getElementById("backupLinkName").value.trim();
  if (!url) return;
  alert("Analyzing link & downloading backup...");
  const r = await (await fetch("/api/backups/import-link", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, name }) })).json();
  if (r.error) alert(r.error); else { document.getElementById("backupLink").value = ""; loadBackups(); }
}
async function restoreBackup(name) {
  if (!confirm("WARNING: This will delete all current server files and replace them with this backup! Continue?")) return;
  const r = await (await fetch("/api/backups/restore", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) })).json();
  alert(r.error || "Backup restored successfully! Old files replaced.");
}
async function deleteBackup(name) {
  await fetch("/api/backups/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) });
  loadBackups();
}

async function saveSettings() {
  const ram = document.getElementById("setRam").value;
  await fetch("/api/settings", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ ram }) });
  alert("Settings saved!");
}
</script>
</body>
</html>
EOF_HTML

echo "✅ MinxPanel Pro Updated with Live PaperMC API, Playit.gg & MineKube!"

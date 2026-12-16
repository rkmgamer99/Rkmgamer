#!/bin/bash
set -e

echo "=================================================="
echo "  ⚡ Installing MinxPanel Pro (Mobile + Auto 26.3) "
echo "=================================================="

mkdir -p /data/panel /data/server /data/backups /data/java /data/tunnels

# 1. Install Java 25 (Required for MC 26.x+) & Java 21
cd /data/java
if [ ! -d "jdk25" ]; then
  echo "[1/5] Downloading Java 25 (for 26.3)..."
  curl -sL "https://api.adoptium.net/v3/binary/latest/25/ga/linux/x64/jdk/hotspot/normal/eclipse" -o jdk25.tar.gz || curl -sL "https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse" -o jdk25.tar.gz
  tar -xzf jdk25.tar.gz
  mv jdk-* jdk25
  rm -f jdk25.tar.gz
fi

# 2. Auto-Install Latest PaperMC (26.3 / Latest) if server.jar missing
echo "[2/5] Auto-fetching Latest PaperMC (26.3)..."
LATEST_VER=$(curl -s https://api.papermc.io/v2/projects/paper | grep -oE '"[0-9]+\.[0-9]+(\.[0-9]+)?"' | tail -1 | tr -d '"')
[ -z "$LATEST_VER" ] && LATEST_VER="1.21.4"
LATEST_BUILD=$(curl -s "https://api.papermc.io/v2/projects/paper/versions/${LATEST_VER}/builds" | grep -oE '"build":[0-9]+' | tail -1 | cut -d: -f2)
JAR_NAME=$(curl -s "https://api.papermc.io/v2/projects/paper/versions/${LATEST_VER}/builds" | grep -oE '"name":"paper-[^"]+\.jar"' | tail -1 | cut -d'"' -f4)

if [ ! -f "/data/server/server.jar" ] && [ -n "$JAR_NAME" ]; then
  echo "Downloading Paper ${LATEST_VER} (Build ${LATEST_BUILD})..."
  curl -sL "https://api.papermc.io/v2/projects/paper/versions/${LATEST_VER}/builds/${LATEST_BUILD}/downloads/${JAR_NAME}" -o /data/server/server.jar
  echo "eula=true" > /data/server/eula.txt
fi

# 3. Install Node.js dependencies
echo "[3/5] Installing Panel Packages..."
cd /data/panel
npm init -y >/dev/null 2>&1
npm install express multer adm-zip >/dev/null 2>&1

# 4. Write Backend (server.js)
echo "[4/5] Writing MinxPanel Backend..."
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
  ram: "3072M",
  javaPath: "/data/java/jdk25/bin/java",
  mcVersion: process.env.INIT_VER || "26.3 (Latest)",
  port: 25565,
  playitKey: "",
  minekubeToken: ""
};
if (fs.existsSync(CONFIG_FILE)) {
  try { config = { ...config, ...JSON.parse(fs.readFileSync(CONFIG_FILE, "utf8")) }; } catch (e) {}
}
const saveConfig = () => fs.writeFileSync(CONFIG_FILE, JSON.stringify(config, null, 2));
saveConfig();

let mcProcess = null;
let playitProcess = null;
let minekubeProcess = null;
let serverStatus = "OFFLINE";
let consoleLogs = ["[MinxPanel] Ready! Latest PaperMC & Java 25 pre-installed."];
let tunnelLogs = ["[Tunnel] Ready to connect Playit.gg or MineKube."];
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
    if (!fs.existsSync(jarPath)) return res.json({ error: "server.jar not found!" });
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

// LIVE PAPERMC VERSIONS
app.get("/api/versions/list", async (req, res) => {
  try {
    const r = await fetch("https://api.papermc.io/v2/projects/paper");
    const data = await r.json();
    const versions = (data.versions || []).slice().reverse();
    res.json({ versions });
  } catch (e) { res.status(500).json({ error: e.message }); }
});

app.post("/api/version/install", async (req, res) => {
  try {
    const { version, url } = req.body;
    let dlUrl = url;
    if (!dlUrl) {
      const apiRes = await fetch(`https://api.papermc.io/v2/projects/paper/versions/${version}/builds`);
      const data = await apiRes.json();
      if (!data.builds || !data.builds.length) return res.status(400).json({ error: "Version not found" });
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
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// TUNNELS: PLAYIT.GG & MINEKUBE (DIRECT TOKEN + PLUGIN CONFIG.YML)
const upload = multer({ dest: "/tmp/uploads/" });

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
      addTunnelLog("[Playit.gg] Downloading agent...");
      await downloadFile("https://github.com/playit-cloud/playit-agent/releases/latest/download/playit-linux-amd64", binPath);
      fs.chmodSync(binPath, 0o755);
    }
    const args = config.playitKey ? ["--secret", config.playitKey] : [];
    addTunnelLog("[Playit.gg] Connecting...");
    playitProcess = spawn(binPath, args, { cwd: TUNNEL_DIR });
    playitProcess.stdout.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    playitProcess.stderr.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    playitProcess.on("close", () => { playitProcess = null; addTunnelLog("[Playit.gg] Exited."); });
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// MineKube Direct Token Mode (Gate / Connect)
app.post("/api/tunnel/minekube-direct", async (req, res) => {
  try {
    const { action, token } = req.body;
    if (action === "stop") {
      if (minekubeProcess) { minekubeProcess.kill(); minekubeProcess = null; }
      addTunnelLog("[MineKube Direct] Stopped.");
      return res.json({ ok: true });
    }
    if (minekubeProcess) return res.json({ error: "MineKube already running!" });
    if (!token || !token.trim()) return res.json({ error: "Please enter MineKube Auth Token!" });

    config.minekubeToken = token.trim();
    saveConfig();

    const gateBin = path.join(TUNNEL_DIR, "gate");
    if (!fs.existsSync(gateBin)) {
      addTunnelLog("[MineKube] Downloading MineKube Gate...");
      await downloadFile("https://github.com/minekube/gate/releases/latest/download/gate_linux_amd64", gateBin);
      fs.chmodSync(gateBin, 0o755);
    }
    const gateCfg = path.join(TUNNEL_DIR, "config.yml");
    fs.writeFileSync(gateCfg, `config:\n  bind: 0.0.0.0:25566\n  servers:\n    lobby: localhost:25565\nconnect:\n  enabled: true\n  token: "${config.minekubeToken}"\n`);
    addTunnelLog("[MineKube Direct] Connecting with Auth Token...");
    minekubeProcess = spawn(gateBin, ["-c", gateCfg], { cwd: TUNNEL_DIR });
    minekubeProcess.stdout.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    minekubeProcess.stderr.on("data", d => d.toString().split("\n").forEach(addTunnelLog));
    minekubeProcess.on("close", () => { minekubeProcess = null; addTunnelLog("[MineKube Direct] Exited."); });
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// MineKube Plugin Mode (Uploads plugin .jar + Auto-writes token in plugins/MinekubeConnect/config.yml)
app.post("/api/tunnel/minekube-plugin", upload.single("pluginJar"), (req, res) => {
  try {
    const token = (req.body.token || "").trim();
    const pluginsDir = path.join(SERVER_DIR, "plugins");
    const mkCfgDir = path.join(pluginsDir, "MinekubeConnect");
    fs.mkdirSync(mkCfgDir, { recursive: true });

    if (req.file) {
      fs.renameSync(req.file.path, path.join(pluginsDir, req.file.originalname));
    }
    if (token) {
      config.minekubeToken = token;
      saveConfig();
      fs.writeFileSync(path.join(mkCfgDir, "config.yml"), `# Auto-configured by MinxPanel\ntoken: "${token}"\nenabled: true\n`);
    }
    addTunnelLog("[MineKube Plugin] Plugin & config.yml token saved! Restart MC server to apply.");
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

// FILE MANAGER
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
      return { name, isDir: stat.isDirectory(), size: stat.size };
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
    res.json({ ok: true });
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

// PLUGINS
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
      version_number: v.version_number,
      game_versions: v.game_versions,
      file: v.files[0],
      compatible: config.mcVersion === "Unknown" ? true : v.game_versions.some(g => config.mcVersion.includes(g))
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

// PROPERTIES
app.get("/api/properties", (req, res) => {
  const propFile = path.join(SERVER_DIR, "server.properties");
  const defaults = {
    "motd": "A MinxPanel Mobile Server",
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
    "enable-command-block": "true"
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
  const lines = ["#Minecraft server properties"];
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
    const name = `backup-${Date.now()}.zip`;
    zip.writeZip(path.join(BACKUP_DIR, name));
    res.json({ ok: true });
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
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/backups/restore", (req, res) => {
  try {
    if (mcProcess) return res.status(400).json({ error: "Stop server first!" });
    const backupFile = path.join(BACKUP_DIR, path.basename(req.body.name));
    fs.readdirSync(SERVER_DIR).forEach(f => fs.rmSync(path.join(SERVER_DIR, f), { recursive: true, force: true }));
    new AdmZip(backupFile).extractAllTo(SERVER_DIR, true);
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/backups/delete", (req, res) => {
  fs.rmSync(path.join(BACKUP_DIR, path.basename(req.body.name)), { force: true });
  res.json({ ok: true });
});

app.post("/api/settings", (req, res) => {
  config = { ...config, ...req.body };
  saveConfig();
  res.json({ ok: true });
});

app.get("/", (req, res) => res.sendFile(path.join(__dirname, "index.html")));
app.listen(8080, () => console.log("MinxPanel Mobile Pro running on 8080"));
EOF_SERVER

# 5. Write Mobile-First App UI (index.html)
echo "[5/5] Writing Mobile-First Premium App UI..."
cat << 'EOF_HTML' > /data/panel/index.html
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
<title>MinxPanel Mobile Pro</title>
<style>
  :root {
    --bg: #090c12; --card: #121722; --card2: #1b2232; --border: #273248;
    --accent: #6366f1; --green: #10b981; --red: #ef4444; --yellow: #f59e0b;
    --text: #f8fafc; --muted: #94a3b8;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; -webkit-tap-highlight-color: transparent; }
  body { background: var(--bg); color: var(--text); padding-bottom: 78px; min-height: 100vh; }

  /* Mobile Top App Header */
  header {
    position: sticky; top: 0; z-index: 40;
    background: rgba(18, 23, 34, 0.92); backdrop-filter: blur(12px);
    border-bottom: 1px solid var(--border);
    padding: 14px 16px; display: flex; justify-content: space-between; align-items: center;
  }
  .brand { font-size: 1.2rem; font-weight: 800; background: linear-gradient(90deg, #818cf8, #38bdf8); -webkit-background-clip: text; -webkit-text-fill-color: transparent; }
  .pills { display: flex; gap: 6px; align-items: center; }
  .pill { padding: 5px 10px; border-radius: 99px; font-size: 0.75rem; font-weight: 700; background: var(--card2); border: 1px solid var(--border); }
  .pill.ONLINE { color: var(--green); border-color: var(--green); background: rgba(16,185,129,0.12); }
  .pill.OFFLINE { color: var(--red); border-color: var(--red); background: rgba(239,68,68,0.12); }
  .pill.STARTING, .pill.RESTARTING { color: var(--yellow); border-color: var(--yellow); }

  main { padding: 14px; max-width: 720px; margin: 0 auto; }
  .tab { display: none; animation: fadeIn 0.18s ease; }
  .tab.active { display: block; }
  @keyframes fadeIn { from { opacity: 0; transform: translateY(4px); } to { opacity: 1; transform: translateY(0); } }

  .card { background: var(--card); border: 1px solid var(--border); border-radius: 16px; padding: 16px; margin-bottom: 14px; box-shadow: 0 4px 20px rgba(0,0,0,0.25); }
  .card h3 { font-size: 1rem; margin-bottom: 12px; color: #e2e8f0; }

  /* Mobile Big Touch Buttons */
  .power-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-bottom: 10px; }
  .quick-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-bottom: 12px; }
  .btn {
    padding: 12px 14px; border-radius: 12px; border: none; font-weight: 700;
    cursor: pointer; color: #fff; background: var(--accent); font-size: 0.9rem;
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
  }
  .btn:active { transform: scale(0.97); }
  .btn-green { background: var(--green); }
  .btn-red { background: var(--red); }
  .btn-yellow { background: var(--yellow); color: #000; }
  .btn-dark { background: var(--card2); border: 1px solid var(--border); color: var(--text); }
  .btn-sm { padding: 8px 11px; font-size: 0.8rem; border-radius: 9px; }

  .console-box {
    background: #05070b; border: 1px solid var(--border); border-radius: 14px;
    height: 310px; overflow-y: auto; padding: 12px; font-family: monospace;
    font-size: 0.8rem; line-height: 1.55; color: #cbd5e1; margin-bottom: 10px;
    word-break: break-word;
  }
  .input-row { display: flex; gap: 8px; margin-bottom: 10px; }
  input, select, textarea {
    background: var(--card2); border: 1px solid var(--border); color: var(--text);
    padding: 12px 14px; border-radius: 12px; outline: none; font-size: 0.95rem; width: 100%;
  }

  /* File Manager Mobile Rows */
  .file-row { display: flex; align-items: center; justify-content: space-between; padding: 13px 14px; border-bottom: 1px solid var(--border); gap: 10px; }
  .file-left { display: flex; align-items: center; gap: 10px; overflow: hidden; flex: 1; }
  .file-name { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-size: 0.92rem; font-weight: 500; }
  input[type="checkbox"] { width: 20px; height: 20px; accent-color: var(--accent); flex-shrink: 0; }

  .dots { position: relative; }
  .drop {
    display: none; position: absolute; right: 0; top: 38px; background: var(--card2);
    border: 1px solid var(--border); border-radius: 12px; z-index: 60; min-width: 150px;
    box-shadow: 0 12px 30px rgba(0,0,0,0.65); overflow: hidden;
  }
  .drop.show { display: block; }
  .drop button { width: 100%; text-align: left; background: none; border: none; color: var(--text); padding: 12px 14px; font-size: 0.9rem; border-bottom: 1px solid var(--border); }

  /* Properties Mobile Boxes */
  .prop-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
  .prop-box { background: var(--card2); border: 1px solid var(--border); border-radius: 12px; padding: 12px; }
  .prop-box label { display: block; font-size: 0.72rem; color: var(--muted); font-weight: 700; text-transform: uppercase; margin-bottom: 6px; }

  /* Mobile Bottom Navigation Bar */
  nav.bottom-nav {
    position: fixed; bottom: 0; left: 0; right: 0; z-index: 50;
    background: rgba(18, 23, 34, 0.96); backdrop-filter: blur(14px);
    border-top: 1px solid var(--border);
    display: flex; justify-content: space-around; padding: 6px 4px;
    overflow-x: auto;
  }
  nav.bottom-nav button {
    background: none; border: none; color: var(--muted);
    display: flex; flex-direction: column; align-items: center; gap: 3px;
    font-size: 0.68rem; font-weight: 600; padding: 6px 8px; border-radius: 10px; min-width: 52px;
  }
  nav.bottom-nav button span.ico { font-size: 1.2rem; }
  nav.bottom-nav button.active { color: #818cf8; background: rgba(99, 102, 241, 0.14); }

  .modal { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.82); z-index: 100; align-items: flex-end; justify-content: center; }
  .modal.show { display: flex; }
  .modal-sheet {
    background: var(--card); border-top: 1px solid var(--border);
    border-radius: 20px 20px 0 0; width: 100%; max-width: 720px;
    max-height: 85vh; overflow-y: auto; padding: 18px;
  }
</style>
</head>
<body>

<header>
  <div class="brand">⚡ MinxPanel</div>
  <div class="pills">
    <span id="statusBadge" class="pill OFFLINE">OFFLINE</span>
    <span id="playerBadge" class="pill">👥 0</span>
    <span id="verBadge" class="pill">26.3</span>
  </div>
</header>

<main>
  <!-- 1. CONSOLE -->
  <div id="tab-console" class="tab active">
    <div class="power-grid">
      <button class="btn btn-green" onclick="power('start')">▶ Start</button>
      <button class="btn btn-yellow" onclick="power('restart')">🔄 Restart</button>
      <button class="btn btn-red" onclick="power('stop')">⏹ Stop</button>
    </div>
    <div class="quick-grid">
      <button class="btn btn-dark btn-sm" onclick="quickOp()">👑 Give OP</button>
      <button class="btn btn-dark btn-sm" onclick="sendCmd('gamerule keepInventory true')">🎒 KeepInv ON</button>
      <button class="btn btn-dark btn-sm" onclick="sendCmd('gamerule keepInventory false')">🎒 KeepInv OFF</button>
    </div>
    <div id="consoleBox" class="console-box"></div>
    <div class="input-row">
      <input type="text" id="cmdInput" placeholder="Type command (e.g. say hi)..." onkeydown="if(event.key==='Enter') runInputCmd()">
      <button class="btn" style="width:auto" onclick="runInputCmd()">Send</button>
    </div>
  </div>

  <!-- 2. FILES -->
  <div id="tab-files" class="tab">
    <div class="card" style="padding:12px">
      <div style="display:flex;gap:6px;flex-wrap:wrap;margin-bottom:8px">
        <button class="btn btn-dark btn-sm" onclick="loadFiles('')">🏠 Root</button>
        <input type="file" id="fileUpload" multiple style="display:none" onchange="uploadFiles()">
        <button class="btn btn-sm" onclick="document.getElementById('fileUpload').click()">⬆ Upload</button>
        <button class="btn btn-dark btn-sm" onclick="urlDownloadPrompt()">🔗 URL</button>
        <button class="btn btn-dark btn-sm" onclick="bulkArchive()">🗜️ Zip</button>
        <button class="btn btn-red btn-sm" onclick="bulkDelete()">🗑️ Del</button>
      </div>
      <div id="currentPath" style="font-size:0.8rem;color:var(--muted)">/</div>
    </div>
    <div class="card" style="padding:0;overflow:hidden">
      <div class="file-row" style="background:var(--card2);font-weight:700">
        <div class="file-left"><input type="checkbox" onchange="toggleAll(this.checked)"> <span>Select All</span></div>
        <div>⋮</div>
      </div>
      <div id="fileList"></div>
    </div>
  </div>

  <!-- 3. VERSIONS & JAVA -->
  <div id="tab-versions" class="tab">
    <div class="card">
      <h3>📦 PaperMC Version Changer (All Versions)</h3>
      <div class="input-row">
        <select id="mcVerSelect"><option>Loading versions...</option></select>
      </div>
      <button class="btn btn-green" style="width:100%" onclick="installPaper(document.getElementById('mcVerSelect').value)">⬇ Install Selected Paper Version</button>
    </div>
    <div class="card">
      <h3>☕ Java Runtime Version</h3>
      <div class="prop-grid">
        <button class="btn btn-dark" onclick="installJava(8)">Java 8</button>
        <button class="btn btn-dark" onclick="installJava(17)">Java 17</button>
        <button class="btn btn-dark" onclick="installJava(21)">Java 21</button>
        <button class="btn btn-green" onclick="installJava(25)">Java 25 (26.3)</button>
      </div>
    </div>
  </div>

  <!-- 4. PLUGINS -->
  <div id="tab-plugins" class="tab">
    <div class="input-row">
      <input type="text" id="pluginSearch" placeholder="Search Paper / Spigot plugins...">
      <button class="btn" style="width:auto" onclick="searchPlugins()">🔍</button>
    </div>
    <div id="pluginResults"></div>
  </div>

  <!-- 5. PROPERTIES -->
  <div id="tab-properties" class="tab">
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px">
      <h3>⚙️ Server Properties</h3>
      <button class="btn btn-green btn-sm" onclick="saveProperties()">💾 Save All</button>
    </div>
    <div id="propGrid" class="prop-grid"></div>
  </div>

  <!-- 6. BACKUPS -->
  <div id="tab-backups" class="tab">
    <div class="card">
      <h3>🔗 Smart Link Importer (MediaFire / Drive / URL)</h3>
      <div class="input-row"><input type="text" id="backupLink" placeholder="Paste MediaFire, Drive, or .zip URL..."></div>
      <div class="input-row"><input type="text" id="backupLinkName" placeholder="Optional name (e.g. world.zip)"></div>
      <button class="btn" style="width:100%" onclick="importBackupLink()">Analyze & Save to Backups</button>
    </div>
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
      <h3>💾 Saved Backups</h3>
      <button class="btn btn-green btn-sm" onclick="createBackup()">+ Create Backup</button>
    </div>
    <div id="backupList" class="card" style="padding:0"></div>
  </div>

  <!-- 7. TUNNELS (PLAYIT.GG + MINEKUBE) & SETTINGS -->
  <div id="tab-tunnels" class="tab">
    <div class="card">
      <h3>🚀 MineKube Connect (Option 1: Direct Auth Token)</h3>
      <p style="font-size:0.8rem;color:var(--muted);margin-bottom:10px">Paste your MineKube Auth Token to connect directly:</p>
      <div class="input-row"><input type="text" id="mkDirectToken" placeholder="Paste MineKube Auth Token..."></div>
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:8px">
        <button class="btn btn-green" onclick="connectMinekubeDirect('start')">▶ Connect Token</button>
        <button class="btn btn-red" onclick="connectMinekubeDirect('stop')">⏹ Stop</button>
      </div>
    </div>

    <div class="card">
      <h3>🧩 MineKube Plugin Mode (Plugin .jar + config.yml)</h3>
      <p style="font-size:0.8rem;color:var(--muted);margin-bottom:10px">Upload MineKube Connect plugin .jar & paste token—it auto-configures <b>config.yml</b>:</p>
      <div class="input-row"><input type="file" id="mkPluginFile" accept=".jar"></div>
      <div class="input-row"><input type="text" id="mkPluginToken" placeholder="Paste Token for config.yml..."></div>
      <button class="btn" style="width:100%" onclick="saveMinekubePlugin()">💾 Install Plugin & Set Token</button>
    </div>

    <div class="card">
      <h3>🌐 Playit.gg Tunnel (Secret Key)</h3>
      <div class="input-row"><input type="text" id="playitKeyInput" placeholder="Paste Playit.gg Secret Key..."></div>
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:8px">
        <button class="btn btn-green" onclick="controlPlayit('start')">▶ Connect Playit</button>
        <button class="btn btn-red" onclick="controlPlayit('stop')">⏹ Stop</button>
      </div>
    </div>

    <div class="card">
      <h3>📡 Live Tunnel Logs</h3>
      <div id="tunnelBox" class="console-box" style="height:140px"></div>
    </div>

    <div class="card">
      <h3>🛠️ RAM Settings</h3>
      <div class="input-row"><input type="text" id="setRam" value="3072M" placeholder="e.g. 3072M or 4096M"></div>
      <button class="btn btn-green" style="width:100%" onclick="saveSettings()">Save RAM</button>
    </div>
  </div>
</main>

<!-- MOBILE BOTTOM NAVIGATION -->
<nav class="bottom-nav">
  <button class="active" onclick="showTab('console', this)"><span class="ico">💻</span>Console</button>
  <button onclick="showTab('files', this)"><span class="ico">📁</span>Files</button>
  <button onclick="showTab('versions', this)"><span class="ico">📦</span>Version</button>
  <button onclick="showTab('plugins', this)"><span class="ico">🧩</span>Plugins</button>
  <button onclick="showTab('properties', this)"><span class="ico">⚙️</span>Props</button>
  <button onclick="showTab('backups', this)"><span class="ico">💾</span>Backup</button>
  <button onclick="showTab('tunnels', this)"><span class="ico">🌐</span>Tunnel</button>
</nav>

<!-- PLUGIN MODAL -->
<div id="pluginModal" class="modal">
  <div class="modal-sheet">
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px">
      <h3 id="modalTitle">Select Version</h3>
      <button class="btn btn-red btn-sm" onclick="document.getElementById('pluginModal').classList.remove('show')">✕</button>
    </div>
    <div id="modalVersions"></div>
  </div>
</div>

<!-- EDITOR MODAL -->
<div id="editorModal" class="modal">
  <div class="modal-sheet">
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px">
      <h3 id="editorTitle">Edit File</h3>
      <div>
        <button class="btn btn-green btn-sm" onclick="saveEditedFile()">Save</button>
        <button class="btn btn-red btn-sm" onclick="document.getElementById('editorModal').classList.remove('show')">✕</button>
      </div>
    </div>
    <textarea id="editorText" style="height:320px;font-family:monospace"></textarea>
  </div>
</div>

<script>
let curDir = "", editingFile = "", initDone = false;
function showTab(name, btn) {
  document.querySelectorAll(".tab").forEach(t => t.classList.remove("active"));
  document.querySelectorAll("nav.bottom-nav button").forEach(b => b.classList.remove("active"));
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
    sb.textContent = r.status; sb.className = "pill " + r.status;
    document.getElementById("playerBadge").textContent = `👥 ${r.players.length}`;
    document.getElementById("verBadge").textContent = r.config.mcVersion;
    if (!initDone) {
      document.getElementById("setRam").value = r.config.ram || "3072M";
      document.getElementById("playitKeyInput").value = r.config.playitKey || "";
      document.getElementById("mkDirectToken").value = r.config.minekubeToken || "";
      document.getElementById("mkPluginToken").value = r.config.minekubeToken || "";
      initDone = true;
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
const sendCmd = cmd => fetch("/api/command", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({cmd}) });
function runInputCmd() {
  const inp = document.getElementById("cmdInput");
  if (inp.value.trim()) { sendCmd(inp.value.trim()); inp.value = ""; }
}
function quickOp() {
  const p = prompt("Enter Player Username for OP:");
  if (p) sendCmd("op " + p);
}

async function loadPaperVersions() {
  const sel = document.getElementById("mcVerSelect");
  const r = await (await fetch("/api/versions/list")).json();
  if (r.versions) sel.innerHTML = r.versions.map(v => `<option value="${v}">Paper ${v}</option>`).join("");
}

async function connectMinekubeDirect(action) {
  const token = document.getElementById("mkDirectToken").value;
  const r = await (await fetch("/api/tunnel/minekube-direct", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action, token }) })).json();
  if (r.error) alert(r.error);
}

async function saveMinekubePlugin() {
  const fd = new FormData();
  const fileInp = document.getElementById("mkPluginFile");
  if (fileInp.files[0]) fd.append("pluginJar", fileInp.files[0]);
  fd.append("token", document.getElementById("mkPluginToken").value);
  const r = await (await fetch("/api/tunnel/minekube-plugin", { method: "POST", body: fd })).json();
  alert(r.ok ? "MineKube Plugin & config.yml Token Saved!" : r.error);
}

async function controlPlayit(action) {
  const secretKey = document.getElementById("playitKeyInput").value;
  const r = await (await fetch("/api/tunnel/playit", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action, secretKey }) })).json();
  if (r.error) alert(r.error);
}

async function loadFiles(p) {
  curDir = p;
  document.getElementById("currentPath").textContent = "/" + p;
  const r = await (await fetch("/api/files?path=" + encodeURIComponent(p))).json();
  let html = p ? `<div class="file-row"><div class="file-left" onclick="loadFiles('${p.split('/').slice(0,-1).join('/')}')">⬅️ .. (Back)</div></div>` : "";
  r.items.forEach((it, idx) => {
    const full = p ? `${p}/${it.name}` : it.name;
    html += `<div class="file-row">
      <div class="file-left">
        <input type="checkbox" class="fcheck" value="${full}">
        <span class="file-name" onclick="${it.isDir ? `loadFiles('${full}')` : `editFile('${full}')`}">${it.isDir ? "📁" : "📄"} ${it.name}</span>
      </div>
      <div class="dots">
        <button class="btn btn-dark btn-sm" onclick="toggleDrop(${idx})">⋮</button>
        <div id="drop-${idx}" class="drop">
          <button onclick="renameFile('${full}')">✏️ Rename</button>
          ${!it.isDir ? `<button onclick="window.open('/api/files/download?path=${encodeURIComponent(full)}')">⬇ Download</button>` : ""}
          ${it.name.endsWith(".zip") ? `<button onclick="extractFile('${full}')">📂 Extract</button>` : ""}
          <button onclick="archiveOne('${full}')">🗜️ Archive</button>
          <button style="color:var(--red)" onclick="deleteItems(['${full}'])">🗑️ Delete</button>
        </div>
      </div>
    </div>`;
  });
  document.getElementById("fileList").innerHTML = html || "<div style='padding:16px;color:var(--muted)'>Empty folder</div>";
}
function toggleDrop(i) { document.querySelectorAll(".drop").forEach(d => d.classList.remove("show")); document.getElementById("drop-" + i).classList.toggle("show"); }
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
  const url = prompt("Direct Download URL:");
  if (!url) return;
  await fetch("/api/files/url-download", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, dir: curDir }) });
  loadFiles(curDir);
}
async function deleteItems(items) {
  if (!items.length || !confirm("Delete selected?")) return;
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
const extractFile = (p) => fetch("/api/files/extract", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: p }) }).then(() => loadFiles(curDir));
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
const saveEditedFile = () => fetch("/api/files/write", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: editingFile, content: document.getElementById("editorText").value }) }).then(() => document.getElementById("editorModal").classList.remove("show"));

const installJava = v => { alert(`Installing Java ${v}...`); fetch("/api/java/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ javaVer: v }) }).then(r=>r.json()).then(d=>alert(d.ok?"Done!":d.error)); };
const installPaper = v => { alert(`Installing Paper ${v}...`); fetch("/api/version/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ version: v }) }).then(r=>r.json()).then(d=>alert(d.ok?"Installed!":d.error)); };

async function searchPlugins() {
  const q = document.getElementById("pluginSearch").value;
  const hits = await (await fetch("/api/plugins/search?q=" + encodeURIComponent(q))).json();
  document.getElementById("pluginResults").innerHTML = hits.map(h => `
    <div class="card" style="display:flex;justify-content:space-between;align-items:center;gap:10px">
      <div><h4>${h.title}</h4><p style="color:var(--muted);font-size:0.8rem">${h.description}</p></div>
      <button class="btn btn-sm" onclick="openPluginVersions('${h.project_id}', '${h.title.replace(/'/g,"")}')">Versions</button>
    </div>`).join("");
}
async function openPluginVersions(id, title) {
  document.getElementById("modalTitle").textContent = title;
  document.getElementById("modalVersions").innerHTML = "Loading...";
  document.getElementById("pluginModal").classList.add("show");
  const vers = await (await fetch("/api/plugins/versions/" + id)).json();
  document.getElementById("modalVersions").innerHTML = vers.map(v => `
    <div class="file-row">
      <div><strong>${v.version_number}</strong><br><span style="color:${v.compatible?'var(--green)':'var(--red)'};font-size:0.8rem">${v.compatible?'✅ Compatible':'❌ Incompatible'}</span></div>
      <button class="btn btn-sm ${v.compatible?'btn-green':'btn-dark'}" onclick="installPlugin('${v.file.url}', '${v.file.filename}')">Install</button>
    </div>`).join("");
}
const installPlugin = (url, filename) => fetch("/api/plugins/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, filename }) }).then(() => { alert("Installed!"); document.getElementById("pluginModal").classList.remove("show"); });

async function loadProperties() {
  const props = await (await fetch("/api/properties")).json();
  document.getElementById("propGrid").innerHTML = Object.entries(props).map(([k, v]) => {
    const isBool = v === "true" || v === "false";
    return `<div class="prop-box"><label>${k}</label>${isBool ? `<select class="prop-inp" data-key="${k}"><option value="true" ${v==="true"?"selected":""}>True</option><option value="false" ${v==="false"?"selected":""}>False</option></select>` : `<input type="text" class="prop-inp" data-key="${k}" value="${v}">`}</div>`;
  }).join("");
}
function saveProperties() {
  const body = {};
  document.querySelectorAll(".prop-inp").forEach(el => body[el.dataset.key] = el.value);
  fetch("/api/properties", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify(body) }).then(() => alert("Saved!"));
}

async function loadBackups() {
  const list = await (await fetch("/api/backups")).json();
  document.getElementById("backupList").innerHTML = list.map(b => `
    <div class="file-row">
      <div>📦 <b>${b.name}</b> <small style="color:var(--muted)">(${(b.size/1048576).toFixed(1)}MB)</small></div>
      <div style="display:flex;gap:6px">
        <button class="btn btn-green btn-sm" onclick="restoreBackup('${b.name}')">Restore</button>
        <button class="btn btn-red btn-sm" onclick="deleteBackup('${b.name}')">🗑️</button>
      </div>
    </div>`).join("") || "<div style='padding:14px;color:var(--muted)'>No backups yet</div>";
}
const createBackup = () => fetch("/api/backups/create", { method: "POST" }).then(loadBackups);
async function importBackupLink() {
  const url = document.getElementById("backupLink").value.trim();
  const name = document.getElementById("backupLinkName").value.trim();
  if (!url) return;
  alert("Downloading backup...");
  const r = await (await fetch("/api/backups/import-link", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, name }) })).json();
  if (r.error) alert(r.error); else { document.getElementById("backupLink").value = ""; loadBackups(); }
}
function restoreBackup(name) {
  if (!confirm("Wipe old files and restore this backup?")) return;
  fetch("/api/backups/restore", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) }).then(r=>r.json()).then(d=>alert(d.error||"Restored!"));
}
const deleteBackup = name => fetch("/api/backups/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) }).then(loadBackups);
const saveSettings = () => fetch("/api/settings", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ ram: document.getElementById("setRam").value }) }).then(() => alert("Saved!"));
</script>
</body>
</html>
EOF_HTML

echo "=================================================="
echo " ✅ MinxPanel Mobile Pro + Paper 26.3 Ready!      "
echo "=================================================="

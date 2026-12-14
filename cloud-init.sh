#!/bin/bash
# Instalación automática del servidor de Minecraft (vanilla) en Oracle Cloud (Ubuntu, ARM).
# Se pega en "cloud-init script" al crear la instancia. Log: /var/log/minecraft-setup.log
exec > >(tee -a /var/log/minecraft-setup.log) 2>&1
set -euxo pipefail

MC_VERSION="26.4"
MC_DIR=/opt/minecraft
HEAP=6G    # 6 GB de 12: sobra para 3-4 jugadores y mantiene la RAM usada >20% (evita que Oracle marque la máquina como inactiva)

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl python3 tar zstd netfilter-persistent iptables-persistent

# ---------- Java 25 ----------
if ! apt-get install -y openjdk-25-jre-headless; then
  apt-get install -y wget apt-transport-https gpg
  wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor -o /usr/share/keyrings/adoptium.gpg
  echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb $(. /etc/os-release; echo $VERSION_CODENAME) main" > /etc/apt/sources.list.d/adoptium.list
  apt-get update
  apt-get install -y temurin-25-jre
fi
java -version

# ---------- Usuario y carpetas ----------
id minecraft || useradd -r -m -d "$MC_DIR" -s /bin/bash minecraft
mkdir -p "$MC_DIR/server" "$MC_DIR/backups" "$MC_DIR/bin"
chmod 755 "$MC_DIR" "$MC_DIR/backups"

# ---------- Script para descargar/actualizar el server.jar ----------
cat > "$MC_DIR/bin/mc-install-version.sh" <<'EOF'
#!/bin/bash
# Uso: sudo /opt/minecraft/bin/mc-install-version.sh 26.4
set -euo pipefail
VER="${1:?Indica la versión, p.ej. 26.4}"
DIR=/opt/minecraft/server
python3 - "$VER" "$DIR" <<'PY'
import json, sys, urllib.request, hashlib
ver, d = sys.argv[1], sys.argv[2]
m = json.load(urllib.request.urlopen("https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"))
v = next(x for x in m["versions"] if x["id"] == ver)
info = json.load(urllib.request.urlopen(v["url"]))
s = info["downloads"]["server"]
data = urllib.request.urlopen(s["url"]).read()
assert hashlib.sha1(data).hexdigest() == s["sha1"], "SHA1 no coincide"
open(d + "/server.jar.new", "wb").write(data)
print("Descargado", ver, "Java requerido:", info.get("javaVersion", {}).get("majorVersion"))
PY
mv "$DIR/server.jar.new" "$DIR/server.jar"
echo "$VER" > "$DIR/VERSION"
chown -R minecraft:minecraft "$DIR"
EOF
chmod +x "$MC_DIR/bin/mc-install-version.sh"
"$MC_DIR/bin/mc-install-version.sh" "$MC_VERSION"

# ---------- Configuración del servidor ----------
RCON_PASS=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
echo "eula=true" > "$MC_DIR/server/eula.txt"
cat > "$MC_DIR/server/server.properties" <<EOF
motd=§aServidor de los panas §7- 26.4
max-players=8
difficulty=normal
gamemode=survival
online-mode=true
white-list=true
enforce-whitelist=true
view-distance=12
simulation-distance=10
spawn-protection=0
enable-rcon=true
rcon.port=25575
rcon.password=$RCON_PASS
server-port=25565
sync-chunk-writes=false
EOF
echo "[]" > "$MC_DIR/server/whitelist.json"
echo "[]" > "$MC_DIR/server/ops.json"
chown -R minecraft:minecraft "$MC_DIR"

# ---------- Cliente RCON mínimo (para mandar comandos al server) ----------
cat > "$MC_DIR/bin/mc" <<'EOF'
#!/usr/bin/env python3
# Uso: sudo /opt/minecraft/bin/mc "whitelist add NombreJugador"
import socket, struct, sys, re
props = dict(l.strip().split("=", 1) for l in open("/opt/minecraft/server/server.properties") if "=" in l and not l.startswith("#"))
def pkt(i, t, body):
    p = struct.pack("<ii", i, t) + body.encode() + b"\x00\x00"
    return struct.pack("<i", len(p)) + p
def recv(s):
    n = struct.unpack("<i", s.recv(4))[0]
    data = b""
    while len(data) < n:
        data += s.recv(n - len(data))
    i, t = struct.unpack("<ii", data[:8])
    return i, data[8:-2].decode(errors="replace")
s = socket.create_connection(("127.0.0.1", int(props.get("rcon.port", 25575))), timeout=30)
s.sendall(pkt(1, 3, props["rcon.password"]))
if recv(s)[0] == -1:
    sys.exit("RCON: contraseña incorrecta")
s.sendall(pkt(2, 2, " ".join(sys.argv[1:]) or "list"))
print(re.sub(r"§.", "", recv(s)[1]))
EOF
chown root:minecraft "$MC_DIR/bin/mc"; chmod 750 "$MC_DIR/bin/mc"

# ---------- Servicio systemd (arranca solo y se reinicia si se cae) ----------
cat > /etc/systemd/system/minecraft.service <<EOF
[Unit]
Description=Servidor de Minecraft
After=network-online.target
Wants=network-online.target

[Service]
User=minecraft
WorkingDirectory=$MC_DIR/server
ExecStart=/usr/bin/java -Xms$HEAP -Xmx$HEAP -XX:+AlwaysPreTouch -XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200 -jar server.jar nogui
ExecStop=$MC_DIR/bin/mc stop
TimeoutStopSec=90
Restart=always
RestartSec=15
SuccessExitStatus=0 1 143

[Install]
WantedBy=multi-user.target
EOF

# ---------- Copias de seguridad cada 6 h (se guardan las últimas 28 = 1 semana) ----------
cat > "$MC_DIR/bin/mc-backup.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
D=/opt/minecraft
KEEP=28
TS=$(date +%Y-%m-%d_%H-%M)
OUT="$D/backups/mundo_$TS.tar.zst"
"$D/bin/mc" "save-off" >/dev/null 2>&1
"$D/bin/mc" "save-all flush" >/dev/null 2>&1
sleep 5
tar -C "$D/server" --ignore-failed-read --zstd -cf "$OUT.tmp" world server.properties whitelist.json ops.json banned-players.json banned-ips.json VERSION 2>/dev/null
RC=$?
"$D/bin/mc" "save-on" >/dev/null 2>&1
if [ $RC -le 1 ] && [ -s "$OUT.tmp" ]; then
  mv "$OUT.tmp" "$OUT"; chmod 644 "$OUT"; echo "Backup OK: $OUT"
else
  rm -f "$OUT.tmp"; echo "Backup FALLIDO" >&2; exit 1
fi
ls -1t "$D"/backups/mundo_*.tar.zst | tail -n +$((KEEP+1)) | xargs -r rm -f
EOF
chmod 755 "$MC_DIR/bin/mc-backup.sh"

cat > /etc/systemd/system/minecraft-backup.service <<EOF
[Unit]
Description=Backup del mundo de Minecraft
[Service]
Type=oneshot
ExecStart=$MC_DIR/bin/mc-backup.sh
EOF
cat > /etc/systemd/system/minecraft-backup.timer <<EOF
[Unit]
Description=Backup del mundo cada 6 horas
[Timer]
OnCalendar=00/6:00
Persistent=true
[Install]
WantedBy=timers.target
EOF

# ---------- Firewall interno de Ubuntu (Oracle bloquea todo menos SSH por defecto) ----------
iptables -C INPUT -p tcp --dport 25565 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp -m state --state NEW --dport 25565 -j ACCEPT
netfilter-persistent save

systemctl daemon-reload
systemctl enable --now minecraft.service minecraft-backup.timer

# ---------- Jugadores en la lista blanca (aTekno además es admin) ----------
for i in $(seq 1 60); do "$MC_DIR/bin/mc" list >/dev/null 2>&1 && break; sleep 10; done
for p in aTekno AquaPaxYZ PauEF; do "$MC_DIR/bin/mc" "whitelist add $p"; done
"$MC_DIR/bin/mc" "op aTekno"
echo "=== INSTALACIÓN TERMINADA ==="

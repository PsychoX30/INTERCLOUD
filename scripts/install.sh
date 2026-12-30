#!/usr/bin/env bash
#
# Intercloud Portal — one-command installer for Ubuntu 24.04 LTS.
#
# Usage (from a fresh Ubuntu 24.04 server, as root or sudo user):
#
#     wget -O install.sh https://raw.githubusercontent.com/PsychoX30/INTERCLOUD/main/scripts/install.sh
#     sudo bash install.sh
#
# Options via environment variables (all optional):
#   REPO_URL     Git URL of the portal repo   (default: https://github.com/PsychoX30/INTERCLOUD.git)
#   REPO_BRANCH  Branch to check out          (default: main)
#   APP_DIR      Where to install             (default: /opt/intercloud-portal)
#   PORTAL_DOMAIN         Public FQDN         (default: intercloud-digital.com)
#   LETSENCRYPT_EMAIL     Email for certbot   (default: support@intercloud-digital.com)
#   ADMIN_EMAIL           Seed admin email    (default: support@intercloud-digital.com)
#   ADMIN_PASSWORD        Seed admin pw       (default: auto-generated random —
#                         printed ONCE in the final summary; first login forces
#                         a password change)
#   EMERGENT_LLM_KEY      Optional: paste to enable AI features
#
# SECURITY: This installer NEVER sets SEED_DEV. The backend treats SEED_DEV as
# the dev/preview switch — when unset (i.e. every production install) it will
# NOT use any well-known default admin password and will NOT write a plaintext
# credentials file to disk. Do not set SEED_DEV on a production server.
#
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/PsychoX30/INTERCLOUD.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
APP_DIR="${APP_DIR:-/opt/intercloud-portal}"
PORTAL_DOMAIN="${PORTAL_DOMAIN:-intercloud-digital.com}"
LETSENCRYPT_EMAIL="${LETSENCRYPT_EMAIL:-support@intercloud-digital.com}"  # if set + PORTAL_DOMAIN, we run certbot
ENABLE_MONGO_AUTH="${ENABLE_MONGO_AUTH:-yes}"      # yes/no
MONGO_APP_USER="${MONGO_APP_USER:-intercloud_app}"
MONGO_APP_PASSWORD="${MONGO_APP_PASSWORD:-}"       # auto-generated if blank
ADMIN_EMAIL="${ADMIN_EMAIL:-support@intercloud-digital.com}"
# Security: never bake a fixed default admin password. If the operator did not
# explicitly provide ADMIN_PASSWORD, generate a strong random one, print it
# ONCE in the final summary, and flag the seeded admin so the portal forces a
# password change on first login.
if [[ -n "${ADMIN_PASSWORD:-}" ]]; then
  ADMIN_MUST_CHANGE_PASSWORD="false"
else
  ADMIN_PASSWORD="$(openssl rand -base64 18 | tr -d '=+/')"
  ADMIN_MUST_CHANGE_PASSWORD="true"
fi
EMERGENT_LLM_KEY="${EMERGENT_LLM_KEY:-}"

BOLD=$(tput bold 2>/dev/null || echo "")
GREEN=$(tput setaf 2 2>/dev/null || echo "")
YELLOW=$(tput setaf 3 2>/dev/null || echo "")
RED=$(tput setaf 1 2>/dev/null || echo "")
RESET=$(tput sgr0 2>/dev/null || echo "")

log()  { echo -e "${BOLD}${GREEN}==>${RESET} $*"; }
warn() { echo -e "${BOLD}${YELLOW}!!${RESET} $*" >&2; }
die()  { echo -e "${BOLD}${RED}xx${RESET} $*" >&2; exit 1; }

# ------------------------------------------------------------------
# 0. Preflight
# ------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run as root or with sudo. Try: sudo bash install.sh"

. /etc/os-release || die "Cannot read /etc/os-release"
[[ "$VERSION_ID" == "24.04" ]] || warn "This script targets Ubuntu 24.04 LTS. You are on $PRETTY_NAME — continuing but expect issues."

if [[ -z "$REPO_URL" ]]; then
  read -r -p "Git repository URL for the portal [https://github.com/PsychoX30/INTERCLOUD.git]: " REPO_URL
  REPO_URL="${REPO_URL:-https://github.com/PsychoX30/INTERCLOUD.git}"
fi
[[ -n "$REPO_URL" ]] || die "REPO_URL is required."

export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------
# 1. OS packages
# ------------------------------------------------------------------
log "Updating apt index"
apt-get update -y

log "Installing OS dependencies"
apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg lsb-release \
  git build-essential pkg-config \
  python3.12 python3.12-venv python3-pip \
  libpango-1.0-0 libpangocairo-1.0-0 libcairo2 libgdk-pixbuf-2.0-0 \
  libffi-dev shared-mime-info fonts-dejavu-core fonts-liberation \
  nginx supervisor \
  traceroute dnsutils whois iproute2 \
  ufw fail2ban \
  certbot python3-certbot-nginx \
  jq

# ------------------------------------------------------------------
# 1b. Preflight: MongoDB 5.0+ requires AVX CPU instructions. If we're
#     inside a Proxmox/KVM VM whose CPU type is 'kvm64', 'qemu64', or
#     'x86-64-v2-AES' the AVX flag is hidden from the guest even when
#     the physical host CPU has it. Fail EARLY with actionable steps
#     rather than let mongod SIGILL-crash later.
# ------------------------------------------------------------------
if ! grep -q -w avx /proc/cpuinfo; then
  echo
  warn "This CPU does NOT expose AVX — MongoDB 5.0+ will SIGILL on startup."
  cat <<EOF

  Detected CPU: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //')

  If this is a Proxmox / KVM guest, the fix is on the HYPERVISOR host:

      # 1) On the Proxmox host, verify the physical CPU has AVX:
      grep -o -w avx /proc/cpuinfo | head -1

      # 2) Shut down this VM, then set CPU type to 'host' (or x86-64-v3+):
      qm shutdown <VMID>
      qm set <VMID> --cpu host

      # 3) Start the VM back up:
      qm start <VMID>

      # 4) Inside the VM, confirm AVX is now visible:
      grep -o -w avx /proc/cpuinfo | head -1

  Alternatives if the physical CPU has NO AVX at all:
    - Set MONGO_SERIES=4.4 env var and re-run this installer
      (MongoDB 4.4 is EOL but still works on non-AVX hardware).
    - Or migrate the DB backend to FerretDB / PostgreSQL — ask the
      maintainer for the alternate installer branch.

EOF
  # Allow explicit opt-in to legacy Mongo 4.4 for non-AVX hosts.
  if [[ "${MONGO_SERIES:-}" == "4.4" ]]; then
    warn "Continuing with MongoDB 4.4 as requested (MONGO_SERIES=4.4)."
  else
    die "Aborting: enable AVX on this VM (steps above) OR re-run with MONGO_SERIES=4.4."
  fi
fi

# ------------------------------------------------------------------
# 2. MongoDB (official APT repo). On Ubuntu 24.04 Noble we install
#    MongoDB 8.0 (first release with official Noble support). On older
#    Ubuntu we fall back to 7.0 from the jammy repo.
# ------------------------------------------------------------------
if ! command -v mongod >/dev/null 2>&1; then
  # MONGO_SERIES may already be set from the AVX-preflight fallback path.
  if [[ -z "${MONGO_SERIES:-}" ]]; then
    case "${VERSION_CODENAME:-}" in
      noble)  MONGO_SERIES="8.0"; MONGO_REPO_CODENAME="noble" ;;
      jammy)  MONGO_SERIES="7.0"; MONGO_REPO_CODENAME="jammy" ;;
      *)      MONGO_SERIES="7.0"; MONGO_REPO_CODENAME="jammy" ;;
    esac
  else
    # Legacy 4.4 fallback only works with the jammy/focal repo.
    MONGO_REPO_CODENAME="jammy"
  fi
  log "Installing MongoDB ${MONGO_SERIES} (repo codename: ${MONGO_REPO_CODENAME})"
  curl -fsSL "https://pgp.mongodb.com/server-${MONGO_SERIES}.asc" | \
    gpg -o "/usr/share/keyrings/mongodb-server-${MONGO_SERIES}.gpg" --dearmor --yes
  echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-${MONGO_SERIES}.gpg ] https://repo.mongodb.org/apt/ubuntu ${MONGO_REPO_CODENAME}/mongodb-org/${MONGO_SERIES} multiverse" \
    > "/etc/apt/sources.list.d/mongodb-org-${MONGO_SERIES}.list"
  apt-get update -y
  apt-get install -y mongodb-org mongodb-database-tools
  # Ensure the mongodb data dir has correct ownership before first start;
  # a leftover chown from a previous failed install is the #1 cause of
  # "mongod refuses to start" on fresh Ubuntu 24.04 hosts.
  install -d -o mongodb -g mongodb -m 0755 /var/lib/mongodb /var/log/mongodb
  systemctl daemon-reload
  systemctl enable --now mongod
else
  log "MongoDB already present — skipping install"
fi

# Known-good minimal mongod config. Single source of truth — reused by the
# self-heal below AND the auth-recovery path further down.
write_default_mongod_conf() {
  cat > /etc/mongod.conf <<'MCFG'
storage:
  dbPath: /var/lib/mongodb
systemLog:
  destination: file
  path: /var/log/mongodb/mongod.log
  logAppend: true
net:
  port: 27017
  bindIp: 127.0.0.1
processManagement:
  timeZoneInfo: /usr/share/zoneinfo
MCFG
}

# Self-heal: /etc/mongod.conf can vanish after a partial 'apt purge
# mongodb-org' or manual cleanup while the package stays installed. mongod
# then dies instantly with "Error opening config file '/etc/mongod.conf':
# No such file or directory" (systemd status=2/INVALIDARGUMENT). Recreate a
# known-good config and keep auth ON when it was configured before
# (detected via /etc/intercloud/mongo.env).
if [[ ! -f /etc/mongod.conf ]]; then
  warn "/etc/mongod.conf is missing — recreating a known-good default config"
  write_default_mongod_conf
  if [[ -f /etc/intercloud/mongo.env ]]; then
    printf "\nsecurity:\n  authorization: enabled\n" >> /etc/mongod.conf
    log "Previous MongoDB auth detected — 'authorization: enabled' restored in the new config"
  fi
fi

# Data/log dirs + ownership must exist regardless of the install path — a
# purge can remove them while leaving the binary in place.
install -d -o mongodb -g mongodb -m 0755 /var/lib/mongodb /var/log/mongodb
if ! systemctl is-active --quiet mongod; then
  systemctl daemon-reload
  systemctl enable mongod >/dev/null 2>&1 || true
  systemctl restart mongod || true
fi

# Wait for mongod to accept connections. If it never comes up we surface
# the systemd status + tail of the journal so the operator sees WHY it
# failed instead of the confusing downstream ECONNREFUSED.
wait_for_mongod() {
  local timeout="${1:-60}"
  for _ in $(seq 1 "$timeout"); do
    if mongosh --quiet --host 127.0.0.1 --port 27017 --eval 'db.runCommand({ping:1}).ok' 2>/dev/null | grep -q 1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

dump_mongod_diagnostics() {
  echo "--- systemctl status mongod ---"
  systemctl status mongod --no-pager -l | sed -n '1,25p' || true
  echo "--- journalctl -u mongod -n 40 ---"
  journalctl -u mongod -n 40 --no-pager || true
  echo "--- /var/log/mongodb/mongod.log (last 40 lines) ---"
  tail -n 40 /var/log/mongodb/mongod.log 2>/dev/null || echo "(no log file)"
  echo "--- /etc/mongod.conf ---"
  sed -n '1,60p' /etc/mongod.conf 2>/dev/null || true
}

log "Waiting for mongod to accept connections on 127.0.0.1:27017"
if ! wait_for_mongod 60; then
  if ! systemctl is-active --quiet mongod; then
    warn "mongod is not active — trying 'systemctl start mongod'"
    systemctl start mongod || true
    wait_for_mongod 30 || true
  fi
fi
if ! wait_for_mongod 5; then
  echo
  warn "MongoDB did not come up within 60 seconds. Details:"
  dump_mongod_diagnostics
  die "mongod is not running — cannot continue. Fix the errors above and re-run this installer."
fi

# ------------------------------------------------------------------
# 2b. MongoDB auth — create an app-scoped user and enable auth. Idempotent.
# ------------------------------------------------------------------
# Credentials file lives here — create the dir FIRST so downstream `install`
# calls don't blow up with "no such directory".
mkdir -p /etc/intercloud
chmod 0755 /etc/intercloud

if [[ "$ENABLE_MONGO_AUTH" == "yes" ]]; then
  if [[ -z "$MONGO_APP_PASSWORD" ]]; then
    MONGO_APP_PASSWORD="$(openssl rand -base64 32 | tr -d '=+/')"
  fi

  # Detect whether auth is already configured. If /etc/mongod.conf has
  # `authorization: enabled` we're done setting up; just trust the existing
  # user record (we can't read the password anyway).
  if ! grep -qE '^\s*authorization:\s*enabled' /etc/mongod.conf; then
    log "Bootstrapping MongoDB user '${MONGO_APP_USER}' + enabling auth"
    # Create user while auth is still disabled so we don't need a bootstrap admin.
    # dropUser first = idempotent (user may already exist from a prior run whose
    # config file was later lost/rewritten without the security block).
    mongosh --quiet <<MONGO
use admin
try { db.dropUser("${MONGO_APP_USER}") } catch(e) { /* belum ada - aman */ }
db.createUser({
  user: "${MONGO_APP_USER}",
  pwd:  "${MONGO_APP_PASSWORD}",
  roles: [
    { role: "readWrite", db: "intercloud_portal" },
    { role: "dbAdmin",   db: "intercloud_portal" },
    { role: "backup",    db: "admin" },
    { role: "restore",   db: "admin" }
  ]
})
MONGO
    # Flip auth on and restart. Keep bind to loopback only.
    sed -i 's/^\s*bindIp:.*/  bindIp: 127.0.0.1/' /etc/mongod.conf
    if grep -qE '^\s*#?\s*security:' /etc/mongod.conf; then
      sed -i 's/^\s*#\?\s*security:.*/security:\n  authorization: enabled/' /etc/mongod.conf
    else
      printf "\nsecurity:\n  authorization: enabled\n" >> /etc/mongod.conf
    fi
    systemctl restart mongod
    sleep 3
    # Save credentials for update.sh + future re-runs of this installer.
    install -o root -g root -m 600 /dev/stdin /etc/intercloud/mongo.env <<EOF
MONGO_APP_USER=${MONGO_APP_USER}
MONGO_APP_PASSWORD=${MONGO_APP_PASSWORD}
EOF
  else
    log "MongoDB auth already enabled — preserving existing credentials"
    # If we have the file from a previous run, load it so the .env below picks up matching credentials.
    if [[ -f /etc/intercloud/mongo.env ]]; then
      # shellcheck disable=SC1091
      . /etc/intercloud/mongo.env
    else
      # Auth is enabled but we never persisted the password (usually because
      # a prior installer run crashed BEFORE writing this file). Recover by
      # rewriting /etc/mongod.conf from scratch (auth off), resetting the
      # user, and re-enabling auth.
      warn "MongoDB auth is on but /etc/intercloud/mongo.env is missing — auto-recovering by resetting the app user"
      MONGO_APP_PASSWORD="$(openssl rand -base64 32 | tr -d '=+/')"

      # Rewrite mongod.conf with a known-good minimal config (auth OFF).
      # A previous run may have left the file mangled by stacked seds.
      log "Rewriting /etc/mongod.conf (auth temporarily OFF for recovery)"
      cp -a /etc/mongod.conf "/etc/mongod.conf.bak.$(date +%s)" 2>/dev/null || true
      write_default_mongod_conf
      systemctl restart mongod
      if ! wait_for_mongod 45; then
        warn "mongod failed to start after config rewrite. Diagnostics:"
        dump_mongod_diagnostics
        die "Recovery failed — mongod won't start. Simplest fix: purge & reinstall MongoDB (see docs)."
      fi

      log "Resetting MongoDB app user '${MONGO_APP_USER}'"
      mongosh --quiet <<MONGO
use admin
try { db.dropUser("${MONGO_APP_USER}") } catch(e) { print("dropUser: " + e.message) }
db.createUser({
  user: "${MONGO_APP_USER}",
  pwd:  "${MONGO_APP_PASSWORD}",
  roles: [
    { role: "readWrite", db: "intercloud_portal" },
    { role: "dbAdmin",   db: "intercloud_portal" },
    { role: "backup",    db: "admin" },
    { role: "restore",   db: "admin" }
  ]
})
MONGO

      # Re-enable auth by appending the security block (config was rewritten fresh above).
      printf "\nsecurity:\n  authorization: enabled\n" >> /etc/mongod.conf
      systemctl restart mongod
      if ! wait_for_mongod 45; then
        warn "mongod failed to start after re-enabling auth. Diagnostics:"
        dump_mongod_diagnostics
        die "Recovery failed at auth re-enable step. Purge & reinstall MongoDB."
      fi

      install -o root -g root -m 600 /dev/stdin /etc/intercloud/mongo.env <<EOF
MONGO_APP_USER=${MONGO_APP_USER}
MONGO_APP_PASSWORD=${MONGO_APP_PASSWORD}
EOF
      log "MongoDB app user password reset — new credentials saved to /etc/intercloud/mongo.env"
    fi
  fi
  MONGO_URL_VALUE="mongodb://${MONGO_APP_USER}:${MONGO_APP_PASSWORD}@127.0.0.1:27017/intercloud_portal?authSource=admin"
else
  log "Skipping MongoDB auth setup (ENABLE_MONGO_AUTH=$ENABLE_MONGO_AUTH)"
  MONGO_URL_VALUE="mongodb://127.0.0.1:27017"
fi

# ------------------------------------------------------------------
# 3. Node.js 20 LTS + Yarn (classic)
# ------------------------------------------------------------------
# Best practice: PURGE every trace of old NodeSource configs first (any file
# format, BOTH keyring locations, legacy apt-key entries), then let the
# OFFICIAL NodeSource setup script write the single canonical repo definition.
# This kills both failure modes seen in the field:
#   - "Conflicting values set for option Signed-By ..." (two repo files
#     pointing at different keyrings: /etc/apt/keyrings vs /usr/share/keyrings)
#   - "NO_PUBKEY 2F59B5F99B1BE0B4" (stale or missing keyring)
log "Purging any stale NodeSource apt configuration"
# `|| true`: no file matches on a fresh box, grep exits 1, and `xargs -r` then
# exits 0 — the pipeline takes grep's failure and `set -e` kills the installer.
( grep -RilsE "deb\.nodesource\.com" /etc/apt/sources.list.d/ 2>/dev/null || true ) | xargs -r rm -f
rm -f /etc/apt/sources.list.d/nodesource.list \
      /etc/apt/sources.list.d/nodesource.sources \
      /etc/apt/sources.list.d/nodejs.list
sed -i '/deb\.nodesource\.com/d' /etc/apt/sources.list 2>/dev/null || true
rm -f /usr/share/keyrings/nodesource.gpg \
      /usr/share/keyrings/nodesource-repo.gpg \
      /etc/apt/keyrings/nodesource.gpg \
      /etc/apt/keyrings/nodesource-repo.gpg.key \
      /etc/apt/trusted.gpg.d/nodesource.gpg \
      /etc/apt/trusted.gpg.d/nodesource.asc
if command -v apt-key >/dev/null 2>&1; then
  # Legacy apt-key entries from very old installs (pre signed-by era)
  apt-key del 1655A0AB68576280 >/dev/null 2>&1 || true
  apt-key del 2F59B5F99B1BE0B4 >/dev/null 2>&1 || true
fi

log "Adding NodeSource repo via official setup script (Node.js 20 LTS)"
curl -fsSL https://deb.nodesource.com/setup_20.x | bash - \
  || die "NodeSource setup script failed. Check network access to deb.nodesource.com then re-run this installer."

# Sanity: exactly ONE repo definition must exist after the setup script ran.
NS_COUNT=$( (grep -RlsE "deb\.nodesource\.com" /etc/apt/sources.list.d/ 2>/dev/null || true) | wc -l)
[[ "$NS_COUNT" -eq 1 ]] || die "Expected exactly 1 NodeSource repo file, found $NS_COUNT. Inspect /etc/apt/sources.list.d/ then re-run."
apt-get update -y
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | cut -c2-3)" -lt 20 ]]; then
  log "Installing Node.js 20"
  apt-get install -y nodejs
fi
if ! command -v yarn >/dev/null 2>&1; then
  log "Installing Yarn"
  npm install -g yarn
fi

# ------------------------------------------------------------------
# 4. App user + clone
# ------------------------------------------------------------------
if ! id -u intercloud >/dev/null 2>&1; then
  log "Creating system user 'intercloud'"
  useradd --system --home-dir "$APP_DIR" --shell /bin/bash intercloud
fi

# Ensure APP_DIR's PARENT exists and APP_DIR itself is owned by 'intercloud'
# BEFORE we clone. /opt is root:root by default so a `su - intercloud -c git
# clone` would otherwise fail with 'could not create work tree dir'.
install -d -m 0755 "$(dirname "$APP_DIR")"

if [[ -d "$APP_DIR/.git" ]]; then
  log "Existing repo at $APP_DIR — resetting to origin/$REPO_BRANCH"
  chown -R intercloud:intercloud "$APP_DIR"

  # --- State a re-run must never destroy ---------------------------------
  # `git clean -fdx` deletes IGNORED files *by design* — that is exactly what
  # -x means — so .gitignore cannot protect anything listed there. Every path
  # below has to be named explicitly, or this installer silently wipes it.
  #
  # The list used to cover only .env / node_modules / build / .venv. That was
  # enough to lose:
  #   backend/uploads/  client documents + article media. Gitignored, written
  #                     at runtime, NO other copy exists. Verified on prod
  #                     2026-11-18: 9 files, 3.0 MB, tracked by media_assets.
  #   .ssh              symlink to the GitHub deploy key at
  #                     /var/lib/intercloud/.ssh. Losing it makes every later
  #                     `git fetch` fail with "Permission denied (publickey)",
  #                     which reads like an ssh outage rather than a wipe.
  #                     update.sh already guards this defensively; install.sh
  #                     did not.
  APP_DIR_KEEP=(
    backend/uploads
    backend/.env
    frontend/.env
    backend/.venv
    frontend/node_modules
    frontend/build
    .ssh
  )
  keep_args=()
  for _keep in "${APP_DIR_KEEP[@]}"; do
    keep_args+=(-e "$_keep")
  done

  # Count what is about to be protected, so a regression is loud, not silent.
  uploads_before=$(find "$APP_DIR/backend/uploads" -type f 2>/dev/null | wc -l)
  deploy_key_before=0
  [[ -f "$APP_DIR/.ssh/config" ]] && deploy_key_before=1

  # Force clean state: any local edits (config tweaks, sed patches from an
  # earlier failed run) are discarded so 'git pull' can always fast-forward.
  # If operators want to preserve local edits they should use a separate branch.
  sudo -u intercloud -H bash -c "cd '$APP_DIR' && \
      git fetch --all --prune && \
      git checkout '$REPO_BRANCH' && \
      git reset --hard 'origin/$REPO_BRANCH' && \
      git clean -fdx ${keep_args[*]}"

  # --- Post-clean assertion ----------------------------------------------
  # A wrong pattern (or a future edit that drops an entry) must abort here,
  # not three steps later when a media file 404s or a fetch cannot authenticate.
  uploads_after=$(find "$APP_DIR/backend/uploads" -type f 2>/dev/null | wc -l)
  if [[ "$uploads_after" -lt "$uploads_before" ]]; then
    die "Uploaded files were deleted by 'git clean' ($uploads_before -> $uploads_after). Refusing to continue. Restore from /var/backups/intercloud before re-running."
  fi
  if [[ "$deploy_key_before" == "1" && ! -f "$APP_DIR/.ssh/config" ]]; then
    ln -sfn /var/lib/intercloud/.ssh "$APP_DIR/.ssh" 2>/dev/null || true
    [[ -f "$APP_DIR/.ssh/config" ]] \
      || die "Deploy key symlink at $APP_DIR/.ssh was lost and could not be restored. Recreate it before re-running."
    log "Deploy key symlink re-created (-> /var/lib/intercloud/.ssh)"
  fi
  log "Preserved: ${uploads_after} uploaded file(s), deploy key, .env files"
else
  log "Cloning $REPO_URL → $APP_DIR"
  rm -rf "$APP_DIR"
  install -d -o intercloud -g intercloud -m 0755 "$APP_DIR"
  # Clone into a *sub*-path so git doesn't refuse a non-empty target dir.
  sudo -u intercloud -H bash -c "git clone --branch '$REPO_BRANCH' '$REPO_URL' '$APP_DIR/.checkout' && \
      shopt -s dotglob && mv '$APP_DIR/.checkout'/* '$APP_DIR/' && rmdir '$APP_DIR/.checkout'"
fi
# Sanity check — if the checkout somehow ended up empty, abort loudly.
if [[ ! -f "$APP_DIR/backend/requirements.txt" ]]; then
  die "Clone appears empty (no $APP_DIR/backend/requirements.txt). Check the REPO_URL / REPO_BRANCH and re-run."
fi

# ------------------------------------------------------------------
# 5. Backend — venv + deps + .env
# ------------------------------------------------------------------
log "Setting up Python venv + backend deps"
sudo -u intercloud -H bash -c "
  set -e
  cd '$APP_DIR/backend'
  python3.12 -m venv .venv
  . .venv/bin/activate
  pip install --upgrade pip wheel
  # Strip Emergent-internal dev packages: they only exist on the dev sandbox's
  # private index and are NOT used by the application code. Leaving them in
  # causes 'ResolutionImpossible' on a clean server.
  grep -vE '^(emergentintegrations|litellm)\b|customer-assets\.emergentagent\.com' requirements.txt > /tmp/requirements.prod.txt
  pip install -r /tmp/requirements.prod.txt
  rm -f /tmp/requirements.prod.txt
"

BACKEND_ENV="$APP_DIR/backend/.env"
if [[ ! -f "$BACKEND_ENV" ]]; then
  log "Writing $BACKEND_ENV (defaults; edit any time)"
  # Origins: allow the portal domain + localhost variants + any raw IP
  if [[ -n "$PORTAL_DOMAIN" ]]; then
    CORS="https://$PORTAL_DOMAIN,https://www.$PORTAL_DOMAIN,http://$PORTAL_DOMAIN,http://localhost:3000"
  else
    CORS="*"
  fi
  install -o intercloud -g intercloud -m 640 /dev/stdin "$BACKEND_ENV" <<EOF
MONGO_URL="${MONGO_URL_VALUE}"
DB_NAME="intercloud_portal"
JWT_SECRET="$(openssl rand -base64 48 | tr -d '=+/' | head -c 48)"
SETTINGS_ENC_KEY="$(openssl rand -base64 48 | tr -d '=+/' | head -c 48)"
CORS_ORIGINS="$CORS"
EMERGENT_LLM_KEY="${EMERGENT_LLM_KEY}"
ADMIN_EMAIL="${ADMIN_EMAIL}"
ADMIN_PASSWORD="${ADMIN_PASSWORD}"
ADMIN_MUST_CHANGE_PASSWORD="${ADMIN_MUST_CHANGE_PASSWORD}"
EOF
else
  log "Backend .env exists — preserving as-is"
fi

# ------------------------------------------------------------------
# 6. Frontend — deps + production build
# ------------------------------------------------------------------
log "Installing frontend deps and building production bundle"

# Compute the URL the browser will use to reach this portal. React inlines
# REACT_APP_* env vars at BUILD time, so this MUST match the final URL the
# user visits — otherwise the SPA will call the wrong host and every request
# fails as "Network Error" in the browser.
if [[ -n "$PORTAL_DOMAIN" ]]; then
  # If we're going to enable HTTPS, the browser will hit https://. Otherwise
  # nginx will still serve on port 80 → http://.
  if [[ -n "$LETSENCRYPT_EMAIL" ]]; then
    BACKEND_ORIGIN="https://$PORTAL_DOMAIN"
  else
    BACKEND_ORIGIN="http://$PORTAL_DOMAIN"
  fi
else
  BACKEND_ORIGIN="http://$(hostname -I | awk '{print $1}')"
fi

FRONTEND_ENV="$APP_DIR/frontend/.env"
# ALWAYS overwrite — the repo may contain a leftover dev-preview URL from
# the source environment; we don't want that baked into the production build.
install -o intercloud -g intercloud -m 640 /dev/stdin "$FRONTEND_ENV" <<EOF
REACT_APP_BACKEND_URL=$BACKEND_ORIGIN
WDS_SOCKET_PORT=443
PUBLIC_URL=/
ENABLE_HEALTH_CHECK=false
REACT_APP_TURNSTILE_SITE_KEY=
REACT_APP_TURNSTILE_ENABLED=false
EOF
log "Frontend will call backend at $BACKEND_ORIGIN"

# The backend also needs its own public origin (payment-gateway callback URLs,
# links inside notification emails). Idempotent upsert into backend/.env so
# both fresh installs and re-runs stay correct.
if grep -q '^REACT_APP_BACKEND_URL=' "$BACKEND_ENV" 2>/dev/null; then
  sed -i "s|^REACT_APP_BACKEND_URL=.*|REACT_APP_BACKEND_URL=\"$BACKEND_ORIGIN\"|" "$BACKEND_ENV"
else
  echo "REACT_APP_BACKEND_URL=\"$BACKEND_ORIGIN\"" >> "$BACKEND_ENV"
fi

# At-rest encryption key for integration secrets. Idempotent: only added when
# missing (older installs decrypt via JWT_SECRET-derived fallback until set).
if ! grep -q '^SETTINGS_ENC_KEY=' "$BACKEND_ENV" 2>/dev/null; then
  echo "SETTINGS_ENC_KEY=\"$(openssl rand -base64 48 | tr -d '=+/' | head -c 48)\"" >> "$BACKEND_ENV"
fi

sudo -u intercloud -H bash -c "
  set -e
  cd '$APP_DIR/frontend'
  # package-lock.json v3 (npm) is the lockfile; repo has no yarn.lock, so
  # yarn resolves loose ranges and lands on packages requiring Node >= 22
  # (e.g. @testing-library/jest-dom 6.10.0) that fail the engine check on
  # Node 20. npm ci follows the committed lockfile exactly.
  npm ci --legacy-peer-deps --no-audit --no-fund
  # Cap Node heap for low-RAM VPS builds. React build otherwise OOMs at ~1.5GB.
  NODE_OPTIONS='--max-old-space-size=2048' npx --no-install craco build
"

# ------------------------------------------------------------------
# 7. nginx — reverse proxy / static + /api
# ------------------------------------------------------------------
# worker_connections: the packaged default (768) caps concurrent connections per
# worker. Telemetry fan-in plus the Jitsi/WebSocket paths outgrew it on the live
# box, so raise it here instead of leaving each host to discover this by hand.
# worker_rlimit_nofile must move with it or the workers hit EMFILE instead.
log "Raising nginx worker limits"
if grep -qE '^\s*worker_connections\s' /etc/nginx/nginx.conf; then
    sed -i -E 's/^\s*worker_connections\s+[0-9]+;/\tworker_connections 4096;/' /etc/nginx/nginx.conf
else
    sed -i -E '0,/^events\s*\{/s//events {\n\tworker_connections 4096;/' /etc/nginx/nginx.conf
fi
if ! grep -qE '^\s*worker_rlimit_nofile' /etc/nginx/nginx.conf; then
    sed -i -E '0,/^worker_processes/s//worker_rlimit_nofile 131072;\nworker_processes/' /etc/nginx/nginx.conf
fi

log "Writing /etc/nginx/sites-available/intercloud"
# Include www.<domain> in server_name so both variants resolve here.
NGINX_SERVER_NAME="${PORTAL_DOMAIN:-_}"
if [[ -n "$PORTAL_DOMAIN" ]]; then
  NGINX_SERVER_NAME="$PORTAL_DOMAIN www.$PORTAL_DOMAIN"
fi

# Global http-level hardening: hide nginx version so attackers can't
# fingerprint the exact release + map it to known CVEs. Uses conf.d so we
# Leave the vendor-provided /etc/nginx/nginx.conf alone EXCEPT for the two
# directives that can only live in its main/events context (worker_connections,
# worker_rlimit_nofile). Everything else goes into conf.d/00-hardening.conf.
install -o root -g root -m 0644 /dev/stdin /etc/nginx/conf.d/00-hardening.conf <<'HTTPCONF'
server_tokens off;

# TLS floor at http level so a host that has not run certbot yet is not
# left on whatever nginx's compiled-in default happens to allow. certbot's
# options-ssl-nginx.conf sets the same pair at server level, which overrides
# this one (duplicate values only log a warning).
ssl_protocols TLSv1.2 TLSv1.3;
HTTPCONF

cat > /etc/nginx/sites-available/intercloud <<NGINX
# ---- Reusable security header snippet ------------------------------
# Injected on every response (static SPA + proxied /api). UAT flagged
# the SPA HTML as missing headers because nginx serves index.html
# itself and backend middleware only fires on /api/*.
#
# CSP whitelist covers:
#   - Google reCAPTCHA v3 / Cloudflare Turnstile -> frame-src whitelist
#   - Emergent CDN + WhatsApp embeds + logos -> img-src https:
#
# NOTE: kept as a static string, NOT an nginx 'map' directive, because
# not every nginx build supports \$var interpolation inside add_header.

# Maps the client Upgrade header to the Connection header value so WebSocket
# upgrades (noVNC VM console) are proxied correctly while normal requests keep
# keep-alive. Placed in http context (sites-enabled is included there).
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

# ---- L7 rate limit zones ------------------------------------------------
# SlowAPI limits live in the app, but they only run after nginx has already
# accepted the request and FastAPI has parsed it. These zones drop the flood
# at the edge instead, so a burst never reaches Python.
#
# Sizes: 10m holds ~160k distinct client IPs per zone - far beyond what this
# box serves, so eviction under siege degrades to "some IPs share a bucket".
#
# Rates are deliberately loose. The two auth zones sit slightly ABOVE the app's
# own policy (AUTH_LOGIN_LIMIT 10/minute, AUTH_REGISTER_LIMIT 5/hour) so the app
# stays the authority and its JSON 429 body reaches the client. The edge only
# catches the pathological case the app would otherwise have to parse.
limit_req_zone \$binary_remote_addr zone=api_general:10m rate=30r/s;
limit_req_zone \$binary_remote_addr zone=api_auth:10m    rate=20r/m;
limit_req_zone \$binary_remote_addr zone=api_write:10m   rate=5r/s;
limit_conn_zone \$binary_remote_addr zone=api_conn:10m;

server {
    server_name ${NGINX_SERVER_NAME};

    # Default cap for everything. A single server-wide cap meant any
    # unauthenticated POST to any route could make nginx buffer hundreds of MB
    # before FastAPI even saw it. Large uploads are re-enabled per-location
    # below, only on the routes that need them.
    client_max_body_size 25M;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml text/xml application/xml;

    # ---- Security headers --------------------------------------------
    # nginx is the single source of truth for security headers on the public
    # path: it covers the SPA *and* the proxied /api responses. FastAPI's
    # SecurityHeadersMiddleware also emits the same set, so without this every
    # /api response carries each header TWICE with conflicting values --
    # X-Frame-Options arrives as both DENY (app) and SAMEORIGIN (nginx), and
    # browsers apply the strictest, so the app's DENY silently wins and breaks
    # the same-origin framing the CMS live-preview relies on.
    proxy_hide_header Content-Security-Policy;
    proxy_hide_header Strict-Transport-Security;
    proxy_hide_header X-Content-Type-Options;
    proxy_hide_header X-Frame-Options;
    proxy_hide_header Referrer-Policy;
    proxy_hide_header Permissions-Policy;
    proxy_hide_header Cross-Origin-Opener-Policy;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()" always;
    # CSP. Tightened where it is provably safe, kept where it is load-bearing:
    #   - dropped 'unsafe-inline' from script-src: the built index.html has no
    #     inline <script> (verified) and React ships hashed chunks only.
    #   - added script-src-attr 'none': the shell has no on*= attributes. This
    #     closes the classic <img onerror=...> injection primitive.
    #   - connect-src narrowed from 'https: wss:' (any host) to 'self' plus the
    #     one WebSocket origin the VM console uses.
    #   - 'unsafe-eval' KEPT on purpose: the lazily-loaded PDF viewer chunk
    #     feature-detects `new Function` for its font compiler. Removing it
    #     breaks client-side PDF preview for no measurable gain, since the
    #     attacker-controlled sink (inline script) is already closed above.
    #   - frame-ancestors stays 'self' (CMS live-preview renders the site in an
    #     iframe of itself); X-Frame-Options SAMEORIGIN matches it.
    add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-eval' https://www.google.com https://www.gstatic.com https://challenges.cloudflare.com; script-src-attr 'none'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' https://fonts.gstatic.com data:; img-src 'self' data: blob: https:; connect-src 'self' wss://intercloud-digital.com; frame-src 'self' https://www.google.com https://challenges.cloudflare.com; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'self';" always;
    add_header Cross-Origin-Opener-Policy "same-origin" always;
    # HSTS lives here, NOT in the certbot-generated block (certbot does not add
    # it; a live request carried no Strict-Transport-Security header at all).
    # Safe because this server block only listens on 443 - HSTS on a plain-HTTP
    # response is ignored by browsers. `preload` only takes effect once the
    # domain is submitted to the browser preload list.
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;

    # Slow-client protection. Defaults are generous (60s header/body), which
    # lets a handful of half-open clients hold worker connections open.
    client_body_timeout   30s;
    client_header_timeout 30s;
    send_timeout          60s;
    keepalive_timeout     30s;

    # nginx answers 503 by default when a zone is exceeded. 503 means "this
    # server cannot service the request at all", which trips uptime monitors and
    # misleads clients into retrying. 429 matches the app's own limiter.
    limit_req_status 429;
    limit_conn_status 429;

    # ACME HTTP-01 challenge — MUST be served over plain HTTP, no redirects.
    location /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        try_files \$uri =404;
    }

    # SPA static bundle
    root $APP_DIR/frontend/build;
    index index.html;

    # ---- Auth endpoints: the flood target (registration issues a JWT) ------
    # Matched before the generic /api/ block (longest prefix wins).
    location ~ ^/api/portal/auth/(login|register|forgot-password|reset-password|login/2fa)$ {
        limit_req zone=api_auth burst=10 nodelay;
        limit_conn api_conn 20;
        client_max_body_size 1M;
        proxy_pass http://127.0.0.1:8001;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        # overwrite, never append: the app trusts the last hop, and an appended
        # client-supplied value would win.
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 60s;
    }

    # ---- Upload routes: the only places that may send big bodies ----------
    location ~ ^/api/portal/admin/(backup/restore|media|documents/upload|crm/import|mikrotik/backups) {
        client_max_body_size 350M;
        limit_req zone=api_write burst=10 nodelay;
        client_body_timeout 300s;
        proxy_pass http://127.0.0.1:8001;
        proxy_http_version 1.1;
        proxy_request_buffering off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 600s;
    }

    # Backend API
    location /api/ {
        # Edge cap: well above what a page load needs (the SPA fires ~10-20
        # requests), low enough that the flood is cheap to reject.
        limit_req zone=api_general burst=60 nodelay;
        limit_conn api_conn 40;
        proxy_pass http://127.0.0.1:8001;
        proxy_http_version 1.1;
        proxy_request_buffering off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        # WebSocket upgrade — required for the noVNC VM console relay
        # (/api/portal/client/services/{id}/vm/console-ws). Without these
        # the browser Upgrade request is dropped and the console shows
        # "DISCONNECTED" immediately.
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 600s;
    }

    # SEO endpoints — must NOT hit the SPA fallback. UAT C1/C3 flagged
    # /sitemap.xml as returning HTML SPA instead of valid XML.
    location = /sitemap.xml {
        proxy_pass http://127.0.0.1:8001/api/portal/sitemap.xml;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location = /robots.txt {
        default_type text/plain;
        return 200 "User-agent: *\nAllow: /\nDisallow: /portal/admin\nDisallow: /api/portal/admin\n\nSitemap: \$scheme://\$host/sitemap.xml\n";
    }

    # Dynamic rendering for crawlers / link-preview bots (non-JS): serve
    # per-article meta from the backend instead of the generic SPA shell.
    location ~ ^/articles/[^/]+\$ {
        if (\$http_user_agent ~* "(Googlebot|bingbot|facebookexternalhit|Twitterbot|LinkedInBot|Slackbot|TelegramBot|WhatsApp|Discordbot|Applebot)") {
            rewrite ^/articles/(.*)\$ /api/portal/seo/render/articles/\$1 last;
        }
        try_files \$uri /index.html;
    }

    # SPA fallback — every unmatched path serves the React app.
    # The React <Route path="*"> component renders a real 404 UI.
    location / {
        try_files \$uri \$uri/ /index.html;
    }
}
NGINX

ln -sf /etc/nginx/sites-available/intercloud /etc/nginx/sites-enabled/intercloud
# Purge any stale certbot leftovers (`intercloud-le-ssl`, `default`, etc.) —
# they can still reference `ssl_certificate /etc/letsencrypt/live/<domain>/…`
# after a `--purge` that wiped /etc/letsencrypt, causing nginx to fail with
# `cannot load certificate` and the whole install to leave nginx inactive.
find /etc/nginx/sites-enabled -mindepth 1 -maxdepth 1 \
     ! -name 'intercloud' -exec rm -f {} +
# Same guard for anything certbot dropped into conf.d (rare but seen).
find /etc/nginx/conf.d -maxdepth 1 -name '*le-ssl*.conf' -exec rm -f {} + || true
# Ensure ACME challenge webroot exists (nginx returns 404 for /.well-known
# otherwise, which breaks HTTP-01 validation).
install -d -o www-data -g www-data -m 0755 /var/www/html/.well-known/acme-challenge
nginx -t
# Idempotent start: works whether nginx is fresh-installed, previously
# stopped, in `failed` state (leftover ssl_certificate from a purged
# certbot), or masked. `reload` alone fails with "is not active, cannot
# reload" when the service died on a prior run.
systemctl unmask nginx.service 2>/dev/null || true
systemctl reset-failed nginx.service 2>/dev/null || true
systemctl enable nginx.service >/dev/null 2>&1 || true
if ! systemctl restart nginx.service; then
  warn "nginx failed to start — dumping status + last journal lines:"
  systemctl status nginx.service --no-pager -l | sed -n '1,25p' || true
  journalctl -u nginx.service -n 40 --no-pager || true
  die "nginx.service could not be started. Fix the error above then re-run scripts/install.sh."
fi

# ------------------------------------------------------------------
# 8. supervisor — backend uvicorn only (frontend is static)
# ------------------------------------------------------------------
log "Writing /etc/supervisor/conf.d/intercloud-backend.conf"

# This file is regenerated wholesale on every run, so anything appended to the
# `environment=` line by an operator (or by a later step) would be silently
# erased — the process comes back up without that variable and no error is
# printed anywhere. The one that actually exists today is JITSI_APP_SECRET.
#
# Don't guess the variable by name: carry over every extra KEY=VALUE that the
# live conf declares beyond PATH, then re-emit it. Superset-preserving means a
# future operator-added secret survives a re-install too.
SUP_EXTRA_ENV=""
if [[ -f /etc/supervisor/conf.d/intercloud-backend.conf ]]; then
  LIVE_ENV_LINE="$(grep -m1 '^environment=' /etc/supervisor/conf.d/intercloud-backend.conf || true)"
  if [[ -n "$LIVE_ENV_LINE" ]]; then
    # Split on commas; keep every pair whose key is not PATH.
    # `printf '..\n'` matters: without the trailing newline `read` sees EOF on
    # the only line and the loop body never runs, silently preserving nothing.
    while IFS= read -r pair; do
      key="${pair%%=*}"
      [[ "$key" == "PATH" || -z "$key" ]] && continue
      SUP_EXTRA_ENV+=",${pair}"
    done < <(printf '%s\n' "${LIVE_ENV_LINE#environment=}" | tr ',' '\n')
  fi
fi
if [[ -n "$SUP_EXTRA_ENV" ]]; then
  log "Preserving extra supervisor env from the existing conf:${SUP_EXTRA_ENV%%=*},..."
fi

cat > /etc/supervisor/conf.d/intercloud-backend.conf <<SUP
[program:intercloud-backend]
directory=$APP_DIR/backend
# Bind loopback only. nginx talks to 127.0.0.1:8001, so nothing is lost, and a
# bind on 0.0.0.0 would additionally expose the API on every interface in case
# a firewall rule is ever relaxed. Least privilege: no reachable surface that
# no consumer needs.
command=$APP_DIR/backend/.venv/bin/uvicorn server:app --host 127.0.0.1 --port 8001 --workers 2
autostart=true
autorestart=true
user=intercloud
environment=PATH="$APP_DIR/backend/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"$SUP_EXTRA_ENV
stdout_logfile=/var/log/intercloud-backend.out.log
stderr_logfile=/var/log/intercloud-backend.err.log
stopasgroup=true
killasgroup=true
SUP

supervisorctl reread
supervisorctl update
supervisorctl restart intercloud-backend || true

# ------------------------------------------------------------------
# 8-pre. Narrow sudoers rules for the in-app updater
#   The admin UI (Admin ▸ Backup, Restore & Update) runs scripts/update.sh
#   as the `intercloud` service user. That user cannot reach the root-owned
#   supervisor socket or reload nginx, so grant exactly the two commands the
#   updater needs — nothing else — and validate with visudo before install.
# ------------------------------------------------------------------
log "Installing narrow sudoers rules for the in-app updater"
SUDOERS_SUP=/etc/sudoers.d/supervisor-restart-backend
SUDOERS_NGINX=/etc/sudoers.d/nginx-reload
SUPERVISORCTL_BIN="$(command -v supervisorctl || echo /usr/bin/supervisorctl)"
install -o root -g root -m 0440 /dev/stdin "$SUDOERS_SUP" <<SUDOD
# Deploy user may restart exactly one supervised program, nothing else.
Cmnd_Alias SUPERVISOR_BACKEND_RESTART = $SUPERVISORCTL_BIN restart intercloud-backend
intercloud ALL=(root) NOPASSWD: SUPERVISOR_BACKEND_RESTART
SUDOD
install -o root -g root -m 0440 /dev/stdin "$SUDOERS_NGINX" <<SUDOD2
Cmnd_Alias NGINX_RELOAD = /usr/sbin/nginx -t, /bin/systemctl reload nginx
intercloud ALL=(ALL) NOPASSWD: NGINX_RELOAD
SUDOD2
visudo -cf "$SUDOERS_SUP" >/dev/null || { rm -f "$SUDOERS_SUP"; die "visudo rejected $SUDOERS_SUP"; }
visudo -cf "$SUDOERS_NGINX" >/dev/null || { rm -f "$SUDOERS_NGINX"; die "visudo rejected $SUDOERS_NGINX"; }

# ------------------------------------------------------------------
# 8a. Daily backup cron — one archive per day, 14-day rolling window
# ------------------------------------------------------------------
log "Installing daily backup cron"
chmod +x "$APP_DIR/scripts/daily-backup.sh" 2>/dev/null || true
mkdir -p /var/backups/intercloud
chown -R intercloud:intercloud /var/backups/intercloud

# /etc/cron.d entry runs at 03:15 UTC (~10:15 WIB) daily, logs to syslog.
cat > /etc/cron.d/intercloud-backup <<CRON
# Managed by scripts/install.sh — regenerated on every install run.
# Daily gzipped BSON snapshot of the portal DB. Retention: 14 days.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
15 3 * * * root APP_DIR=$APP_DIR BACKUP_DIR=/var/backups/intercloud RETENTION_DAYS=14 bash $APP_DIR/scripts/daily-backup.sh >> /var/log/intercloud-backup.log 2>&1
CRON
chmod 644 /etc/cron.d/intercloud-backup
touch /var/log/intercloud-backup.log
chown root:adm /var/log/intercloud-backup.log
chmod 640 /var/log/intercloud-backup.log

# ------------------------------------------------------------------
# 8a-bis. Hourly business-only backup
#   The full archive above is ~400 MB and only as fresh as 03:15. Business data
#   is a few MB, so it is snapshotted hourly instead: worst-case data loss drops
#   from 24 h to ~1 h at negligible I/O.
# ------------------------------------------------------------------
log "Installing hourly business backup"
chmod +x "$APP_DIR/scripts/business-backup.sh" 2>/dev/null || true
mkdir -p /var/backups/intercloud/business
chown -R intercloud:intercloud /var/backups/intercloud/business

cat > /etc/cron.d/intercloud-business-backup <<CRON2
# Managed by scripts/install.sh — hourly BUSINESS-ONLY snapshot.
# The full daily archive (03:15) stays as the disaster-recovery record; this
# one caps worst-case data loss at ~1 hour for a few MB of I/O.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
5 * * * * root APP_DIR=$APP_DIR BACKUP_DIR=/var/backups/intercloud/business RETENTION_HOURS=48 bash $APP_DIR/scripts/business-backup.sh >> /var/log/intercloud-business-backup.log 2>&1
CRON2
chmod 644 /etc/cron.d/intercloud-business-backup
touch /var/log/intercloud-business-backup.log
chown root:adm /var/log/intercloud-business-backup.log
chmod 640 /var/log/intercloud-business-backup.log

# ------------------------------------------------------------------
# 8a-bis. Backup freshness watchdog
#   A backup that silently stops is worse than no backup: the daily archive
#   is the only disaster-recovery record and nothing else inspects it. This
#   check judges the age of the DATA (the UTC date embedded in
#   daily-YYYYMMDD), not the file mtime, so a touch or rsync cannot mask a
#   stalled job. It also proves the newest hourly snapshot still gunzips.
# ------------------------------------------------------------------
log "Installing backup freshness watchdog"
chmod +x "$APP_DIR/scripts/backup-watchdog.sh" 2>/dev/null || true

cat > /etc/cron.d/intercloud-backup-watchdog <<CRONW
# Managed by scripts/install.sh — hourly freshness check on both backup lines.
# :45 sits 40 min after the hourly snapshot (:05) and 22 h after the daily
# archive (:15). MAX_FULL_AGE_HOURS=48 covers the 44.25 h worst case of the
# date-in-filename scheme; lower it only if that naming scheme changes.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
45 * * * * root APP_DIR=$APP_DIR MAX_BIZ_AGE_MIN=90 MAX_FULL_AGE_HOURS=48 bash $APP_DIR/scripts/backup-watchdog.sh >> /var/log/intercloud-backup-watchdog.log 2>&1
CRONW
chmod 644 /etc/cron.d/intercloud-backup-watchdog
touch /var/log/intercloud-backup-watchdog.log /var/log/intercloud-backup-alerts.log
chown root:adm /var/log/intercloud-backup-watchdog.log /var/log/intercloud-backup-alerts.log
chmod 640 /var/log/intercloud-backup-watchdog.log /var/log/intercloud-backup-alerts.log

# ------------------------------------------------------------------
# 8a-ter. Backend memory watchdog
#   On 2026-11-22..25 the FastAPI workers grew to 8 GB anon-RSS and the kernel
#   OOM-killed them 15 times. Each kill was survivable (supervisor restarts in
#   ~3 s) but the kernel picks its victim by RSS, and mongod -- 3.6 GB, the
#   largest process on the box -- is next in that ordering. Recycling the
#   workers at 2.5 GB keeps the choice away from the kernel entirely.
# ------------------------------------------------------------------
log "Installing backend memory watchdog"
chmod +x "$APP_DIR/scripts/memory-watchdog.sh" 2>/dev/null || true

# Keep mongod out of the kernel's OOM victim ordering. The portal workers are
# recyclable (supervisor restarts them in ~3 s); mongod holds the only copy of
# live business data that is not in the hourly dump yet.
mkdir -p /etc/systemd/system/mongod.service.d
cat > /etc/systemd/system/mongod.service.d/oom.conf <<OOMCONF
[Service]
OOMScoreAdjust=-600
OOMCONF
systemctl daemon-reload

cat > /etc/cron.d/intercloud-memory-watchdog <<CRON3
# Managed by scripts/install.sh — recycle backend workers before the kernel
# OOM killer has to (it killed them 15x between 2026-11-22 and 2026-11-25).
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
*/10 * * * * root APP_DIR=$APP_DIR $APP_DIR/scripts/memory-watchdog.sh >> /var/log/intercloud-memory-watchdog.log 2>&1
CRON3
chmod 644 /etc/cron.d/intercloud-memory-watchdog
touch /var/log/intercloud-memory-watchdog.log
chown root:adm /var/log/intercloud-memory-watchdog.log
chmod 640 /var/log/intercloud-memory-watchdog.log

# ------------------------------------------------------------------
# 8a-quater. Log rotation
#   Without this, backend.err.log grew to 128k lines of APScheduler INFO noise
#   and supervisor's own log is unrotated: on a long-lived host they fill the
#   disk and take the box down. `su root root` is required because these files
#   are root-owned and logrotate refuses to write a state file for another user
#   from a non-root context; copytruncate because supervisor keeps the fd open.
# ------------------------------------------------------------------
# ------------------------------------------------------------------
# 8a-quinquies. Jitsi heap ceilings
#   Both JVM launchers default to -Xmx3072m, i.e. 6 GB of heap ceiling
#   reserved on an 8.9 GB box for ~180 MB of actual use. That pushed
#   Committed_AS above CommitLimit and contributed to the global OOM kills.
# ------------------------------------------------------------------
if [ -f /etc/jitsi/jicofo/config ]; then
    log "Capping Jitsi heap"
    grep -q '^JICOFO_MAX_MEMORY=' /etc/jitsi/jicofo/config \
        && sed -i 's/^JICOFO_MAX_MEMORY=.*/JICOFO_MAX_MEMORY=1024m/' /etc/jitsi/jicofo/config \
        || echo 'JICOFO_MAX_MEMORY=1024m' >> /etc/jitsi/jicofo/config
    # jvb.sh reads VIDEOBRIDGE_MAX_MEMORY, not JVB_OPTS, for the heap cap.
    if grep -q '^VIDEOBRIDGE_MAX_MEMORY=' /etc/jitsi/videobridge/config 2>/dev/null; then
        sed -i 's/^VIDEOBRIDGE_MAX_MEMORY=.*/VIDEOBRIDGE_MAX_MEMORY=1536m/' /etc/jitsi/videobridge/config
    else
        echo 'VIDEOBRIDGE_MAX_MEMORY=1536m' >> /etc/jitsi/videobridge/config
    fi
fi

log "Configuring log rotation"
cat > /etc/logrotate.d/intercloud <<LOGROT8
/var/log/intercloud-backend.out.log /var/log/intercloud-backend.err.log /var/log/intercloud-backup-watchdog.log /var/log/intercloud-backup-alerts.log /var/log/intercloud-memory-watchdog.log
/var/log/intercloud-backup.log /var/log/intercloud-business-backup.log
/var/log/supervisor/supervisord.log {
    su root root
    daily
    rotate 7
    size 100M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
LOGROT8
chmod 644 /etc/logrotate.d/intercloud

# ------------------------------------------------------------------
# 8b. fail2ban — protect SSH and nginx auth/login endpoints
# ------------------------------------------------------------------
if command -v fail2ban-server >/dev/null 2>&1; then
  log "Configuring fail2ban jails"
  cat > /etc/fail2ban/jail.d/intercloud.conf <<F2B
[sshd]
enabled  = true
maxretry = 5
bantime  = 1h

[nginx-portal-auth]
enabled  = true
filter   = nginx-portal-auth
# `auto` resolves to the SYSTEMD backend whenever the nginx unit exists. A
# systemd-backed jail with no journalmatch reads nothing while still reporting
# itself healthy, so this jail silently never banned anyone until 2026-11-27
# (Total failed: 0 forever). nginx writes access_log to a FILE -> force polling.
backend  = polling
logpath  = /var/log/nginx/access.log
maxretry = 20
findtime = 10m
bantime  = 30m
port     = http,https
F2B

  cat > /etc/fail2ban/filter.d/nginx-portal-auth.conf <<F2BFILTER
# Trip on repeated 401/429 responses to the auth endpoints
[Definition]
failregex = ^<HOST> - .* "POST /api/portal/auth/(login|register|forgot-password|reset-password)[^"]*" (401|429) .*$
ignoreregex =
F2BFILTER

  systemctl enable --now fail2ban
  systemctl restart fail2ban || true
fi

# ------------------------------------------------------------------
# 8c. Certbot — automatic HTTPS. Mandatory unless SKIP_HTTPS=1.
# ------------------------------------------------------------------
if [[ "${SKIP_HTTPS:-0}" == "1" ]]; then
  warn "SKIP_HTTPS=1 set — leaving portal on plain HTTP (NOT recommended for production)."
elif [[ -z "$PORTAL_DOMAIN" ]]; then
  warn "PORTAL_DOMAIN is empty — cannot request Let's Encrypt cert. Portal will be HTTP-only."
else
  log "Requesting HTTPS via Let's Encrypt for $PORTAL_DOMAIN"
  SERVER_IP="$(hostname -I | awk '{print $1}')"

  # ---- DNS preflight ----
  RESOLVED_IP="$(getent hosts "$PORTAL_DOMAIN" | awk '{print $1}' | head -n1)"
  if [[ -z "$RESOLVED_IP" ]]; then
    warn "DNS lookup for '$PORTAL_DOMAIN' returned nothing."
    warn "Point an A record for '$PORTAL_DOMAIN' to $SERVER_IP, then re-run this installer."
    warn "Skipping certbot for now — portal will remain on HTTP."
  elif [[ "$RESOLVED_IP" != "$SERVER_IP" ]]; then
    warn "DNS mismatch: '$PORTAL_DOMAIN' resolves to '$RESOLVED_IP' but this server is '$SERVER_IP'."
    warn "Certbot HTTP-01 challenge will fail — fix the DNS A record and re-run this installer."
    warn "Skipping certbot for now — portal will remain on HTTP."
  else
    log "DNS OK: $PORTAL_DOMAIN → $SERVER_IP"

    # ---- Port 80 reachability preflight ----
    if ! ss -tlnp 2>/dev/null | grep -qE ':80\s'; then
      warn "nginx is not listening on port 80 — restarting"
      systemctl restart nginx || true
    fi

    # ---- Existing cert? renew. Otherwise issue new. ----
    if certbot certificates 2>/dev/null | grep -q "Domains:.*\b${PORTAL_DOMAIN}\b"; then
      log "Let's Encrypt cert already exists for $PORTAL_DOMAIN — renewing"
      certbot renew --quiet --nginx || warn "certbot renew failed (non-fatal)"
      # `certbot renew` only touches certs it manages and does NOT install
      # the 443 vhost / redirect that `certbot --nginx` writes. A fresh host
      # that still has a cert from a previous install (e.g. after purge) would
      # end up HTTP-only despite "HTTPS enabled". Re-run --nginx (it reuses
      # the existing cert when --keep-until-expiring) to (re)apply the vhost.
      if ! grep -qE 'listen\s+443\s+ssl' /etc/nginx/sites-available/intercloud 2>/dev/null; then
        log "443 vhost missing after renew — applying certbot nginx config"
        EXTRA_D=""
        WWW_IP="$(getent hosts "www.$PORTAL_DOMAIN" | awk '{print $1}' | head -n1)"
        [[ "$WWW_IP" == "$SERVER_IP" ]] && EXTRA_D="-d www.$PORTAL_DOMAIN"
        certbot --nginx --non-interactive --agree-tos \
               --email "$LETSENCRYPT_EMAIL" \
               --redirect --keep-until-expiring \
               -d "$PORTAL_DOMAIN" $EXTRA_D \
          || warn "certbot --nginx failed to apply vhost (portal may stay HTTP-only)"
      fi
    else
      EXTRA_D=""
      WWW_IP="$(getent hosts "www.$PORTAL_DOMAIN" | awk '{print $1}' | head -n1)"
      if [[ "$WWW_IP" == "$SERVER_IP" ]]; then
        EXTRA_D="-d www.$PORTAL_DOMAIN"
        log "www.$PORTAL_DOMAIN also resolves here — including it in the cert"
      fi
      # Verbose so operators see WHY it fails (rate limit, challenge 404, etc).
      if ! certbot --nginx --non-interactive --agree-tos \
             --email "$LETSENCRYPT_EMAIL" \
             --redirect \
             -d "$PORTAL_DOMAIN" $EXTRA_D; then
        echo
        warn "certbot failed. Common causes + fixes:"
        cat <<HTTPSFIX
    - Rate limit hit (>5 fails/hour): wait, then retry.
    - Port 80 blocked by ISP/firewall: run 'sudo ufw status' + test from outside:
        curl -v http://$PORTAL_DOMAIN/.well-known/acme-challenge/test
    - Wrong nginx server_name: check '/etc/nginx/sites-enabled/intercloud'.
    - Retry manually with verbose logging:
        sudo certbot --nginx -v --agree-tos --email $LETSENCRYPT_EMAIL \\
             --redirect -d $PORTAL_DOMAIN $EXTRA_D
    - Portal will remain on HTTP until certbot succeeds.
HTTPSFIX
      else
        log "HTTPS enabled ✓ — Let's Encrypt cert installed and HTTP→HTTPS redirect active"
      fi
    fi
    systemctl enable --now certbot.timer 2>/dev/null || true
  fi
fi

# ------------------------------------------------------------------
# 9. Firewall (optional but sensible)
# ------------------------------------------------------------------
log "Enabling ufw firewall (22 / 80 / 443)"
ufw --force disable >/dev/null || true
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable >/dev/null

# ------------------------------------------------------------------
# 10. Verify admin seed happened. The backend seeds ONE admin user on first
# ----boot using ADMIN_EMAIL / ADMIN_PASSWORD from backend/.env (no demo
# ----data is ever seeded). Poll the health endpoint until it's up, then
# ----try a login to confirm.
# ------------------------------------------------------------------
log "Waiting for backend to come online"
for i in {1..40}; do
  if curl -fsS "http://127.0.0.1:8001/api/" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

log "Verifying admin login"
HC_LOGIN="fail"; HC_LOGIN_DETAIL="login gagal"
if LOGIN_HTTP=$(curl -sf -o /tmp/ic_login.json -w "%{http_code}" \
     -X POST "http://127.0.0.1:8001/api/portal/auth/login" \
     -H "Content-Type: application/json" \
     -d "{\"email\":\"${ADMIN_EMAIL}\",\"password\":\"${ADMIN_PASSWORD}\"}" 2>/dev/null); then
  if command -v jq >/dev/null 2>&1 && jq -e '.token' /tmp/ic_login.json >/dev/null 2>&1; then
    log "Admin login OK (HTTP $LOGIN_HTTP)"
    HC_LOGIN="ok"; HC_LOGIN_DETAIL="login admin OK (HTTP $LOGIN_HTTP, token diterima)"
  else
    warn "Login returned $LOGIN_HTTP but no token — seed may have failed. Check logs."
    HC_LOGIN="warn"; HC_LOGIN_DETAIL="HTTP $LOGIN_HTTP tanpa token - cek seed admin di log backend"
  fi
else
  warn "Admin login attempt failed. The admin seeder runs on the FIRST backend boot only;"
  warn "if this is a re-install with a pre-existing DB, use the password that was set originally."
  HC_LOGIN="warn"; HC_LOGIN_DETAIL="login gagal - bila re-install dgn DB lama, pakai password asli"
fi
rm -f /tmp/ic_login.json

# ------------------------------------------------------------------
# 10b. PDF rendering smoke test — WeasyPrint needs native Pango/Cairo
# ----- libraries; a missing lib silently breaks invoice/credit-note
# ----- PDFs while everything else looks healthy. Fail LOUD here.
# ------------------------------------------------------------------
log "Verifying WeasyPrint PDF rendering"
if sudo -u intercloud -H bash -c "cd '$APP_DIR/backend' && . .venv/bin/activate && python3 -c \"from weasyprint import HTML; HTML(string='<h1>ok</h1>').write_pdf('/tmp/ic_pdf_check.pdf')\"" >/dev/null 2>&1; then
  log "WeasyPrint PDF check OK"
  rm -f /tmp/ic_pdf_check.pdf
else
  rm -f /tmp/ic_pdf_check.pdf
  die "WeasyPrint cannot render PDFs — missing system libraries (libpango/libcairo/libgdk-pixbuf). Re-run: apt-get install -y libpango-1.0-0 libpangocairo-1.0-0 libcairo2 libgdk-pixbuf-2.0-0 shared-mime-info"
fi

# ------------------------------------------------------------------
# 11. Post-install health check - ringkasan kesehatan sistem
# ------------------------------------------------------------------
HC_PASS=0; HC_WARN=0; HC_FAIL=0; HC_ROWS=""
hc_add() {  # $1=OK|WARN|FAIL  $2=nama  $3=detail
  local mark color
  case "$1" in
    OK)   mark="[ OK ]"; color="$GREEN";  HC_PASS=$((HC_PASS+1)) ;;
    WARN) mark="[WARN]"; color="$YELLOW"; HC_WARN=$((HC_WARN+1)) ;;
    *)    mark="[FAIL]"; color="$RED";    HC_FAIL=$((HC_FAIL+1)) ;;
  esac
  HC_ROWS+="  ${color}${mark}${RESET} $(printf '%-16s' "$2") $3\n"
}

log "Menjalankan cek kesehatan pasca-install"

# MongoDB
if wait_for_mongod 5; then
  hc_add OK "MongoDB" "service aktif + ping OK (127.0.0.1:27017)"
else
  hc_add FAIL "MongoDB" "tidak merespons - cek: journalctl -u mongod -n 40"
fi

# Backend API
if curl -fsS --max-time 8 "http://127.0.0.1:8001/api/" >/dev/null 2>&1; then
  hc_add OK "Backend API" "merespons di 127.0.0.1:8001 (/api/)"
else
  hc_add FAIL "Backend API" "tidak merespons - cek: tail -50 /var/log/intercloud-backend.err.log"
fi

# Supervisor
if supervisorctl status intercloud-backend 2>/dev/null | grep -q RUNNING; then
  hc_add OK "Supervisor" "proses intercloud-backend RUNNING"
else
  hc_add FAIL "Supervisor" "backend tidak RUNNING - cek: supervisorctl status"
fi

# Login admin (hasil verifikasi step 10)
case "$HC_LOGIN" in
  ok)   hc_add OK   "Login Admin" "$HC_LOGIN_DETAIL" ;;
  warn) hc_add WARN "Login Admin" "$HC_LOGIN_DETAIL" ;;
  *)    hc_add FAIL "Login Admin" "$HC_LOGIN_DETAIL" ;;
esac

# Nginx + frontend statis
# After certbot enables the HTTP→HTTPS redirect, port 80 answers 301 with an
# empty body. Check HTTPS on loopback via --resolve when a cert exists,
# otherwise the plain port-80 SPA check.
SPA_URL="http://127.0.0.1/"
SPA_CURL_ARGS=(-fsS --max-time 8)
if [[ -n "$PORTAL_DOMAIN" && -f "/etc/letsencrypt/live/${PORTAL_DOMAIN}/cert.pem" ]]; then
  SPA_URL="https://${PORTAL_DOMAIN}/"
  SPA_CURL_ARGS=(-kfsS --max-time 8 --resolve "${PORTAL_DOMAIN}:443:127.0.0.1")
fi
if systemctl is-active --quiet nginx && curl "${SPA_CURL_ARGS[@]}" "$SPA_URL" 2>/dev/null | grep -qi "<html"; then
  hc_add OK "Nginx/Frontend" "aktif + SPA tersaji di ${SPA_URL%%://*}://"
elif systemctl is-active --quiet nginx; then
  hc_add WARN "Nginx/Frontend" "nginx aktif tapi respons SPA tidak terdeteksi"
else
  hc_add FAIL "Nginx/Frontend" "nginx tidak aktif - cek: systemctl status nginx"
fi

# SSL / HTTPS
SSL_CERT="/etc/letsencrypt/live/${PORTAL_DOMAIN}/cert.pem"
ssl_serving=0
if ss -tlnp 2>/dev/null | grep -qE ':443\s'; then
  ssl_serving=1
fi
if [[ -n "$PORTAL_DOMAIN" && -f "$SSL_CERT" ]]; then
  SSL_EXP="$(openssl x509 -enddate -noout -in "$SSL_CERT" 2>/dev/null | cut -d= -f2)"
  SSL_DAYS=$(( ( $(date -d "$SSL_EXP" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
  if (( SSL_DAYS <= 0 )); then
    hc_add FAIL "SSL/HTTPS" "cert sudah kedaluwarsa - jalankan: certbot renew"
  elif (( ssl_serving == 0 )); then
    hc_add FAIL "SSL/HTTPS" "cert ada (sisa ${SSL_DAYS} hari) TAPI nginx tidak listen 443 - jalankan: certbot --nginx --redirect -d $PORTAL_DOMAIN"
  elif (( SSL_DAYS > 21 )); then
    hc_add OK "SSL/HTTPS" "cert Let's Encrypt valid, sisa ${SSL_DAYS} hari (auto-renew via certbot.timer)"
  else
    hc_add WARN "SSL/HTTPS" "cert kedaluwarsa dalam ${SSL_DAYS} hari - cek: systemctl status certbot.timer"
  fi
else
  hc_add WARN "SSL/HTTPS" "belum ada cert - portal berjalan HTTP only (lihat langkah certbot di atas)"
fi

# Disk
DISK_PCT=$(df -P / | awk 'NR==2 {gsub("%","",$5); print $5}')
DISK_FREE=$(df -hP / | awk 'NR==2 {print $4}')
if (( DISK_PCT < 80 )); then
  hc_add OK "Disk" "terpakai ${DISK_PCT}% - ${DISK_FREE} bebas"
elif (( DISK_PCT < 90 )); then
  hc_add WARN "Disk" "terpakai ${DISK_PCT}% - ${DISK_FREE} bebas"
else
  hc_add FAIL "Disk" "hampir penuh (${DISK_PCT}%) - bersihkan segera"
fi

# PDF engine (step 10b memakai die, jadi bila sampai sini pasti lolos)
hc_add OK "PDF Engine" "WeasyPrint render OK (invoice/credit note siap)"

echo
echo "${BOLD}============================================================"
echo " CEK KESEHATAN PASCA-INSTALL"
echo "============================================================${RESET}"
echo -e "$HC_ROWS"
if (( HC_FAIL > 0 )); then
  echo "  ${BOLD}${RED}Hasil: ${HC_FAIL} GAGAL, ${HC_WARN} perhatian, ${HC_PASS} OK${RESET}"
  echo "  Perbaiki item FAIL di atas, lalu jalankan ulang installer bila perlu."
elif (( HC_WARN > 0 )); then
  echo "  ${BOLD}${YELLOW}Hasil: SEHAT dengan ${HC_WARN} catatan (${HC_PASS} OK)${RESET}"
else
  echo "  ${BOLD}${GREEN}Hasil: SEMUA CEK LULUS (${HC_PASS}/${HC_PASS})${RESET}"
fi
echo "  Status yang sama bisa dipantau kapan saja lewat portal:"
echo "  ${BOLD}Admin > Diagnostics > System Health${RESET}"

# ------------------------------------------------------------------
# 12. Done
# ------------------------------------------------------------------
IP=$(hostname -I | awk '{print $1}')
PROTO="http"
if [[ -n "$PORTAL_DOMAIN" && -n "$LETSENCRYPT_EMAIL" ]] && \
   certbot certificates 2>/dev/null | grep -q "Domains:.*\\b${PORTAL_DOMAIN}\\b"; then
  PROTO="https"
fi
URL="${PROTO}://${PORTAL_DOMAIN:-$IP}"
cat <<DONE

$(tput setaf 2 2>/dev/null)============================================================
 Intercloud Portal installed successfully.
============================================================$(tput sgr0 2>/dev/null)

  App directory : $APP_DIR
  Portal URL    : $URL
  Backend       : 127.0.0.1:8001 (behind nginx /api)
  MongoDB       : 127.0.0.1:27017 ${ENABLE_MONGO_AUTH:+(auth enabled, user=${MONGO_APP_USER})}

  Admin login   : ${ADMIN_EMAIL}
  Admin passwd  : ${ADMIN_PASSWORD}
$(if [[ "$ADMIN_MUST_CHANGE_PASSWORD" == "true" ]]; then
   echo "  $(tput setaf 3 2>/dev/null)⚠ Password di atas dibuat ACAK dan hanya ditampilkan SEKALI di sini."
   echo "    Simpan sekarang — login pertama akan memaksa penggantian password.$(tput sgr0 2>/dev/null)"
fi)

Automated in this run:
  ✓ OS dependencies + build tools
  ✓ MongoDB ${MONGO_SERIES:-7.0} ${ENABLE_MONGO_AUTH:++ auth}
  ✓ Node 20 + Yarn, Python 3.12 venv
  ✓ nginx reverse proxy (${PROTO})
  ✓ supervisor-managed uvicorn (2 workers)
  ✓ Daily backup cron (03:15 UTC, 14-day retention → /var/backups/intercloud)
  ✓ fail2ban jails (SSH + portal auth brute-force)
  ✓ UFW firewall (22 / 80 / 443)
  ✓ Post-install health check (ringkasan di atas + Admin > Diagnostics > System Health)
$(if [[ "$PROTO" == "https" ]]; then echo "  ✓ Let's Encrypt HTTPS + auto-renewal via certbot.timer"; fi)

Next steps:
$(if [[ "$PROTO" != "https" && -n "$PORTAL_DOMAIN" ]]; then
   echo "  • For HTTPS: point $PORTAL_DOMAIN at $IP (currently pointing elsewhere or"
   echo "     port 80 unreachable), then run:"
   echo "        sudo certbot --nginx --non-interactive --agree-tos \\"
   echo "          --email $LETSENCRYPT_EMAIL --redirect -d $PORTAL_DOMAIN"
fi)
  • Log in, then use $(tput bold 2>/dev/null)Admin ▸ Backup, Restore & Update$(tput sgr0 2>/dev/null) for future upgrades.
  • Store $(tput bold 2>/dev/null)/etc/intercloud/mongo.env$(tput sgr0 2>/dev/null) in your password manager.

Logs:
  Backend    :  tail -f /var/log/intercloud-backend.err.log
  nginx      :  tail -f /var/log/nginx/error.log
  MongoDB    :  journalctl -u mongod -f
  fail2ban   :  fail2ban-client status
DONE

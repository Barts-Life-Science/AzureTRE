#!/bin/bash

# =============================================================================
# IMPORTANT - READ BEFORE EDITING (humans and AI tools alike):
#
# This file is NOT run directly. Terraform renders it through
# `data "template_file"` (see linuxvm.tf) BEFORE it is injected as the VM's
# custom_data / cloud-init script. It is plain-text template substitution and
# ignores shell quoting, so the rule below applies EVERYWHERE, including inside
# heredocs (quoted or not).
#
# A token of the form  dollar-sign + {NAME}  is a Terraform TEMPLATE variable,
# substituted at deploy time. ONLY names present in the template_file `vars`
# map are valid. Current keys:
#     INSTALL_UI, SHARED_STORAGE_ACCESS, STORAGE_ACCOUNT_NAME,
#     STORAGE_ACCOUNT_KEY, HTTP_ENDPOINT, FILESHARE_NAME, NEXUS_PROXY_URL,
#     CONDA_CONFIG, VM_USER, OWNER_ID
#
# Any OTHER dollar-brace (or percent-brace) token makes Terraform FAIL the
# render with "vars map does not contain key ...". You therefore CANNOT invent
# arbitrary shell variables using brace syntax - not even in a comment like this
# one (which is exactly why the examples here are spelled out in words).
#
# Safe patterns for variables you need at RUNTIME on the VM:
#   * Bare shell vars with NO braces - $HOME, $f, $(cmd), $1 - Terraform leaves
#     them alone and the shell expands them on the VM.
#   * If you genuinely need brace syntax at runtime, double the dollar sign to
#     escape it (two dollars, then the brace); the rendered script then contains
#     a single dollar plus brace token.
#   * To pass a NEW deploy-time value, add it to the `vars` map in linuxvm.tf
#     first, then reference it here.
# =============================================================================

set -o errexit
set -o pipefail
set -o nounset
# Uncomment this line to see each command for debugging (careful: this will show secrets!)
set -o xtrace

echo "init_vm.sh: START"

echo "init_vm.sh: Acquire lock"
timeout 900 bash -c -- 'while fuser /var/lib/dpkg/lock-frontend > /dev/null 2>&1
                            do
                              echo "Waiting to get lock /var/lib/dpkg/lock-frontend..."
                              sleep 5
                            done'

echo "init_vm.sh: Currently installed packages:"
apt list --installed

# Remove apt sources not included in sources.list file
echo "init_vm.sh: APT sources"
rm -f /etc/apt/sources.list.d/*

# shellcheck disable=SC1091
. /etc/os-release
sed -i "s%__VERSION_ID__%$VERSION_ID%" /etc/apt/sources.list
if [ "$VERSION_ID" == "24.04" ]; then
  echo "init_vm.sh: Fix APT for Ubuntu 24.04"
  # azuredatastudio seems to be broken, at least, that's what it reports when we run this...
  apt --fix-broken install -y

  # While we're here, disable bombing out, so we can debug this thing easier
  set +o errexit
  set +o pipefail
fi

# Update apt packages from configured Nexus sources
echo "init_vm.sh: Update OS"
export DEBIAN_FRONTEND=noninteractive
export DEBIAN_PRIORITY=critical
apt upgrade -y
apt remove -y microsoft-edge-dev || /bin/true
apt-get update -y || /bin/true # TODO Microsoft repos aren't signed properly, this gives non-zero RC.
rm -f /etc/apt/sources.list.d/* # Again, because of VS Code
apt install -y software-properties-common apt-transport-https wget dirmngr gdebi-core
# apt-get update || true

## Per-user UID: move the VM user from UID/GID 1000 to one
## derived from the owner's Entra object ID, so files and Slurm jobs show who
## made them. Formula: 2000000000 + (first 8 hex of sha256(lower(OID))) mod 1e8.
## On failure the user stays on 1000 and the rest of the setup carries on: errexit,
## pipefail and nounset are off inside this block and restored after it.
prevOpts=$(set +o)
set +o errexit +o pipefail +o nounset
echo "init_vm.sh: Per-user UID"
oid=$(printf '%s' "${OWNER_ID}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
oldUid=$(id -u "${VM_USER}")
oldGid=$(id -g "${VM_USER}")
if [[ "$oid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
  h=$(printf '%s' "$oid" | sha256sum | cut -c1-8)
  newUid=""
  # An arithmetic error stops bash even with errexit off, so only use h when it is 8 hex digits.
  if [[ "$h" =~ ^[0-9a-f]{8}$ ]]; then newUid=$((2000000000 + 16#$h % 100000000)); fi
  if [ -z "$newUid" ]; then
    echo "init_vm.sh: ERROR: could not hash the owner ID; ${VM_USER} stays on UID $oldUid" >&2
  elif [ "$oldUid" = "$newUid" ]; then
    echo "init_vm.sh: UID already $newUid"
  elif getent passwd "$newUid" >/dev/null || getent group "$newUid" >/dev/null; then
    echo "init_vm.sh: ERROR: UID/GID $newUid already in use; staying on $oldUid" >&2
  elif ! groupmod -g "$newUid" "${VM_USER}"; then
    echo "init_vm.sh: ERROR: could not move ${VM_USER}'s group to GID $newUid; staying on $oldUid" >&2
  elif ! usermod -u "$newUid" "${VM_USER}"; then
    groupmod -g "$oldGid" "${VM_USER}" || true
    echo "init_vm.sh: ERROR: could not move ${VM_USER} to UID $newUid; now UID $(id -u "${VM_USER}") GID $(id -g "${VM_USER}")" >&2
  else
    # usermod -u moves the UID on home files and the mail spool; the find below moves their GID and catches anything usermod missed.
    find "/home/${VM_USER}" "/var/mail/${VM_USER}" -xdev \( -uid "$oldUid" -o -gid "$oldGid" \) \
      -exec chown -h "$newUid:$newUid" {} + 2>/dev/null || true
    left=$(find "/home/${VM_USER}" "/var/mail/${VM_USER}" -xdev \( -uid "$oldUid" -o -gid "$oldGid" \) 2>/dev/null | wc -l) || true
    if [ "$left" -eq 0 ]; then
      echo "init_vm.sh: ${VM_USER} moved from UID $oldUid to $newUid"
    else
      echo "init_vm.sh: ERROR: ${VM_USER} is UID $newUid but $left files in its home or mail spool are still on $oldUid" >&2
    fi
  fi
else
  echo "init_vm.sh: WARNING: owner ID is not a GUID; ${VM_USER} stays on UID $oldUid" >&2
fi
eval "$prevOpts"

## Desktop
if [ "$VERSION_ID" == "24.04" ]; then
  echo "init_vm.sh: Desktop"

  # This next line causes problems. Force it to succeed, and hope for the best
  apt install -y xfce4 xfce4-goodies xorg dbus-x11 --fix-missing || true # --fix-missing for Ubuntu 24.04

  ## Install xrdp so Guacamole can connect via RDP
  echo "init_vm.sh: xrdp"
  apt install -y xrdp xorgxrdp xfce4-session
  adduser xrdp ssl-cert
fi
sudo -u "${VM_USER}" -i bash -c 'echo xfce4-session > ~/.xsession'
sudo -u "${VM_USER}" -i bash -c 'echo xset s off >> ~/.xsession'
sudo -u "${VM_USER}" -i bash -c 'echo xset -dpms >> ~/.xsession'

# Prevent screen timeout
echo "init_vm.sh: Preventing Timeout"
mkdir -p /home/"${VM_USER}"/.config/xfce4/xfconf/xfce-perchannel-xml
touch /home/"${VM_USER}"/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml
chmod 664 /home/"${VM_USER}"/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml
tee /home/"${VM_USER}"/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml << END
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-screensaver" version="1.0">
  <property name="saver" type="empty">
    <property name="mode" type="int" value="0"/>
    <property name="enabled" type="bool" value="false"/>
  </property>
  <property name="lock" type="empty">
    <property name="enabled" type="bool" value="false"/>
  </property>
</ channel>
END
chown -Rf "${VM_USER}":"${VM_USER}" /home/"${VM_USER}"/.config

if [ "${SHARED_STORAGE_ACCESS}" -eq 1 ]; then
  # Install required packages
  echo "init_vm.sh: Shared storage"
  apt-get install -y autofs

  # Pass in required variables
  storageAccountName="${STORAGE_ACCOUNT_NAME}"
  storageAccountKey="${STORAGE_ACCOUNT_KEY}"
  httpEndpoint="${HTTP_ENDPOINT}"
  fileShareName="${FILESHARE_NAME}"
  # Configure for permanent mount instead of autofs
  mntRoot="/shared-storage"
  credentialRoot="/etc/smbcredentials"

  # shellcheck disable=SC2308
  smbPath=$(echo "$httpEndpoint" | cut -c7-"$(expr length "$httpEndpoint")")$fileShareName
  smbCredentialFile="$credentialRoot/$storageAccountName.cred"

  # Create required file paths
  mkdir -p $credentialRoot
  mkdir -p $mntRoot

  ### Auto FS to persist storage
  # Create credential file
  if [ ! -f "$smbCredentialFile" ]; then
      echo "username=$storageAccountName" | tee "$smbCredentialFile" > /dev/null
      echo "password=$storageAccountKey" | tee -a "$smbCredentialFile" > /dev/null
  else
      echo "The credential file $smbCredentialFile already exists, and was not modified."
  fi

  # Change permissions on the credential file so only root can read or modify the password file.
  chmod 600 "$smbCredentialFile"

  # noauto: boot does not block on the share. The unit below mounts it once the
  # private endpoint answers, which can lag the VM's network by a few seconds.
  if ! grep -q " $mntRoot cifs " /etc/fstab; then
    echo "$smbPath $mntRoot cifs rw,vers=default,dir_mode=0777,file_mode=0777,uid=$(id -u "${VM_USER}"),gid=$(id -g "${VM_USER}"),credentials=$smbCredentialFile,noauto,_netdev,nofail 0 0" | tee -a /etc/fstab >/dev/null
  fi

  cat > /usr/local/sbin/shared-storage-mount.sh <<'SCRIPT'
#!/bin/bash
# Wait until the share answers on port 445 (5 tries, 2/4/8/16 s between them), then mount.
H=$(awk '$2=="/shared-storage"{print $1; exit}' /etc/fstab | sed -E 's#^//([^/]+)/.*#\1#')
if [ -z "$H" ]; then echo "no /shared-storage entry in /etc/fstab"; exit 1; fi
d=2; i=1
while [ $i -le 5 ]; do
  if timeout 3 bash -c "</dev/tcp/$H/445" 2>/dev/null; then echo "port 445 answered on attempt $i"; break; fi
  echo "port 445 not answering (attempt $i)"; [ $i -lt 5 ] && sleep $d; d=$((d*2)); i=$((i+1))
done
mountpoint -q /shared-storage && { echo "already mounted"; exit 0; }
if mount /shared-storage; then echo "mounted"; exit 0; fi
echo "mount failed"; exit 1
SCRIPT
  chmod 0755 /usr/local/sbin/shared-storage-mount.sh

  cat > /etc/systemd/system/shared-storage-mount.service <<'UNIT'
[Unit]
Description=Mount /shared-storage once the share answers on port 445
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=120
ExecStart=/usr/local/sbin/shared-storage-mount.sh
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable shared-storage-mount.service
  systemctl start shared-storage-mount.service || echo "init_vm.sh: shared storage not mounted yet; it retries at next boot"
fi

## Python 3.8 and Jupyter
echo "init_vm.sh: Jupyter"
apt install -y jupyter-notebook

# R config
echo -e "local({\n    r <- getOption(\"repos\")\n    r[\"Nexus\"] <- \"${NEXUS_PROXY_URL}/repository/r-proxy/\"\n    options(repos = r)\n})" | tee /etc/R/Rprofile.site

### Anaconda Config
if [ "${CONDA_CONFIG}" -eq 1 ]; then

  # Distinguish the conda-at-/opt/miniconda layout from the (deprecated) Anaconda layouts.
  # The 2026-12 images ship Miniforge at the old Miniconda prefix /opt/miniconda
  # (TRE-CustomVMs#170); the 2026-04 images shipped Miniconda at the same path, so this
  # branch covers both.
  if [ -d /opt/miniconda ]; then
    echo "init_vm.sh: conda at /opt/miniconda"
    # TRE-CustomVMs#170: conda-forge only. Anaconda's "defaults" repository
    # (repo.anaconda.com, Nexus conda-repo) needs a paid licence and is no longer offered.
    # Miniforge's base is conda-forge, so this keeps the image's own channel.
    cat <<EOF >/opt/miniconda/.condarc
channels:
  - conda-forge
custom_channels:
    conda-forge: ${NEXUS_PROXY_URL}/repository/conda-mirror/
    bioconda: ${NEXUS_PROXY_URL}/repository/conda-mirror/
EOF
  fi
  if [ -d "/anaconda" ]; then # Deprecated legacy Anaconda path, superseded by Miniconda.
    echo "init_vm.sh: Anaconda"
    export PATH="/anaconda/condabin:/anaconda/bin:$/anaconda/envs/py38_default/bin":$PATH
  fi
  if [ -d "/opt/anaconda" ]; then
    echo "init_vm.sh: Anaconda 2"
    export PATH="/opt/anaconda/condabin:/opt/anaconda/bin":$PATH
    which conda
    set +o errexit # Don't exit on error if one of these fails
    conda config --add channels "${NEXUS_PROXY_URL}"/repository/conda-mirror/main/ --system
    conda config --remove channels defaults --system
    conda config --set channel_alias "${NEXUS_PROXY_URL}"/repository/conda-mirror/ --system

    for repo in $(conda config --show-sources | grep repo.anaconda.com | sort | uniq | awk '{ print $NF }')
    do
      echo "Remove $repo from global config"
      conda config --remove channels "$repo" --system
    done
    set -o errexit
  fi
fi

# Docker install and config
echo "init_vm.sh: Docker"
apt-get remove -y moby-tini || true
apt-get install -y ca-certificates curl gnupg lsb-release
apt-get install -y docker-compose-plugin docker-ce-cli containerd.io jq
apt-get install -y docker-ce
jq -n --arg proxy "${NEXUS_PROXY_URL}:8083" '{"registry-mirrors": [$proxy]}' > /etc/docker/daemon.json
systemctl daemon-reload
systemctl restart docker
# AzureTRE#313: the workspace user must be in the docker group to run docker without sudo.
# Takes effect at the user's next login (group membership is read at session start).
# errexit is off on Ubuntu 24.04 in this script (upstream debugging choice above), so
# report a failure here explicitly rather than passing it silently.
usermod -aG docker "${VM_USER}" || echo "ERROR: could not add ${VM_USER} to the docker group" >&2


# Application desktop launcher metadata.
# XFCE marks .desktop files on the Desktop as "untrusted" until per-user gio metadata
# (metadata::trusted + metadata::xfce-exe-checksum) is set. That metadata lives in the
# user's gvfs store and can only be written from inside a running user session (D-Bus +
# gvfsd-metadata), which does not exist at provisioning time. So install a proper XDG
# autostart *.desktop* entry (autostart runs .desktop files, not raw scripts) that runs a
# helper on login, as the user, once the session is up.
echo "init_vm.sh: desktop metadata"

# NOTE: this file is rendered by Terraform's template_file, so dollar-brace is a template var
# (only keys in the vars map are valid). ${VM_USER} is a real var and is substituted here
# at deploy time. The helper below uses only bare $HOME/$f so Terraform leaves it alone
# and it evaluates at login inside the user session.
mkdir -p "/home/${VM_USER}/.config/autostart" "/home/${VM_USER}/.local/bin"
# Remove earlier non-functional attempts (a raw .sh in autostart never ran).
/bin/rm -f "/home/${VM_USER}/.config/autostart/trust-desktop-launchers.desktop" \
           "/home/${VM_USER}/.config/autostart/fix-desktop-metadata.sh"

cat > "/home/${VM_USER}/.local/bin/fix-desktop-metadata.sh" << 'EOF'
#!/bin/bash
# Give the session and gvfsd-metadata a moment to come up before touching gio metadata.
sleep 5
shopt -s nullglob
for f in "$HOME"/Desktop/*.desktop; do
  chmod +x "$f"
  gio set "$f" metadata::trusted true 2>/dev/null
  h=$(sha256sum "$f" | awk '{print $1}')
  gio set "$f" metadata::xfce-exe-checksum "$h" 2>/dev/null
done
xfdesktop --reload 2>/dev/null || true
EOF
chmod 755 "/home/${VM_USER}/.local/bin/fix-desktop-metadata.sh"

# Autostart entry. XDG autostart runs *.desktop files, not raw scripts, so this .desktop
# is what actually launches the helper at login.
cat > "/home/${VM_USER}/.config/autostart/fix-desktop-metadata.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Fix desktop launcher trust
Exec=/home/${VM_USER}/.local/bin/fix-desktop-metadata.sh
OnlyShowIn=XFCE;
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF

chown -Rf "${VM_USER}":"${VM_USER}" "/home/${VM_USER}/.config" "/home/${VM_USER}/.local"

echo "init_vm.sh: odds and ends"

echo "init_vm.sh: environment"
echo "export NEXUS_PROXY_URL=${NEXUS_PROXY_URL}" > /etc/profile.d/99-nexus-proxy.sh

# Jupiter Notebook Config
[ -f /usr/share/applications/jupyter-notebook.desktop ] && sed -i -e 's/Terminal=true/Terminal=false/g' /usr/share/applications/jupyter-notebook.desktop

# Default Browser
update-alternatives --config x-www-browser

## Cleanup
echo "init_vm.sh: Cleanup & restart"
rm -f /etc/apt/sources.list.d/* # Again, because of VS Code
set +o xtrace # Avoid Python stack dump from myself
shutdown -r now

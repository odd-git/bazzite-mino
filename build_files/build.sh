#!/bin/bash

set -ouex pipefail

# Copy the contents of system_files/ of the git repo to /
cp -avf "/ctx/system_files"/. /
chmod 0440 /etc/sudoers.d/ardour-gpu /etc/sudoers.d/virtual-display

# Default wallpaper via a gschema override. Validate our file strictly on its own (bazzite's own
# overrides contain keys that --strict rejects), then compile everything the way bazzite does.
schemas=/usr/share/glib-2.0/schemas
check=$(mktemp -d)
cp "$schemas"/org.gnome.desktop.{background.gschema,enums}.xml "$schemas"/zz9-mino.gschema.override "$check"
glib-compile-schemas --strict "$check"
rm -r "$check"
glib-compile-schemas "$schemas"

### Signature policy: let rpm-ostree verify this image with cosign.pub (bazzite's policy.json only knows ublue-os)
jq '.transports.docker["ghcr.io/odd-git"] = [{"type": "sigstoreSigned", "keyPath": "/etc/pki/containers/odd-git.pub", "signedIdentity": {"type": "matchRepository"}}]' \
    /etc/containers/policy.json > /tmp/policy.json
mv /tmp/policy.json /etc/containers/policy.json
chmod 0644 /etc/containers/policy.json

### Packages

# Latest release of a GitHub repo, taken from the /releases/latest redirect (no API, no rate limit).
# The daily build picks up new upstream releases by itself; if one can't be resolved the build
# fails before pushing, so the previously published image stays in place.
latest_version() {
    local tag
    tag=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest")
    tag=${tag##*/v}
    [[ $tag =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "cannot resolve latest release of $1 (got '$tag')" >&2; exit 1; }
    echo "$tag"
}
# No dnf repo exists for these two: RPMs from the upstream GitHub releases
HANDY_VERSION=$(latest_version cjpais/Handy)
CRAFT_VERSION=$(latest_version storytold/craft-launcher)
# SoundCraft is part of the Craft suite. It ships as an RPM, not the launcher's Flatpak: the sandbox
# can't create the session's "Audio Files" folder (document portal) and its menu entry would mask this one.
SOUNDCRAFT_VERSION=$(latest_version storytold/soundcraft)

dnf5 install -y \
    liquidctl \
    torbrowser-launcher \
    "https://github.com/cjpais/Handy/releases/download/v${HANDY_VERSION}/Handy-${HANDY_VERSION}-1.x86_64.rpm" \
    "https://github.com/storytold/craft-launcher/releases/download/v${CRAFT_VERSION}/artcraft-launcher-${CRAFT_VERSION}-linux-x86_64.rpm" \
    "https://github.com/storytold/soundcraft/releases/download/v${SOUNDCRAFT_VERSION}/soundcraft-${SOUNDCRAFT_VERSION}-linux-x86_64.rpm"

# Phone link: KDE Connect instead of Bazzite's GSConnect. GSConnect's clipboard lives inside GNOME Shell,
# KDE Connect syncs it on any Wayland compositor (data-control) and starts from XDG autostart.
# Both bind 1716 with different identities: Nautilus' gsconnect plugin would wake the second one.
dnf5 remove -y gnome-shell-extension-gsconnect nautilus-gsconnect
dnf5 install -y kde-connect

# Windows VST3/CLAP plugins on Linux: yabridge bridges them through Wine. yabridge has no distro package or
# COPR and its last release is 5.1.1 (Nov 2024), so the version is pinned (latest_version can't parse its tags).
# Plugins live in a dedicated prefix (WINEPREFIX=~/.wine-audio), never shared with Heroic's game prefixes.
dnf5 install -y wine-core wine-pulseaudio
YABRIDGE_VERSION=5.1.1
yabridge=$(mktemp -d)
curl -fsSL "https://github.com/robbert-vdh/yabridge/releases/download/${YABRIDGE_VERSION}/yabridge-${YABRIDGE_VERSION}.tar.gz" \
    | tar xz -C "$yabridge"
# The chainloaders look in /usr/lib for libyabridge-*.so and in PATH for yabridge-host.exe (+ its .so) when
# $XDG_DATA_HOME/yabridge is missing, as in hosts that scan with a different environment (SoundCraft).
cp -a "$yabridge"/yabridge/lib*.so /usr/lib/
cp -a "$yabridge"/yabridge/yabridge-host* /usr/bin/
install -m 0755 "$yabridge"/yabridge/yabridgectl /usr/bin/yabridgectl
rm -rf "$yabridge"

# Venturi ships only as an AppImage: extract it at build time (no FUSE needed at runtime).
# The binary finds its bundled libs via RPATH $ORIGIN/../lib.
VENTURI_VERSION=$(latest_version VenturiVideo/Venturi)
venturi=$(mktemp -d)
curl -fsSL -o "$venturi/Venturi.AppImage" \
    "https://github.com/VenturiVideo/Venturi/releases/download/v${VENTURI_VERSION}/Venturi-x86_64.AppImage"
chmod +x "$venturi/Venturi.AppImage"
(cd "$venturi" && ./Venturi.AppImage --appimage-extract >/dev/null)
chmod -R u=rwX,go=rX "$venturi/squashfs-root"  # extracted dirs are 0700
mkdir -p /usr/lib/venturi
cp -a "$venturi/squashfs-root/usr/bin" "$venturi/squashfs-root/usr/lib" /usr/lib/venturi/
cp -a "$venturi/squashfs-root/usr/share"/. /usr/share/
ln -sf /usr/lib/venturi/bin/vv-app /usr/bin/vv-app
rm -r "$venturi"
update-mime-database /usr/share/mime

# Ollama (local LLMs): Fedora's package lags months behind. The release tarball is bin/ + lib/ollama/,
# the binary finds its runners via ../lib/ollama. CUDA runners (~1.3 GB) are useless on AMD: the 780M
# runs through Vulkan. Served by a user unit (system_files/usr/lib/systemd/user/ollama.service).
OLLAMA_VERSION=$(latest_version ollama/ollama)
curl -fsSL "https://github.com/ollama/ollama/releases/download/v${OLLAMA_VERSION}/ollama-linux-amd64.tar.zst" |
    tar --zstd -x -C /usr --exclude='lib/ollama/cuda_v*'
/usr/bin/ollama --version

# opencode (terminal coding agent): not in Fedora. The release tarball holds a single binary; /usr is
# read-only, so updates come with the daily build and not from its self-updater.
OPENCODE_VERSION=$(latest_version anomalyco/opencode)
curl -fsSL "https://github.com/anomalyco/opencode/releases/download/v${OPENCODE_VERSION}/opencode-linux-x64.tar.gz" |
    tar -xz -C /usr/bin --no-same-owner opencode
HOME=/tmp /usr/bin/opencode --version  # it writes logs and state to $HOME even here

# Odysseus (AI workspace) runs in rootless Podman: the quadlets are in system_files, the images are pulled at
# first launch. ChromaDB and SearXNG follow the versions upstream tests together; if the file can't be read,
# the pins in the repo stay.
odysseus=https://raw.githubusercontent.com/odysseus-dev/odysseus/main
units=/usr/share/containers/systemd/users
compose=$(curl -fsSL "$odysseus/docker-compose.yml" || true)
for image in chromadb/chroma searxng/searxng; do
    pin=$(grep -oP -m1 "image: \Kdocker\.io/$image:[\w.-]+@sha256:[0-9a-f]{64}$" <<< "$compose" || true)
    [[ -n $pin ]] || { echo "WARNING: no upstream pin for $image, keeping the one in the repo" >&2; continue; }
    sed -i "s|^Image=docker\.io/$image:.*|Image=$pin|" "$units"/odysseus-*.container
done
curl -fsSL --create-dirs -o /usr/share/icons/hicolor/512x512/apps/odysseus.png "$odysseus/static/icons/icon-512.png" ||
    echo "WARNING: no icon for Odysseus" >&2
# quadlet only logs a broken unit at login: fail here instead
QUADLET_UNIT_DIRS=$units /usr/lib/systemd/user-generators/podman-user-generator --user --dryrun >/dev/null

# Terra ships disabled in Bazzite: enable it only for this transaction (yazi is only there).
# uwsm runs the Hyprland session: it reaches graphical-session.target (Sunshine) and runs XDG autostart.
# Terra's regional caches can briefly serve repomd.xml and its .asc from different regenerations
# ("Bad PGP signature" on GitHub runners): retry until they match again.
for try in 1 2 3 4 5; do
    dnf5 install -y --enablerepo=terra coolercontrol uwsm yazi && break
    (( try < 5 )) || exit 1
    dnf5 clean metadata
    sleep 60
done

# Sunshine runs from LizardByte's COPR, not the Flatpak: the Flatpak sandbox hides the Wayland capture
# protocols, the RPM (cap_sys_admin) captures through KMS in any session.
# Hyprland, a secondary GDM session next to GNOME. Not in Fedora; sdegler's COPR tracks upstream releases.
# Quickshell (0.3+, for the dynamic island in chezmoi) from the danklinux COPR: Fedora's is 0.2.
# includepkgs keeps everything else on Fedora's builds.
cat > /etc/yum.repos.d/hyprland.repo <<'REPO'
[copr-sdegler-hyprland]
name=Copr sdegler/hyprland
baseurl=https://download.copr.fedorainfracloud.org/results/sdegler/hyprland/fedora-$releasever-$basearch/
enabled=1
gpgcheck=1
gpgkey=https://download.copr.fedorainfracloud.org/results/sdegler/hyprland/pubkey.gpg
includepkgs=hypr*,aquamarine,glaze,xdg-desktop-portal-hyprland,satty

[copr-avengemedia-danklinux]
name=Copr avengemedia/danklinux
baseurl=https://download.copr.fedorainfracloud.org/results/avengemedia/danklinux/fedora-$releasever-$basearch/
enabled=1
gpgcheck=1
gpgkey=https://download.copr.fedorainfracloud.org/results/avengemedia/danklinux/pubkey.gpg
includepkgs=quickshell,cpptrace

[copr-lizardbyte-stable]
name=Copr lizardbyte/stable
baseurl=https://download.copr.fedorainfracloud.org/results/lizardbyte/stable/fedora-$releasever-$basearch/
enabled=1
gpgcheck=1
gpgkey=https://download.copr.fedorainfracloud.org/results/lizardbyte/stable/pubkey.gpg
includepkgs=Sunshine
REPO
# Minimal session: the island (quickshell) is bar, notifications and OSD; fuzzel launches apps;
# hyprlock/hypridle lock, hyprpaper draws the wallpaper, hyprsunset is the night light (COPR). cava, playerctl,
# brightnessctl, jq feed the island; cliphist keeps the clipboard history, udiskie mounts USB drives, satty
# annotates screenshots (sdegler COPR), wf-recorder records the screen, system-config-printer shows print jobs (Fedora).
dnf5 install -y \
    hyprland hyprland-uwsm hyprland-guiutils xdg-desktop-portal-hyprland \
    hyprlock hypridle hyprpaper hyprpolkitagent hyprpicker quickshell \
    Sunshine fuzzel grim slurp wl-clipboard cliphist brightnessctl playerctl cava jq lazygit hyprsunset \
    udiskie satty wf-recorder system-config-printer
rm /etc/yum.repos.d/hyprland.repo
# The COPR can lag upstream by weeks: warn only, so the rest of the image keeps updating daily.
hypr_have=$(rpm -q --qf '%{VERSION}' hyprland)
hypr_latest=$(latest_version hyprwm/Hyprland)
[[ $hypr_have == "$hypr_latest" ]] || echo "WARNING: Hyprland $hypr_have from the COPR, upstream is at $hypr_latest" >&2

# PaperWM (GNOME extension): not packaged and its releases carry no zip. Tags follow GNOME's major
# version, so take the newest tag for the shell we ship. If GNOME moves ahead of PaperWM, warn and
# build without it rather than blocking the daily image. Same file set as upstream's `make release`.
shell_major=$(rpm -q --qf '%{VERSION}' gnome-shell); shell_major=${shell_major%%.*}
paperwm_tag=$(git ls-remote --tags --refs --sort=-v:refname https://github.com/paperwm/PaperWM "v${shell_major}.*" | head -1)
paperwm_tag=${paperwm_tag##*/}
if [[ -n $paperwm_tag ]]; then
    paperwm=$(mktemp -d)
    curl -fsSL "https://github.com/paperwm/PaperWM/archive/refs/tags/${paperwm_tag}.tar.gz" | tar -xz -C "$paperwm" --strip-components=1
    ext=/usr/share/gnome-shell/extensions/paperwm@paperwm.github.com
    mkdir -p "$ext"
    (cd "$paperwm" && cp -r ./*.js ./*.ui resources config schemas metadata.json stylesheet.css LICENSE "$ext/")
    glib-compile-schemas "$ext/schemas"
    rm -r "$paperwm"
else
    echo "WARNING: no PaperWM release for GNOME $shell_major yet, image built without it" >&2
fi

# Trivalent from secureblue; repo removed afterwards, the daily build keeps it updated
cat > /etc/yum.repos.d/secureblue.repo <<'REPO'
[secureblue]
name=secureblue
baseurl=https://repo.secureblue.dev
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://repo.secureblue.dev/secureblue.gpg
REPO
dnf5 install -y trivalent
rm /etc/yum.repos.d/secureblue.repo

### btop: already in Bazzite, but its menu entry ships Hidden=true. The Catppuccin theme is in system_files;
### the per-user default (color_theme) comes from chezmoi.
sed -i '/^Hidden=true/d' /usr/share/applications/btop.desktop
! grep -q '^Hidden' /usr/share/applications/btop.desktop

### Services

systemctl enable coolercontrold.service lactd.service tailscaled.service amdgpu-mclk-audiofix.service
systemctl --global enable ollama.service

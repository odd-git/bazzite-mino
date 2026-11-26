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

# Terra ships disabled in Bazzite: enable it only for this transaction.
# Terra's regional caches can briefly serve repomd.xml and its .asc from different regenerations
# ("Bad PGP signature" on GitHub runners): retry until they match again.
for try in 1 2 3 4 5; do
    dnf5 install -y --enablerepo=terra coolercontrol && break
    (( try < 5 )) || exit 1
    dnf5 clean metadata
    sleep 60
done

# Sunshine runs from LizardByte's COPR, not the Flatpak: the Flatpak sandbox hides the Wayland capture
# protocols, the RPM (cap_sys_admin) captures through KMS in any session.
cat > /etc/yum.repos.d/sunshine.repo <<'REPO'
[copr-lizardbyte-stable]
name=Copr lizardbyte/stable
baseurl=https://download.copr.fedorainfracloud.org/results/lizardbyte/stable/fedora-$releasever-$basearch/
enabled=1
gpgcheck=1
gpgkey=https://download.copr.fedorainfracloud.org/results/lizardbyte/stable/pubkey.gpg
includepkgs=Sunshine
REPO
dnf5 install -y Sunshine
rm /etc/yum.repos.d/sunshine.repo

# COSMIC from Fedora's own repos, a secondary GDM session next to GNOME.
# cosmic-session pulls in cosmic-greeter: GDM must stay the display manager.
dnf5 install -y cosmic-session
[[ $(readlink /etc/systemd/system/display-manager.service) == *gdm.service ]]
# System defaults, written after the install since the packages own these files.
# Fedora turns apply_theme_global on: COSMIC would then rewrite ~/.config/gtk-{3,4}.0, qt5ct/qt6ct and
# kdeglobals, overwriting GNOME's Rewaita theme. Wallpaper: the same one GNOME gets.
cosmic=/usr/share/cosmic
echo false > $cosmic/com.system76.CosmicTk/v1/apply_theme_global
sed -i 's|source: Path(".*")|source: Path("/usr/share/backgrounds/mino/wallpaper.png")|' $cosmic/com.system76.CosmicBackground/v1/all
grep -q 'mino/wallpaper.png' $cosmic/com.system76.CosmicBackground/v1/all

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

# The clock's host: Fedora CoreOS with the clock's display, remote access and boot splash (PLAN-host-image.md).

# The display, splash, remote access and console timeout live in files/; timeclock-standby brings the screen watcher and
# the standby screen.

# The screen watcher and the standby screen's files: timeclock-standby at an exact commit, so a build is reproducible
# and the cache follows the commit, not a branch name.
FROM docker.io/library/rust:1 AS standby
ARG STANDBY_REF=2d6e05ee3b962ca4134270b2a96f0e006e5cf851
RUN git init -q /s && git -C /s fetch -q --depth 1 https://github.com/AetherBreaker/timeclock-standby.git "$STANDBY_REF" \
  && git -C /s checkout -q FETCH_HEAD \
  # A ref before v0.4.0 would run the watcher's own updater beside timeclock-updater.
  && test ! -e /s/watcher/src/update.rs \
  && rustup target add x86_64-unknown-linux-musl \
  && cd /s/watcher && cargo build --release --locked --target x86_64-unknown-linux-musl

# The host updater: its tests run in the build, so a release can't ship with them failing.
FROM docker.io/library/rust:1 AS updater
COPY updater /u
RUN rustup target add x86_64-unknown-linux-musl && cd /u && cargo test --locked \
  && cargo build --release --locked --target x86_64-unknown-linux-musl

# The screen recorder: tested in the build like the updater, but a glibc build, since it loads the image's OpenH264 at
# run time and a static musl binary can't load a library. It uses the updater's crate by path, so both sit side by side.
# Pinned to Debian 13 (glibc 2.41): the binary needs a glibc no newer than the host's, and plain `rust:1` moves to each
# new Debian release on its own schedule.
FROM docker.io/library/rust:1-trixie AS recorder
COPY updater /src/updater
COPY recorder /src/recorder
RUN cd /src/recorder && cargo test --locked && cargo build --release --locked

FROM quay.io/fedora/fedora-coreos:stable
# Links the published package to this repository (and the repository's Actions to it).
LABEL org.opencontainers.image.source=https://github.com/AetherBreaker/timeclock-host

# The browsers are files/'s kiosk.py on WebKitGTK: cog 0.18's Wayland output needs an EGL call Mesa 26
# dropped (cog #738, #776). plymouth-plugin-label draws the splash's update message.
# The screen-sharing portal is pinned at 0.7.1 (Fedora 43's build), from before its ext-image-copy-capture path: 0.8
# exits mid-stream when RustDesk restarts its capture (xdg-desktop-portal-wlr #404; the fix, #405, isn't in 0.8.5).
# Back to Fedora's package once a release has it.
ARG XDPW_RPM=https://kojipkgs.fedoraproject.org/packages/xdg-desktop-portal-wlr/0.7.1/4.fc43/x86_64/xdg-desktop-portal-wlr-0.7.1-4.fc43.x86_64.rpm
# The base policy's file-context types, for the guard before `bootc container lint` below.
RUN grep -oE 'object_r:[a-z0-9_]+' /etc/selinux/targeted/contexts/files/file_contexts | sort -u > /tmp/fc-types.base \
  && curl -fsSL -o /tmp/xdpw.rpm "$XDPW_RPM" \
  && echo "5c3ba69e745c67e764fb5f8b6a204d064b9f153dfd4dc033c9d351568c2b43a3  /tmp/xdpw.rpm" | sha256sum -c - \
  && dnf -y --setopt=install_weak_deps=False install \
    sway sway-config-upstream swaybg mesa-dri-drivers webkitgtk6.0 gtk4 python3-gobject gobject-introspection python3-cairo \
    xdg-desktop-portal /tmp/xdpw.rpm pipewire wireplumber pipewire-gstreamer \
    plymouth plymouth-plugin-two-step plymouth-plugin-label plymouth-theme-spinner librsvg2-tools python3 perl-interpreter \
    dpkg avahi NetworkManager-wifi NetworkManager-config-connectivity-fedora wpa_supplicant \
    realtek-firmware iwlwifi-mvm-firmware iwlwifi-dvm-firmware mt7xxx-firmware atheros-firmware \
    docker-compose smartmontools gtk3 libxdo libXfixes alsa-lib libva gstreamer1-plugins-base dejavu-sans-fonts \
    # The screen recorder's encoder (the base's fedora-cisco-openh264 repo): named so the build fails if the base drops it.
    openh264 \
  && rpm -q xdg-desktop-portal-wlr | grep -q '^xdg-desktop-portal-wlr-0\.7\.1-' \
  # The recorder's bindings match OpenH264 2.6's ABI and it refuses any other version, so the build fails first.
  && rpm -q openh264 | grep -q '^openh264-2\.6\.' \
  # smartmontools-selinux (a rich dependency) adds a policy module with a new type, smartdwarn_script_t, that a host whose
  # loaded policy lacks it can't import (fsetxattr EINVAL, so every `bootc upgrade` fails); the base's smartmon module covers smartd.
  && rpm -e --nodeps smartmontools-selinux \
  && rm /tmp/xdpw.rpm && dnf clean all

# /opt and /usr/local are links into /var on this base, which updates never touch: the display's files (files/) go to
# /usr/libexec/timeclock (labelled as programs, so SELinux runs its scripts as an unconfined service), the standby
# screen's to /usr/libexec/timeclock-standby, and the watcher to /usr/bin, where timeclock-standby's units expect them.
COPY --from=standby /s/watcher/target/x86_64-unknown-linux-musl/release/timeclock-watcher /usr/bin/timeclock-watcher
COPY --from=updater /u/target/x86_64-unknown-linux-musl/release/timeclock-updater /usr/bin/timeclock-updater
COPY --from=recorder /src/recorder/target/release/timeclock-recorder /usr/bin/timeclock-recorder
COPY --from=standby /s /tmp/standby
RUN set -eu; cd /tmp/standby; S=/usr/libexec/timeclock-standby; install -d "$S"; \
  install -m 644 status/status.py status/standby.html status/standby.css status/fallback.html "$S"/; \
  install -m 755 display/standby.sh "$S"/; \
  install -m 644 systemd/*.service /usr/lib/systemd/system/; \
  install -d /etc/timeclock; install -m 644 config/watcher.conf config/standby.conf /etc/timeclock/; \
  cd /; rm -rf /tmp/standby

COPY files/ /

# The splash theme's spinner images; its .plymouth file is in files/.
RUN cp /usr/share/plymouth/themes/spinner/*.png /usr/share/plymouth/themes/timeclock/

# Build contexts from Windows arrive with every file executable: config files back to 644.
RUN set -eu; \
  find /usr/lib/systemd/system/timeclock-* /usr/lib/systemd/system/docker.service.d /usr/lib/tmpfiles.d \
    /usr/lib/systemd/user/timeclock-* /usr/lib/bootc/kargs.d /usr/lib/sysctl.d /usr/lib/modprobe.d /usr/lib/NetworkManager/conf.d /etc/ssh/sshd_config.d \
    /etc/ssh/ssh_config.d/40-coolify-tunnel.conf \
    /etc/coolify-tunnel /etc/timeclock/updater.conf /etc/timeclock/recorder.conf /etc/sway/config.d /usr/share/timeclock \
    /etc/pam.d/timeclock-display /etc/profile.d/timeclock-tmout.sh /etc/xdg/xdg-desktop-portal-wlr \
    /usr/lib/systemd/system/plymouth-reboot.service.d /usr/lib/systemd/system/sweetfiresupportdesk.service \
    /usr/lib/systemd/user/*.d/timeclock-* /usr/share/plymouth/themes/timeclock -type f -exec chmod 644 {} +; \
  chmod 700 /etc/coolify-tunnel; chmod 755 /usr/bin/coolify-tunnel-setup /usr/libexec/timeclock/*; \
  chmod 644 /usr/libexec/timeclock/sway.conf /usr/libexec/timeclock/clock-start.html

# bootc started by the host updater runs as install_t, so an update can label files with types the loaded policy lacks
# (the module says why). Each update's ostree deploy rebuilds the host's policy from the image's modules.
RUN semodule -n -i /usr/share/timeclock/selinux/timeclock-updater.cil && semodule -l | grep -qx timeclock-updater

# The logo: the splash's image, sway's background (sway.conf) and the standby page's start page (fallback.html).
RUN set -eu; logo=/usr/share/timeclock/branding/SFT-Logo-June-2022-color.svg; \
  rsvg-convert -h 140 "$logo" > /usr/share/plymouth/themes/timeclock/watermark.png; \
  install -m 644 "$logo" /usr/libexec/timeclock-standby/logo.svg; \
  plymouth-set-default-theme timeclock; \
  kver=$(ls /usr/lib/modules); img=/usr/lib/modules/$kver/initramfs.img; \
  lsinitrd -m "$img" | sed -n '/^dracut modules:/,/^=/p' | tr ' ' '\n' | sort > /tmp/before; \
  # dracut copies /root, a link to /var/roothome, which only exists on an installed system. The splash brings every
  # graphics driver along; AMD's and NVIDIA's (with their firmware) made it ~290 MB, past /boot's 384 MB beside the
  # rollback's. Clocks have Intel graphics. The size check fails the build before a clock can't install it: /boot
  # (367 MB usable) holds this release and the rollback, each its initramfs plus a ~19 MB kernel, beside ~11 MB of GRUB, so
  # two 150 MB initramfs leave ~18 MB spare (a ceiling of ~158 MB each).
  mkdir -p /var/roothome; \
  dracut -f --reproducible --omit-drivers "amdgpu radeon nouveau nvidia nvidia_drm nvidia_modeset" "$img" "$kver"; \
  rmdir /var/roothome; ls -la "$img"; [ "$(stat -c %s "$img")" -lt 150000000 ]; \
  lsinitrd -m "$img" | sed -n '/^dracut modules:/,/^=/p' | tr ' ' '\n' | sort > /tmp/after; \
  echo "initramfs modules lost:"; comm -23 /tmp/before /tmp/after; echo "gained:"; comm -13 /tmp/before /tmp/after; \
  # `set -e` ignores a negated pipeline, so the failure is explicit.
  if comm -23 /tmp/before /tmp/after | grep -q .; then echo "initramfs lost modules" >&2; exit 1; fi; rm /tmp/before /tmp/after

# The host's version: the release tag, stamped by publish.yml (`poe release`); "dev" for a build by hand. bootc status
# shows it (the image's version label), and os-release carries it for the app, which reads the host's os-release
# through a compose mount: IMAGE_ID, IMAGE_VERSION, and BUILD_ID, the build date, which tells weekly rebuilds apart.
ARG HOST_VERSION=dev
LABEL org.opencontainers.image.version=$HOST_VERSION
RUN set -eu; f=/usr/lib/os-release; sed -i '/^\(IMAGE_ID\|IMAGE_VERSION\|BUILD_ID\)=/d' "$f"; \
  printf 'IMAGE_ID=timeclock-host\nIMAGE_VERSION=%s\nBUILD_ID=%s\n' "$HOST_VERSION" "$(date -u +%F)" >> "$f"

# Coolify keeps its files in /data/coolify and the app's folder is /data/timeclock_system_files: /data is a link into
# /var. RustDesk's client stays out of this public image (its custom.txt holds the password): remote.sh unpacks it from
# the data folder into /var/lib/sweetfiresupportdesk, and these links give it its usual paths.
RUN set -eu; ln -s var/data /data; \
  ln -sf ../usr/share/zoneinfo/America/New_York /etc/localtime; \
  ln -s /var/lib/sweetfiresupportdesk/usr/share/sweetfiresupportdesk /usr/share/sweetfiresupportdesk; \
  ln -s /usr/share/sweetfiresupportdesk/sweetfiresupportdesk /usr/bin/sweetfiresupportdesk; \
  systemctl mask getty@tty1.service sleep.target suspend.target hibernate.target hybrid-sleep.target \
    zincati.service bootc-fetch-apply-updates.timer; \
  systemctl enable docker.service avahi-daemon.service timeclock-watcher.service timeclock-updater.service \
    timeclock-recorder.service timeclock-status.service \
    timeclock-display.service timeclock-standby.service timeclock-clock.service timeclock-remote.service \
    timeclock-tty1.service timeclock-update-splash.service sweetfiresupportdesk.service timeclock-grub-hidden.service \
    timeclock-coolify-network.service timeclock-boot-entries.service; \
  # smartmontools is here for smartctl only: smartd stays off (disabled, not masked, so it can be started by hand).
  systemctl disable smartd.service; \
  # ostree labels an update's files with the new image's policy, and the running host's kernel rejects a type its loaded
  # policy lacks: no file-context type may be new against the base.
  grep -oE 'object_r:[a-z0-9_]+' /etc/selinux/targeted/contexts/files/file_contexts | sort -u > /tmp/fc-types.after; \
  echo "file-context types gained:"; comm -13 /tmp/fc-types.base /tmp/fc-types.after; \
  if comm -13 /tmp/fc-types.base /tmp/fc-types.after | grep -q .; then echo "new SELinux file-context types" >&2; exit 1; fi; rm /tmp/fc-types.base /tmp/fc-types.after; \
  bootc container lint

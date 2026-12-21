# The bot: upstream Hermes Agent (pinned release image) + its own Linux desktop
# (Xvfb, Openbox, xterm, x11vnc, noVNC; Hermes's own pinned Chromium) in ONE
# container, so the agent's shell, files and browser are the same computer the
# owner watches.
#
# Upstream is NOT modified: nothing under /opt/hermes is patched or deleted,
# except one <style> block added to the Webapp's index.html (below).
# Everything we change lives in this directory (see ../UPSTREAM.md and
# ../SECURITY-NOTES.md):
#   - the build below: extra apt packages, the ddgs search package in Hermes's
#     venv, our user, entrypoint, supervisor, config renderer and Managed Scope;
#     the result is copied into a fresh image as one layer;
#   - /etc/hermes/config.yaml (managed-config.yaml): locks the agent cannot
#     change (no installs, updates, telemetry or calls home; sign-in by the
#     proxy's token only; self-learning first-party only);
#   - the bot's own ~/.hermes/config.yaml, written at every start by
#     render-config.py (model through the model proxy, web chat address, ...);
#   - the Webapp's sidebar without "Hermes Market" and "Connections"
#     (webapp-hide-entries.py: one style rule in its index.html).
#
# Upstream's s6 init is not used: its boot hook refuses any user but its own,
# and this image runs everything as uid 1000 under supervisord, as before.

# Hermes Agent v1.0.4 (nousresearch/hermes-agent:v1.0.4), multi-arch index
# digest; /opt/hermes/install-stamp.json: commit 3158e0779add..., dirty false,
# source ci (checked below). MIT licence, Nous Research. Written out here and in
# the image-id and labels below (no build argument: a different base must change
# all three, and the provenance check, in one reviewed commit).
FROM nousresearch/hermes-agent@sha256:d4d5a7ccb8970eb225a094b96e310c3ab72f7ce271d79e9c54e91b5e7bf2bd7b AS prep

USER root
WORKDIR /

# The audited upstream code, and nothing else: the build stops if the image's
# own provenance records say otherwise. The release version is install-stamp's
# baseVersion: /etc/hermes/image-provenance.json says "0.0.0" in the published
# v1.0.4 image (checked in a test room; its revision is the audited commit).
RUN python3 -I -c 'import json, sys; \
s = json.load(open("/opt/hermes/install-stamp.json")); \
p = json.load(open("/etc/hermes/image-provenance.json")); \
ok = str(s.get("commit", "")).startswith("3158e0779a") and s.get("dirty") is False and s.get("baseVersion") == "1.0.4" \
  and str(p.get("revision", "")).startswith("3158e0779a"); \
print("hermes", s.get("baseVersion"), "commit", str(s.get("commit"))[:12], "dirty", s.get("dirty"), "provenance revision", str(p.get("revision"))[:12]); \
sys.exit(0 if ok else "unexpected Hermes build: see the line above")'

# Desktop, supervisor, backups (age, curl) and a real tini. Debian trixie
# packages (the upstream base is debian:trixie). Upstream puts a shim at
# /usr/bin/tini that starts s6; it is removed first, so the package's tini is
# the one PID 1 runs. No apt chromium: Hermes ships a sha256-pinned Chromium
# (/etc/hermes/chromium-executable-path). fonts-noto-cjk: Chinese, Japanese
# and Korean pages render as boxes without it. NOTE: apt is not yet
# pinned to a snapshot date; a sealed release must pin it via snapshot.debian.org.
RUN rm -f /usr/bin/tini \
 && apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      xvfb x11vnc novnc python3-websockify openbox xterm x11-utils x11-xserver-utils xdotool \
      fonts-dejavu-core fonts-liberation fonts-noto-cjk supervisor procps less nano file \
      age curl ca-certificates tini \
 && rm -rf /var/lib/apt/lists/* \
 && tini --version && age --version && curl --version | head -1 \
 && test -x "$(cat /etc/hermes/chromium-executable-path)"

# pip, from its own wheel checked against a pinned sha256, used for the two
# installs below and not kept: the agent gets no package installer.
# (Plain shell variables, not ARGs: a build argument would show up in the
# environment check at the end of this stage.)
#
# 1. ddgs for Hermes's web_search (web.search_backend: ddgs): DuckDuckGo with no
#    key and no middleman. Hermes declares it as an extra (pyproject.toml
#    `ddgs = ["ddgs==9.16.0"]`) that its image leaves out. Installed into
#    Hermes's venv with its one missing dependency (primp; click and lxml are
#    already there), every file pinned by the sha256 in Hermes's own uv.lock
#    (hermes-requirements.txt), wheels only, no dependency resolution.
COPY --chown=root:root hermes-requirements.txt /tmp/hermes-requirements.txt
RUN pip_whl=/tmp/pip-26.3-py3-none-any.whl \
 && pip_sha=f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13 \
 && curl -fsSL --retry 3 -o "$pip_whl" https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl \
 && echo "$pip_sha  $pip_whl" | sha256sum -c - \
 && /opt/hermes/.venv/bin/python "$pip_whl/pip" install --no-cache-dir --disable-pip-version-check --no-input \
      --require-hashes --only-binary :all: --no-deps -r /tmp/hermes-requirements.txt \
 && rm -f "$pip_whl" /tmp/hermes-requirements.txt \
 && site="$(/opt/hermes/.venv/bin/python -I -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')" \
 && /opt/hermes/.venv/bin/python -I -m compileall -q -j 0 --invalidation-mode unchecked-hash "$site/ddgs" "$site/primp" \
 && /opt/hermes/.venv/bin/python -I -c 'import ddgs, primp, lxml, click; print("ddgs", ddgs.__version__)' \
 && ! /opt/hermes/.venv/bin/python -I -c 'import pip' 2>/dev/null

# 2. The chain tool's libraries (tools/taoq.py: read-only Bittensor reports, no
#    wallet, no keys). A virtual environment on Debian's own Python 3.13
#    (/usr/bin/python3, there for websockify; `python3` on PATH is Hermes's 3.14)
#    with async-substrate-interface and its four dependencies, every file pinned
#    by sha256 (tools/requirements.txt, made by `uv pip compile
#    --generate-hashes`), wheels only.
COPY --chown=root:root tools/requirements.txt /opt/fugal-bot/tools/requirements.txt
RUN pip_whl=/tmp/pip-26.3-py3-none-any.whl \
 && pip_sha=f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13 \
 && venv=/opt/fugal-bot/tools/venv \
 && /usr/bin/python3 -m venv --without-pip "$venv" \
 && curl -fsSL --retry 3 -o "$pip_whl" https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl \
 && echo "$pip_sha  $pip_whl" | sha256sum -c - \
 && "$venv/bin/python3" "$pip_whl/pip" install --no-cache-dir --disable-pip-version-check --no-input \
      --require-hashes --only-binary :all: --no-deps -r /opt/fugal-bot/tools/requirements.txt \
 && rm -f "$pip_whl" \
 && find "$venv" -path '*/scalecodec/*' -name '*.c' -delete \
 && "$venv/bin/python3" -m compileall -q -j 0 --invalidation-mode unchecked-hash "$venv/lib" \
 && "$venv/bin/python3" -I -c 'import sys, async_substrate_interface, scalecodec, websockets, xxhash; assert sys.version_info[:2] == (3, 13)' \
 && ! "$venv/bin/python3" -I -c 'import pip' 2>/dev/null

# The bot's user: uid/gid 1000 "node", home /home/node (the one persistent
# volume; the controller and the backup one-shot expect this owner). Hermes's
# own "hermes" user (uid 10000) stays and is never used.
RUN if getent passwd 1000 >/dev/null || getent group 1000 >/dev/null; then \
      echo "uid or gid 1000 is already taken in the upstream image" >&2; exit 1; \
    fi \
 && groupadd -g 1000 node \
 && useradd -u 1000 -g 1000 -d /home/node -s /bin/bash -M node \
 && install -d -o 1000 -g 1000 -m 0700 /home/node \
 && install -d -m 1777 /tmp/.X11-unix \
 && rm -rf /tmp/hermes-runtime /tmp/node-compile-cache /tmp/uv-*.lock

# Managed Scope: root-owned, read-only to the bot. config.yaml (locks) and .env
# (variables Hermes applies last, over the process environment and ~/.hermes/.env:
# no wildcard grants, config backend "file", write roots, no bundled skills).
COPY --chown=root:root managed-config.yaml /etc/hermes/config.yaml
COPY --chown=root:root managed.env /etc/hermes/.env
RUN chown -R root:root /etc/hermes \
 && chmod -R go-w /etc/hermes \
 && chmod 0755 /etc/hermes && chmod 0644 /etc/hermes/config.yaml /etc/hermes/.env

# The Webapp (the bundle the gateway serves on :9120, apps/desktop/dist-webapp; not
# hermes_cli/web_dist, the classic dashboard) without its "Hermes Market" and
# "Connections" sidebar entries: one <style> block in its index.html. The script stops
# the build if that file, its </head>, or the sidebar markup the selectors rely on is
# missing, so a Hermes bump that changes them is looked at, not shipped with the entries
# back. Cosmetic: the proxy refuses what those pages do. HERMES_WEBAPP_DIST (below)
# names this bundle, so Hermes serves it as it is and never rebuilds it or marks it out
# of date over the edit (a packaged bundle, H:hermes_cli/webapp.py).
COPY --chown=root:root webapp-hide-entries.py /tmp/webapp-hide-entries.py
RUN python3 -I /tmp/webapp-hide-entries.py /opt/hermes/apps/desktop/dist-webapp \
 && rm -f /tmp/webapp-hide-entries.py \
 && grep -q 'data-fugal-bot="hide-entries"' /opt/hermes/apps/desktop/dist-webapp/index.html

COPY --chown=root:root supervisord.conf /etc/fugal-bot/supervisord.conf
COPY --chown=root:root entrypoint.sh start-hermes.sh healthcheck.sh backup.sh restore.sh render-config.py report-delivery.py migrate-openclaw.py seed-workspace.mjs seed-history.json /opt/fugal-bot/
COPY --chown=root:root bin/ /opt/fugal-bot/bin/
COPY --chown=root:root seed/ /opt/fugal-bot/seed/
COPY --chown=root:root skills/ /opt/fugal-bot/skills/
COPY --chown=root:root tools/taoq.py /opt/fugal-bot/tools/taoq.py
COPY --chown=root:root openbox-autostart /etc/xdg/openbox/autostart
# Chrome for Testing's managed policy (the directory its binary names:
# /etc/opt/chrome_for_testing/policies), root-owned, read-only to the bot. Measured in the final
# Cathedral run with Hermes's launch flags plus ours: the --disable-features=DnsOverHttps switch
# does not stop DNS over HTTPS (open connections to 8.8.8.8, 8.8.4.4 and Cloudflare's DoH hosts),
# and Google as the default search engine keeps a connection to www.google.com open even on
# about:blank (/async/folae prefetch). With this policy, plus NetworkTimeServiceQuerying among the
# disabled features (bot/render-config.py), an open Chromium on about:blank reached no host at
# all. DuckDuckGo matches the bot's own web_search backend (ddgs).
COPY --chown=root:root chromium-policy.json /etc/opt/chrome_for_testing/policies/managed/fugal-bot.json
RUN chown -R root:root /etc/opt/chrome_for_testing \
 && chmod 0755 /etc/opt /etc/opt/chrome_for_testing /etc/opt/chrome_for_testing/policies /etc/opt/chrome_for_testing/policies/managed \
 && chmod 0644 /etc/opt/chrome_for_testing/policies/managed/fugal-bot.json \
 && python3 -I -c 'import json; p = json.load(open("/etc/opt/chrome_for_testing/policies/managed/fugal-bot.json")); assert p["DnsOverHttpsMode"] == "off", p' \
 && grep -a -q /etc/opt/chrome_for_testing/policies "$(cat /etc/hermes/chromium-executable-path)"
# The noVNC web root, root-owned (the agent may write /tmp, so it is not built there at start):
# Debian's noVNC, our landing page, and a link to the per-volume VNC password it reads.
# An empty, root-owned "bundle": Hermes copies no skills into ~/.hermes/skills.
COPY --chown=root:root novnc-index.html /tmp/novnc-index.html
RUN cp -r /usr/share/novnc /opt/fugal-bot/novnc-web \
 && install -m 0644 /tmp/novnc-index.html /opt/fugal-bot/novnc-web/index.html && rm -f /tmp/novnc-index.html \
 && ln -s /home/node/.vnc/password.txt /opt/fugal-bot/novnc-web/vnc-password \
 && chown -R root:root /opt/fugal-bot/novnc-web && chmod -R go-w,a+rX /opt/fugal-bot/novnc-web \
 && install -d -o root -g root -m 0755 /opt/fugal-bot/no-bundled-skills
RUN chmod 0755 /opt/fugal-bot /opt/fugal-bot/*.sh /opt/fugal-bot/bin /opt/fugal-bot/bin/* /opt/fugal-bot/seed \
      /etc/xdg/openbox/autostart /opt/fugal-bot/tools/taoq.py \
 && chmod 0644 /opt/fugal-bot/*.py /opt/fugal-bot/*.mjs /opt/fugal-bot/*.json /opt/fugal-bot/seed/* \
      /etc/fugal-bot/supervisord.conf /opt/fugal-bot/tools/requirements.txt \
 && find /opt/fugal-bot/skills -type d -exec chmod 0755 {} + && find /opt/fugal-bot/skills -type f -exec chmod 0644 {} + \
 && ln -sf /opt/fugal-bot/tools/taoq.py /usr/local/bin/taoq \
 && TAOQ_ENDPOINTS=ws://127.0.0.1:9 taoq --version

# As the bot's user: Hermes and its search package load, and nothing of the
# install (Hermes, its Managed Scope, our files) is writable by that user.
RUN setpriv --reuid=1000 --regid=1000 --clear-groups env HOME=/tmp/v HERMES_HOME=/tmp/v/.hermes \
      sh -c 'mkdir -p /tmp/v \
        && v="$(timeout 180 /opt/hermes/.venv/bin/hermes --version)" && printf "%s\n" "$v" \
        && printf "%s\n" "$v" | grep -q "v1\.0\.4" \
        && /opt/hermes/.venv/bin/python -I -c "import ddgs" \
        && w="$(find /opt/hermes /etc/hermes /opt/fugal-bot /etc/fugal-bot /usr/local/bin -writable ! -type l -print -quit 2>/dev/null)" \
        && if [ -n "$w" ]; then echo "writable by uid 1000: $w" >&2; exit 1; fi' \
 && rm -rf /tmp/v

# The upstream image's environment, written down for the check in the last
# stage. The second line stops the build if upstream sets a variable that the
# last stage does not know about. Build arguments of this stage show up in a
# RUN step's environment too when a value is passed (the images workflow
# passes GIT_REVISION and BUILD_DATE), so they are on the list of names that
# are not upstream's, as are the tracing variables (OTEL_*, BUILDKIT_*,
# TRACEPARENT, TRACESTATE) that the builder on a CI runner adds to every RUN
# step; anything else is printed before the build stops. HERMES_HOME and
# HERMES_WRITE_SAFE_ROOT are upstream's but replaced below: upstream's
# /opt/data would block every file write under /home/node.
RUN env | grep -E '^(PATH|PYTHONUNBUFFERED|PYTHONDONTWRITEBYTECODE|PLAYWRIGHT_BROWSERS_PATH|HERMES_RUNTIME_DIR|HERMES_PYTHON|CC|CXX|HERMES_WEB_DIST|HERMES_TUI_DIR|XDG_RUNTIME_DIR)=' | sort > /etc/fugal-bot/upstream-env \
 && extra="$(env | cut -d= -f1 | grep -v -E '^(PATH|PYTHONUNBUFFERED|PYTHONDONTWRITEBYTECODE|PLAYWRIGHT_BROWSERS_PATH|HERMES_RUNTIME_DIR|HERMES_PYTHON|CC|CXX|HERMES_WEB_DIST|HERMES_TUI_DIR|XDG_RUNTIME_DIR|HERMES_HOME|HERMES_WRITE_SAFE_ROOT|HOME|HOSTNAME|PWD|SHLVL|OLDPWD|_|GIT_REVISION|BUILD_DATE|SOURCE_DATE_EPOCH|DEBIAN_FRONTEND|OTEL_[A-Z0-9_]*|BUILDKIT_[A-Z0-9_]*|TRACEPARENT|TRACESTATE)$' || true)" \
 && if [ -n "$extra" ]; then echo "unexpected environment variables in the upstream image: $extra" >&2; exit 1; fi

# ---- the image -------------------------------------------------------------------
# The prepared file system as ONE layer. Deleting a file in a later layer of
# the same image only hides it: the layer below is still downloaded and
# unpacked. Copied into a fresh image, a host unpacks one layer instead of
# dozens (in a sandbox room unpacking the image is most of a pull). FROM
# scratch inherits nothing (also not upstream's VOLUME /opt/data), so
# everything the upstream image set is set again here: its environment
# (checked by the RUN below against the copy made above), the user, the labels.
FROM scratch
COPY --from=prep / /
ENV PATH=/opt/hermes/bin:/opt/hermes/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PLAYWRIGHT_BROWSERS_PATH=/opt/hermes/tools \
    HERMES_RUNTIME_DIR=/opt/hermes/tools \
    HERMES_PYTHON=/opt/hermes/.venv/bin/python \
    CC=gcc \
    CXX=g++ \
    HERMES_WEB_DIST=/opt/hermes/hermes_cli/web_dist \
    HERMES_TUI_DIR=/opt/hermes/ui-tui \
    XDG_RUNTIME_DIR=/tmp/hermes-runtime
RUN env | grep -E '^(PATH|PYTHONUNBUFFERED|PYTHONDONTWRITEBYTECODE|PLAYWRIGHT_BROWSERS_PATH|HERMES_RUNTIME_DIR|HERMES_PYTHON|CC|CXX|HERMES_WEB_DIST|HERMES_TUI_DIR|XDG_RUNTIME_DIR)=' | sort | diff - /etc/fugal-bot/upstream-env

# Everything the bot owns lives under /home/node, which is the ONE persistent
# volume (mounted by compose). Nothing secret is baked into this image.
# HERMES_WRITE_SAFE_ROOT: the agent's file tools may write under the bot's home
# and /tmp (upstream's /opt/data would block every write there).
# HERMES_BUNDLED_SKILLS: an empty directory, so Hermes syncs no writable copy of
# any skill into ~/.hermes/skills (ours is read in place from /opt/fugal-bot/skills,
# skills.external_dirs). /etc/hermes/.env pins the same values.
# HERMES_WEBAPP_DIST: the Webapp bundle with our style block, served as it is
# (also pinned in /etc/hermes/.env).
ENV HOME=/home/node \
    HERMES_HOME=/home/node/.hermes \
    HERMES_WRITE_SAFE_ROOT=/home/node:/tmp \
    HERMES_BUNDLED_SKILLS=/opt/fugal-bot/no-bundled-skills \
    HERMES_OPTIONAL_SKILLS=/opt/fugal-bot/no-bundled-skills \
    HERMES_WEBAPP_DIST=/opt/hermes/apps/desktop/dist-webapp \
    DISPLAY=:1 \
    TZ=UTC \
    DO_NOT_TRACK=1

# Labels last, so changing them never invalidates the slow layers above.
# The upstream image carries its own labels; replace them so they describe
# this image. Pass both when publishing, e.g.
#   --build-arg GIT_REVISION=$(git rev-parse HEAD) --build-arg BUILD_DATE=$(date -u +%FT%TZ)
ARG GIT_REVISION=unknown
ARG BUILD_DATE=unknown
# What this image is: the Hermes version and commit (from upstream's own
# install stamp), the base digest, our commit, and a hash of our own start
# files (a local build has no commit). A tiny layer of its own.
RUN { /opt/hermes/.venv/bin/python -I -c 'import json; s = json.load(open("/opt/hermes/install-stamp.json")); print("hermes", s["baseVersion"], s.get("commit") or "")'; \
      echo "base sha256:d4d5a7ccb8970eb225a094b96e310c3ab72f7ce271d79e9c54e91b5e7bf2bd7b"; \
      echo "revision ${GIT_REVISION}"; \
      echo "files $(cat /opt/fugal-bot/*.sh /opt/fugal-bot/*.py /etc/fugal-bot/supervisord.conf /etc/hermes/config.yaml /etc/hermes/.env | sha256sum | cut -c1-16)"; \
    } > /etc/fugal-bot/image-id \
 && chmod 0644 /etc/fugal-bot/image-id && cat /etc/fugal-bot/image-id
LABEL org.opencontainers.image.title="fugal-bot" \
      org.opencontainers.image.revision="${GIT_REVISION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.description="Fugal Bot: a Hermes Agent with its own Linux desktop, shell and Chromium (Hermes Agent v1.0.4 + desktop layers)" \
      org.opencontainers.image.source="https://github.com/fugal-ai/fugal-bot" \
      org.opencontainers.image.url="https://github.com/fugal-ai/fugal-bot" \
      org.opencontainers.image.documentation="https://github.com/fugal-ai/fugal-bot" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="1.0.4" \
      org.opencontainers.image.base.name="docker.io/nousresearch/hermes-agent:v1.0.4" \
      org.opencontainers.image.base.digest="sha256:d4d5a7ccb8970eb225a094b96e310c3ab72f7ce271d79e9c54e91b5e7bf2bd7b"

USER node
WORKDIR /home/node

# 9120 web chat (Hermes Webapp), 8642 agent API, 6080 noVNC. Only the proxy
# reaches them; none is published.
EXPOSE 9120 8642 6080
# A long start period: on a slow host (a sandbox room reading a freshly
# unpacked image) a start has taken up to 621 s. A check that passes inside
# the period still marks it healthy at once, so a fast host loses nothing.
HEALTHCHECK --interval=10s --timeout=8s --start-period=900s --retries=6 \
  CMD ["/opt/fugal-bot/healthcheck.sh"]

ENTRYPOINT ["/usr/bin/tini", "-s", "--", "/opt/fugal-bot/entrypoint.sh"]

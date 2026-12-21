# TEST ONLY: the browser for scripts/ui-check.mjs. The bot image already holds
# Node and Hermes's pinned Chromium (/etc/hermes/chromium-executable-path);
# this adds playwright-core, the version Hermes itself pins with that Chromium
# (H:pnpm-lock.yaml playwright-core@1.65.0; H:pm/lock.json chromium
# 1254+158.0.8127.88). One tarball, no dependencies, checked against the
# integrity hash in Hermes's lockfile before it is unpacked. Built and run only
# by scripts/smoke.sh and scripts/hosted-test.sh; never published.
ARG BOT_IMAGE=fugal-bot-bot:stage0
FROM ${BOT_IMAGE}
USER root
ARG PW_VERSION=1.65.0
ARG PW_SHA512=vNSKgH6YqtN7cdT/L334zo0a+YwkrpicyrHJlWWPIm/Q+Nn2SWInil01oT0mbu96U4GgoRtCYQD9CzJQgju+lA==
RUN set -eu; \
    cd /tmp; \
    curl -fsSL --retry 3 -o pw.tgz "https://registry.npmjs.org/playwright-core/-/playwright-core-${PW_VERSION}.tgz"; \
    got=$(python3 -I -c 'import base64,hashlib,sys;print(base64.b64encode(hashlib.sha512(open(sys.argv[1],"rb").read()).digest()).decode())' pw.tgz); \
    [ "$got" = "$PW_SHA512" ] || { echo "playwright-core: integrity mismatch"; exit 1; }; \
    mkdir -p /opt/ui-runner/node_modules/playwright-core; \
    tar -xzf pw.tgz -C /opt/ui-runner/node_modules/playwright-core --strip-components=1; \
    rm -f pw.tgz; \
    test -s "$(cat /etc/hermes/chromium-executable-path)"
USER node

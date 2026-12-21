"""Build time only (bot/Dockerfile): hide two entries of the Hermes Webapp's sidebar.

"Hermes Market" and "Connections" install and connect outside code; the proxy refuses what they
do (proxy/entrypoint.sh), so in Fugal Bot they only show errors. One <style> block goes into the
Webapp's index.html (an owner decision). It is cosmetic: the proxy's 403s are what enforce.

The Webapp is the bundle the gateway serves on :9120, /opt/hermes/apps/desktop/dist-webapp
(H:hermes_cli/webapp.py webapp_dist_dir, H:gateway/run_api.py), not hermes_cli/web_dist (that one
is the classic dashboard, which the bot does not run). The server reads index.html from disk on
every request and adds its bootstrap <script> before </head>; the page's CSP allows inline styles
(H:hermes_cli/webapp_page_policy.py: style-src 'self' 'unsafe-inline'). No .gz or .br copies.

The selectors use attributes the sidebar sets on its buttons
(H:apps/desktop/src/app/chat/sidebar/simplified-global-nav.tsx, RailButton and the `movable`
items), not hashed class names:
  - the rail:        <nav data-slot="global-nav">, rows are <button class="portal-nav-row">
  - Hermes Market:   aria-label="Hermes Market" (a fixed English string, not translated)
  - Connections:     data-nav-spot="capabilities" (its spotlight id; Hermes Market has no
                     data-nav-spot, every other row names its own area)
The build stops if index.html, its </head>, or any of those spellings in the bundle is missing:
an upstream change must be looked at, not shipped with the entries showing again.

  python3 -I webapp-hide-entries.py <dist-webapp dir> [<output file, default: its index.html>]
"""
import glob
import os
import re
import sys

MARK = 'data-fugal-bot="hide-entries"'
STYLE = (
    f"<style {MARK}>"
    "/* Fugal Bot: Hermes Market and Connections are not available here (the proxy refuses them). */"
    'nav[data-slot="global-nav"] button.portal-nav-row[aria-label="Hermes Market"],'
    'nav[data-slot="global-nav"] button.portal-nav-row[data-nav-spot="capabilities"]'
    "{display:none!important}</style>"
)
ANCHOR = "</head>"
Q = "[`\"']"  # the minifier's quotes
# What the selectors rely on, as the built JavaScript spells it.
NEEDLES = {
    "the rail is <nav data-slot=global-nav>": rf"{Q}global-nav{Q}",
    "rail rows: aria-label is the row's label, class portal-nav-row, then data-nav-spot":
        rf'"aria-label":[\w$]+,className:{Q}portal-nav-row{Q},[^{{}}]{{0,80}}"data-nav-spot":',
    "the Hermes Market row": rf"label:{Q}Hermes Market{Q},icon:{Q}plug{Q}",
    "the Connections row and its spot": rf"id:{Q}connections{Q},[^{{}}]{{0,200}}spot:{Q}capabilities{Q}",
}


def main(argv):
    if len(argv) not in (2, 3):
        sys.exit(__doc__.strip().splitlines()[-1].strip())
    dist = argv[1]
    out = argv[2] if len(argv) == 3 else os.path.join(dist, "index.html")
    index = os.path.join(dist, "index.html")
    if not os.path.isfile(index):
        sys.exit(f"webapp-hide-entries: {index} is missing: has the Webapp bundle moved?")
    with open(index, encoding="utf-8") as f:
        html = f.read()
    if MARK in html:
        sys.exit(f"webapp-hide-entries: {index} already has the style block")
    if html.count(ANCHOR) != 1:
        sys.exit(f"webapp-hide-entries: {index} has {html.count(ANCHOR)} {ANCHOR} (want exactly 1)")
    scripts = sorted(glob.glob(os.path.join(dist, "assets", "*.js")))
    if not scripts:
        sys.exit(f"webapp-hide-entries: no JavaScript under {dist}/assets")
    found = {name: False for name in NEEDLES}
    for path in scripts:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
        for name, pattern in NEEDLES.items():
            if not found[name] and re.search(pattern, text):
                found[name] = True
        if all(found.values()):
            break
    missing = [name for name, ok in found.items() if not ok]
    if missing:
        sys.exit("webapp-hide-entries: the Webapp's sidebar changed, check the selectors: not found: "
                 + "; ".join(missing))
    with open(out, "w", encoding="utf-8") as f:
        f.write(html.replace(ANCHOR, STYLE + ANCHOR, 1))
    print(f"webapp-hide-entries: style block added to {out}")


if __name__ == "__main__":
    main(sys.argv)

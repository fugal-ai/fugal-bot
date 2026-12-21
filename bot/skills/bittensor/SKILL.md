---
name: bittensor
description: How Bittensor works (subnets, alpha pools, emissions, staking, root, keys, pruning), what Fugal (SN70) is, its terms, and where to look things up.
---
# Bittensor reference

Use for "how does ... work", "what is ...", "why did ... change" and "where can I find ..." questions. Live figures still come only from `taoq`; these files explain them and never replace a reading.

Read only what the question needs, never a whole file:

- Mechanisms: `grep -n '^## ' ${HERMES_SKILL_DIR}/PRIMER.md` lists the sections; read one with `sed -n '/^## Staking/,/^## /p' ${HERMES_SKILL_DIR}/PRIMER.md` (after `^## ` put only the heading's first word: no quotes or apostrophes in the pattern). "Reading taoq's fields" says what each taoq figure means.
- A term: `grep -i -m3 '^- \*\*<term>' ${HERMES_SKILL_DIR}/GLOSSARY.md`.
- Fugal (SN70), Fugal Bot, and "what is subnet N": `cat ${HERMES_SKILL_DIR}/FUGAL.md` (short).
- Where to look (docs, repos, which source to trust): `sed -n '/^## Part 1/,/^## Part 2/p' ${HERMES_SKILL_DIR}/SOURCES.md`.
- What the news feed (`taoq news`, `taoq briefing`) covers and does not (asked "did anything happen on ..."): `sed -n '/^## The news feed/,/^## Part 1/p' ${HERMES_SKILL_DIR}/SOURCES.md`.

Answer in plain words, short, with the figure's meaning; say when something is marked "Not verified". No investment advice or price predictions.

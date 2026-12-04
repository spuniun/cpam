#!/usr/bin/env python3
"""Add seasons to "My shows: fully consumed" that fail only because of light viewers.

Maintainerr has no "watched at least N episodes" property, so my_shows.yml can't
ignore someone who sampled one episode. This finds seasons where section 0 passes
(Maintainerr's own /api/rules/test decides that) and every watcher who hasn't
finished saw fewer than MIN_EPISODES episodes, then adds them manually. Manual
entries survive rule runs and get the same 14-day countdown.

Needs PLEX_TOKEN (arrs/.env). --dry-run prints without adding.
"""
import json, os, sys, urllib.request
from collections import defaultdict

PLEX = "http://172.20.20.250:32400"
MAINTAINERR = "http://127.0.0.1:6246/api"
SECTION, RULE_GROUP, COLLECTION = 4, 2, 2
MIN_EPISODES = 2
ME = "spuniun"


def call(url, body=None, plex=False):
    headers = {"Accept": "application/json", "Content-Type": "application/json"}
    if plex:
        headers["X-Plex-Token"] = os.environ["PLEX_TOKEN"]
    req = urllib.request.Request(url, json.dumps(body).encode() if body else None, headers)
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.load(r)


def main():
    dry = "--dry-run" in sys.argv
    names = {a["id"]: a["name"] for a in call(f"{PLEX}/accounts", plex=True)["MediaContainer"]["Account"]}
    hist = call(f"{PLEX}/status/sessions/history/all?librarySectionID={SECTION}", plex=True)
    eps = defaultdict(lambda: defaultdict(set))  # season rk -> user -> episode rks
    titles = {}
    for h in hist["MediaContainer"].get("Metadata", []):
        if "ratingKey" not in h or "parentKey" not in h:
            continue  # episode no longer in the library
        season = h["parentKey"].rsplit("/", 1)[-1]
        eps[season][names.get(h["accountID"], str(h["accountID"]))].add(h["ratingKey"])
        titles[season] = f'{h.get("grandparentTitle")} S{h.get("parentIndex")}'

    in_coll = {m["mediaServerId"] for m in call(f"{MAINTAINERR}/collections/media/?collectionId={COLLECTION}")}

    for season, users in eps.items():
        if season in in_coll or ME not in users:
            continue
        if not any(len(e) < MIN_EPISODES for u, e in users.items() if u != ME):
            continue  # no light viewers: the rule alone already decides this one
        r = call(f"{MAINTAINERR}/rules/test", {"rulegroupId": RULE_GROUP, "mediaId": season})["result"][0]
        s0, s1 = r["sectionResults"][0], r["sectionResults"][1]
        if r["result"] or not s0["result"]:
            continue
        done = set(s1["ruleResults"][0]["firstValue"] or [])
        blockers = [u for u in s1["ruleResults"][0]["secondValue"] or [] if u not in done]
        if any(len(users.get(u, ())) >= MIN_EPISODES or u not in users for u in blockers):
            continue
        print(f'{"would add" if dry else "adding"}: {titles[season]} ({season}) ignoring {", ".join(blockers)}')
        if not dry:
            call(f"{MAINTAINERR}/collections/media/add",
                 {"action": 0, "mediaId": season, "collectionId": COLLECTION,
                  "context": {"id": season, "type": "season"}})


if __name__ == "__main__":
    main()

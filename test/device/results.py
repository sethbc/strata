#!/usr/bin/env python3
"""The device rig's result file: one row for every open item of the
hardware check (issue #6), from the verdicts the rig's runs recorded.

    python3 test/device/results.py <issue6.md> <verdicts.json> > RESULTS.md

An item's id is its section and its place among the section's items
("3.1" is section 3's first). A verdict is one of PASSED, FAILED, PROXY or
NOT DONE, with what was measured and the evidence's path; an item with
none reads NOT YET. See docs/notes/test-harness/device-rig.md.
"""
import argparse
import json
import re
import sys

VERDICTS = ("PASSED", "FAILED", "PROXY", "NOT DONE")
# a FAILED measured only on the CM3's stand-in (judge.UNDER_PROXY): its own
# column in the counts, never a failure of a real device
UNDER_PROXY = "FAILED under the proxy"
COLUMNS = ("PASSED", "FAILED", UNDER_PROXY, "PROXY", "NOT DONE")
UNRUN = "NOT YET"  # also a verdict a step may write, with the figures of a half done so far
SECTION = re.compile(r"^## (\d+)\. ")
ISSUE = re.compile(r"^#\d+$")  # a check outside #6 (a fix checked on the device), or a filed finding
ITEM = re.compile(r"^- \[( |x)\] (.*)$")


def open_items(text):
    """The issue's open items, in order: id, section, text."""
    items, section, place = [], None, 0
    for line in text.splitlines():
        heading = SECTION.match(line)
        if heading:
            section, place = int(heading.group(1)), 0
            continue
        item = ITEM.match(line)
        if item and section is not None:
            place += 1
            if item.group(1) == " ":
                items.append({"id": "%d.%d" % (section, place), "section": section, "text": item.group(2)})
    return items


def title_of(text):
    bold = re.match(r"^\*\*(.+?)\*\*", text)
    if bold:
        return bold.group(1).rstrip(":")
    return text if len(text) <= 90 else text[:87] + "..."


def cell(text):
    return str(text or "").replace("|", "\\|").replace("\n", " ")


def checked(items, verdicts):
    ids = {item["id"] for item in items}
    for key, value in verdicts.items():
        if key not in ids and not ISSUE.match(key):
            raise ValueError("a verdict for no open item: " + key)
        if value.get("verdict") not in VERDICTS + (UNRUN,):
            raise ValueError("item %s: the verdict must be one of %s, not %r" % (key, ", ".join(VERDICTS),
                                                                                  value.get("verdict")))


def proxy_only(entry):
    """Whether a FAILED was measured only on the CM3's stand-in: marked by
    the rig, or (a verdict written before the mark) its text opening so."""
    return entry.get("verdict") == "FAILED" and (entry.get("proxy_only") or
                                                (entry.get("what") or "").startswith("fails under the proxy"))


def column(entry):
    return UNDER_PROXY if proxy_only(entry) else entry.get("verdict", UNRUN)


def counts(items, verdicts):
    """{section: {column: count}}, NOT YET included (#6's items only); a
    FAILED under the proxy in its own column."""
    checked(items, {k: dict(v, what="", evidence="") for k, v in verdicts.items()})
    out = {}
    for item in items:
        entry = verdicts.get(item["id"], {})
        out.setdefault(item["section"], {name: 0 for name in COLUMNS + (UNRUN,)})[column(entry)] += 1
    return out


def shown(entry):
    """A verdict as RESULTS.md shows it: a hand override names its reason."""
    verdict = column(entry) if entry else UNRUN
    return "%s (override: %s)" % (verdict, entry["override"]) if entry.get("override") else verdict


def run_text(entry):
    """The run a verdict comes from, as its row shows it: the commit the
    device held and the date, or that the commit was not recorded."""
    if not entry:
        return ""
    if not entry.get("date"):
        return "commit and date not recorded"
    if entry.get("commit"):
        return "%s, %s" % (", ".join(c.strip()[:8] for c in entry["commit"].split(",")), entry["date"][:10])
    return "commit not recorded, %s %s" % ("evidence saved" if entry.get("dated_by") == "file" else "run",
                                           entry["date"][:10])


def commits_line(verdicts):
    """Which commits the rows come from, with how many rows each."""
    tally = {}
    for entry in verdicts.values():
        if entry.get("commit"):
            for commit in entry["commit"].split(","):
                tally[commit.strip()[:8]] = tally.get(commit.strip()[:8], 0) + 1
        else:
            key = "commit not recorded" if entry.get("date") else "commit and date not recorded"
            tally[key] = tally.get(key, 0) + 1
    parts = ["%s (%d row%s)" % (key, count, "" if count == 1 else "s") for key, count in sorted(tally.items())]
    return "The rows come from the device holding: " + "; ".join(parts) + "." if parts else ""


def render(items, verdicts, recurrences=None, notes=()):
    """RESULTS.md's text: the header's notes (how the run was made), the
    counts by section, a row for every item, a row for each check outside
    the issue (a verdict keyed `#<issue>`), and each recurrence of a filed
    finding ({"#<issue>": [{at, what, evidence}]})."""
    checked(items, verdicts)
    recurrences = recurrences or {}
    for key in recurrences:
        if not ISSUE.match(key):
            raise ValueError("a recurrence of no filed finding: " + key)
    lines = ["# The hardware check (#6) on the device rig", "",
             "Every open item of issue #6, with the rig's verdict: PASSED (measured, with the figure and the evidence),",
             "FAILED (a finding), FAILED under the proxy (a fault measured only on the CM3's stand-in, a Pi 4 at 600 MHz:",
             "counted apart, never a failure of a real device), PROXY (done by a stand-in: what stands in, what stays",
             "unproven), NOT DONE (only a named device, a hand or an eye can do it) or NOT YET (not run yet, or half done:",
             "its figures and what is owed). Written by `test/device/results.py`.", ""]
    lines += ["- " + note for note in notes] + ([""] if notes else [])
    if verdicts:
        lines += [commits_line(verdicts), ""]
    lines += ["| Section | " + " | ".join(COLUMNS + (UNRUN,)) + " |", "|---" * (len(COLUMNS) + 2) + "|"]
    for section, row in sorted(counts(items, verdicts).items()):
        lines.append("| %d | " % section + " | ".join(str(row[name]) for name in COLUMNS + (UNRUN,)) + " |")
    lines += ["", "| Item | Check | Verdict | What was measured or seen | Evidence | Run |", "|---|---|---|---|---|---|"]
    for item in items:
        entry = verdicts.get(item["id"], {})
        lines.append("| %s | %s | %s | %s | %s | %s |" % (item["id"], cell(title_of(item["text"])),
                                                        cell(shown(entry)), cell(entry.get("what")),
                                                        cell(entry.get("evidence")), cell(run_text(entry))))
    others = sorted(key for key in verdicts if ISSUE.match(key))
    if others:
        lines += ["", "## Checks outside #6", "", "| Issue | Verdict | What was measured or seen | Evidence | Run |",
                  "|---|---|---|---|---|"]
        for key in others:
            entry = verdicts[key]
            lines.append("| %s | %s | %s | %s | %s |" % (key, cell(shown(entry)), cell(entry.get("what")),
                                                       cell(entry.get("evidence")), cell(run_text(entry))))
    if recurrences:
        lines += ["", "## Recurrences of filed findings", "", "| Issue | Times seen by the rig |", "|---|---|"]
        lines += ["| %s | %d |" % (key, len(recurrences[key])) for key in sorted(recurrences)]
        lines += ["", "| Issue | When | What | Evidence |", "|---|---|---|---|"]
        for key in sorted(recurrences):
            for seen in recurrences[key]:
                evidence = seen.get("evidence") or ""
                if seen.get("unresolved_evidence"):
                    evidence += (" · " if evidence else "") + "File version unverified"
                lines.append("| %s | %s | %s | %s |" % (key, cell(seen.get("at")), cell(seen.get("what")),
                                                      cell(evidence)))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description="RESULTS.md from issue #6's text and the rig's verdicts.")
    parser.add_argument("issue")
    parser.add_argument("verdicts")
    args = parser.parse_args()
    with open(args.issue, encoding="utf-8") as handle:
        items = open_items(handle.read())
    with open(args.verdicts, encoding="utf-8") as handle:
        verdicts = json.load(handle)
    sys.stdout.write(render(items, verdicts))


if __name__ == "__main__":
    main()

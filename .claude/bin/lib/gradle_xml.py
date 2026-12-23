"""gradle_xml: totals and failures from Gradle's JUnit result XML, shared by repo-gate and test-run.

- parse(paths)   -> Result: counts over every <testsuite>, the failing test names and the text of
                    the first failure. A file that does not parse is counted in `unparseable`.
- excerpt(result) -> the "Failing tests: / First failure:" text ("" when nothing failed).
- as a script: `gradle_xml.py LIST EXCERPT` reads one XML path per line from LIST, prints
  "tests failures errors skipped unparseable" and writes the excerpt to EXCERPT (repo-gate).

Standard library only. local-implement stages this file into its sandbox image beside repo-gate.
"""

from __future__ import annotations

import sys
import xml.etree.ElementTree as ET
from typing import List, NamedTuple, Optional


class Result(NamedTuple):
    tests: int
    failures: int
    errors: int
    skipped: int
    unparseable: int
    names: List[str]
    first: Optional[str]


def _num(v) -> int:
    try:
        return int(v)
    except Exception:
        return 0


def parse(paths) -> Result:
    t = f = e = s = bad_files = 0
    names: List[str] = []
    first: Optional[str] = None
    for p in paths:
        try:
            root = ET.parse(p).getroot()
        except Exception:
            bad_files += 1
            continue
        suites = root.findall("testsuite") if root.tag == "testsuites" else [root]
        for su in suites:
            if su.tag != "testsuite":
                continue
            t += _num(su.get("tests"))
            f += _num(su.get("failures"))
            e += _num(su.get("errors"))
            s += _num(su.get("skipped"))
            for tc in su.iter("testcase"):
                bad = tc.find("failure")
                if bad is None:
                    bad = tc.find("error")
                if bad is not None:
                    names.append(
                        "%s.%s" % (tc.get("classname") or "", tc.get("name") or "")
                    )
                    if first is None:
                        first = (
                            (bad.get("message") or "") + "\n" + (bad.text or "")
                        ).strip()
    return Result(t, f, e, s, bad_files, names, first)


def excerpt(result: Result) -> str:
    if not result.names:
        return ""
    lines = ["Failing tests:"]
    lines += ["  - %s" % n for n in result.names[:15]]
    lines.append("First failure:")
    lines += ["  %s" % ln for ln in (result.first or "").splitlines()[:20]]
    return "\n".join(lines) + "\n"


def main(argv) -> None:
    lst, out = argv[1], argv[2]
    with open(lst) as fh:
        r = parse(fh.read().splitlines())
    print(r.tests, r.failures, r.errors, r.skipped, r.unparseable)
    with open(out, "w") as fh:
        fh.write(excerpt(r))


if __name__ == "__main__":
    main(sys.argv)

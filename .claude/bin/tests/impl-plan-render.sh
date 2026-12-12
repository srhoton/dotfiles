#!/bin/bash
#
# Tests for impl-plan-render. The input is a synthetic scored plan.json (made-up repos and
# ticket keys: widgets, gadgets, ZZ-<n>); the output page is checked as text and with a
# small HTML parser. Nothing here touches the network.
#
# Usage: bin/tests/impl-plan-render.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
RENDER="$HERE/../impl-plan-render"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $(printf '%s' "$2" | head -c 400)"; }
expect() { if printf '%s\n' "$2" | grep -Eq -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
reject() { if printf '%s\n' "$2" | grep -Eq -- "$3"; then bad "$1 (did not want /$3/)" "$2"; else ok "$1"; fi; }
has()    { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (wanted '$3')" "$2"; fi; }
lacks()  { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 (did not want '$3')" "$2"; else ok "$1"; fi; }
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2"; fi; }

# gen.py OUT [variant]: the fixture plan. It covers all four statuses, every chip kind, a
# stale step, open and resolved questions, warnings, and hostile strings in every text field.
cat > "$WORK/gen.py" <<'EOS'
import json, sys
variant = sys.argv[2] if len(sys.argv) > 2 else "full"
evil = '<script>alert(1)</script> "q" & <img src=x onerror=alert(2)>'
def step(i, status, **kw):
    d = {"id": i, "phase": "p1", "title": "Step " + i, "work": "Work for " + i, "plain": "Plain for " + i,
         "repos": [{"name": "widgets", "exists": True}], "status": status, "statusWhy": "why " + i}
    d.update(kw)
    return d
steps = [
    step("A1", "green", title="Done thing", tickets=["ZZ-1", "ZZ-2"], prs=["fullbay/widgets#11", "fullbay/widgets#12"],
         prStates={"fullbay/widgets#11": "MERGED", "fullbay/widgets#12": "MERGED"},
         work="First paragraph with `code <b>`.\n\nSecond paragraph.\n- item one\n- item <two>",
         statusNote="Note " + evil),
    step("A2", "yellow", title="PR out thing", prs=["fullbay/widgets#13", "fullbay/widgets#14"],
         prStates={"fullbay/widgets#13": "OPEN", "fullbay/widgets#14": "CLOSED"}, dependsOn=["A1"],
         prerequisites=["Prereq one", "Prereq `two`"], stale=True),
    step("B1", "orange", phase="p2", title="Gate thing",
         designGate={"required": True, "reason": "new mechanism touching durable state", "approved": None},
         repos=[{"name": "gizmos", "exists": False}, {"name": "acme/widgets", "exists": True}], dependsOn=["A2", "A1"]),
    step("B2", "orange", phase="p2", title="Approved gate", designGate={"required": True, "reason": "r", "approved": "2026-11-02"}),
    step("B3", "red", phase="p2", title="Not started thing", dependsOn=["B1"]),
    step("E1", "red", phase="p3", title=evil, work=evil, plain=evil, prerequisites=[evil], statusNote=evil,
         designGate={"required": False}, repos=[{"name": "widgets", "exists": True}]),
]
doc = {"plan": {"title": "Fixture <Plan> & \"co\"", "slug": "fixture", "source": {"kind": "tds", "ref": "domains/x/tds/y.md"},
                "summary": "Summary " + evil, "epics": ["ZZ-100"], "updatedAt": "2026-11-24",
                "decisions": [{"title": "Decision " + evil, "detail": "Detail `x` " + evil}]},
       "phases": [{"id": "p1", "title": "Phase one", "note": "note one"}, {"id": "p2", "title": "Phase two"},
                  {"id": "p3", "title": "Phase <three>"}, {"id": "p4", "title": "Empty phase"}],
       "steps": steps,
       "questions": [
           {"id": "q1", "question": "Open one? " + evil, "blocks": ["B1", "B3"], "owner": "Someone", "status": "open"},
           {"id": "q2", "question": "Resolved one?", "blocks": ["A1"], "status": "resolved", "answer": "Answer " + evil},
           {"id": "q3", "question": "Open two?", "blocks": [], "status": "open"}],
       "warnings": ["B3 is red but " + evil, "second warning"]}
if variant == "bare":
    doc["plan"] = {"title": "Bare", "slug": "bare", "source": {"kind": "session", "ref": ""}, "summary": "s"}
    doc["phases"] = [{"id": "p1", "title": "P"}]
    doc["steps"] = [step("A", "red")]
    doc["questions"] = []
    del doc["warnings"]
if variant == "wide":  # stacking in one lane and column, and an implied edge that spans columns
    doc["phases"] = [{"id": "p1", "title": "Phase one"}, {"id": "p2", "title": "Phase two"}]
    doc["steps"] = [
        step("R1", "green", title="A very long title that has to be cut short"),
        step("R2", "red"), step("R3", "yellow"),
        step("S1", "red", dependsOn=["R3"]), step("S2", "red", dependsOn=["R1"]),
        step("S3", "orange", phase="p2", dependsOn=["S1", "S2", "R3"]),
        step("U1", "red", phase="p2", dependsOn=["R2"], stale=True),
        step("W1", "red", phase="p2", dependsOn=["S3", "U1", "R2"])]
    doc["questions"] = [{"id": "q1", "question": "Q?", "blocks": ["S3"], "status": "open"}]
    doc["warnings"] = []
if variant == "nosteps":
    doc["steps"] = []
    doc["questions"] = []
    doc["warnings"] = []
if variant == "nostatus":
    del doc["steps"][0]["status"]
json.dump(doc, open(sys.argv[1], "w"), indent=2)
EOS

# check.py HTML: well-formed enough (tags balance), ids unique, every #anchor has a target.
cat > "$WORK/check.py" <<'EOS'
import sys
from html.parser import HTMLParser
VOID = {"meta", "link", "br", "img", "hr", "input"}
class P(HTMLParser):
    def __init__(self):
        super().__init__(); self.stack = []; self.ids = []; self.hrefs = []; self.errors = []
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if "id" in a: self.ids.append(a["id"])
        if a.get("href", "").startswith("#"): self.hrefs.append(a["href"][1:])
        if tag not in VOID: self.stack.append(tag)
    def handle_endtag(self, tag):
        if not self.stack or self.stack[-1] != tag: self.errors.append("unbalanced </%s> over %s" % (tag, self.stack[-3:]))
        else: self.stack.pop()
p = P(); p.feed(open(sys.argv[1]).read())
errs = p.errors + (["unclosed: %s" % p.stack] if p.stack else [])
dups = sorted({i for i in p.ids if p.ids.count(i) > 1})
if dups: errs.append("duplicate ids %s" % dups)
missing = sorted({h for h in p.hrefs if h not in p.ids})
if missing: errs.append("dangling anchors %s" % missing)
print("; ".join(errs) if errs else "clean")
EOS

render() {  # PLAN -> OUT (stdout), ERR (stderr), RC
  OUT=$("$RENDER" "$1" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}

python3 "$WORK/gen.py" "$WORK/plan.json"
render "$WORK/plan.json"
printf '%s' "$OUT" > "$WORK/index.html"
rc_is "renders a scored plan: exit 0" "$RC" 0
expect "stdout is a fragment that starts with <title>" "$OUT" '^<title>'
reject "no doctype, html, head or body tags (the publisher supplies them)" "$OUT" '<!doctype|</?(html|head|body)[ >]'
if [ "$(printf '%s' "$OUT" | grep -bo '</title>' | head -1 | cut -d: -f1)" -lt 8192 ] 2>/dev/null; then ok "<title> sits within the first 8KB"; else bad "<title> past 8KB" ""; fi
has "viewport-fit-sides meta" "$OUT" '<meta name="claude:viewport-fit-sides" content="cover">'
reject "no charset or viewport meta of its own" "$OUT" '<meta (charset|name="viewport")'
has "<title> is the plan title, escaped" "$OUT" '<title>Fixture &lt;Plan&gt; &amp; &quot;co&quot;</title>'
if [ "$(python3 "$WORK/check.py" "$WORK/index.html")" = clean ]; then ok "markup balances, ids are unique, every #anchor has a target"; else bad "markup check" "$(python3 "$WORK/check.py" "$WORK/index.html")"; fi
a=$("$RENDER" "$WORK/plan.json"); b=$("$RENDER" "$WORK/plan.json")
if [ "$a" = "$b" ]; then ok "rendering twice gives identical output"; else bad "non-deterministic output" ""; fi

# ---- no scripts, theme tokens --------------------------------------------------------
reject "no scripts" "$OUT" '<script'
reject "no external scripts or images" "$OUT" '(<img|<iframe| src=")'
if [ "$(printf '%s' "$OUT" | grep -o 'href="https\?://[^"]*"' | grep -vc -e 'github.com/' -e 'fullbay.atlassian.net/browse/' -e 'fonts.googleapis.com')" = 0 ]; then ok "external links are only GitHub, Jira and the fonts stylesheet"; else bad "unexpected external link" "$(printf '%s' "$OUT" | grep -o 'href="https\?://[^"]*"' | sort -u)"; fi
has "Google Fonts stylesheet" "$OUT" '<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Bricolage+Grotesque'
has "IBM Plex in the font stack" "$OUT" 'IBM+Plex+Sans'
expect "light tokens under :root" "$(printf '%s' "$OUT" | tr -d '\n')" ':root\{[^}]*--ok:#2f6f3a'
has "dark tokens behind prefers-color-scheme, unless forced light" "$OUT" '@media (prefers-color-scheme: dark){:root:not([data-theme="light"]){'
has "forced dark theme block" "$OUT" ':root[data-theme="dark"]{'
expect "explicit body background" "$OUT" 'body\{[^}]*background:var\(--bg\)'
expect "orange gate token in light and dark" "$(printf '%s' "$OUT" | grep -c -e '--gate:#b8500a' -e '--gate:#f4a259')" '^3$'
reject "the purple gate colour is gone" "$OUT" '(7a2e8f|d39be4)'

# ---- phone width --------------------------------------------------------------------------
expect "16px gutter on the wrapper" "$OUT" '\.wrap\{[^}]*padding-left:max\(16px'
expect "  both sides" "$OUT" '\.wrap\{[^}]*padding-right:max\(16px'
expect "  the gutters respect the safe area (left)" "$OUT" '\.wrap\{[^}]*padding-left:max\(16px,env\(safe-area-inset-left,0px\)\)'
expect "  the gutters respect the safe area (right)" "$OUT" '\.wrap\{[^}]*padding-right:max\(16px,env\(safe-area-inset-right,0px\)\)'
expect "  vertical padding is padding-block, not a shorthand that resets the gutters" "$OUT" '\.wrap\{[^}]*padding-block:40px 64px'
reject "  no padding shorthand on .wrap" "$OUT" '\.wrap\{([^}]*;)?padding:'
has "the step grid collapses to one column on a phone" "$OUT" '@media (max-width:560px){'
expect "  the step grid column can shrink (minmax(0,1fr))" "$OUT" '\.step\{grid-template-columns:minmax\(0,1fr\)\}'
expect "chips wrap long refs instead of overflowing" "$OUT" '\.chip\{[^}]*overflow-wrap:anywhere'
expect "code wraps" "$OUT" 'code\{[^}]*overflow-wrap:anywhere'
reject "no fixed-width table or min-width that forces a horizontal scroll" "$OUT" '(<table|min-width:[0-9]{3,}px)'
expect "the one svg (the graph) scrolls inside its own box instead of shrinking" "$(printf '%s' "$OUT" | tr -d '\n')" '\.graph\{[^}]*overflow-x:auto'
expect "  and is never squeezed to the page width" "$OUT" '\.graph svg\{[^}]*max-width:none'

# ---- status colours: every class, border + soft background + pill text -------------------
for c in green yellow orange red; do
  has "step class s-$c is used" "$OUT" "class=\"step s-$c\""
done
has "green maps to --ok" "$OUT" '.step.s-green{border-left:5px solid var(--ok);background:var(--ok-soft)}'
has "yellow maps to --pr" "$OUT" '.step.s-yellow{border-left:5px solid var(--pr);background:var(--pr-soft)}'
has "orange maps to --gate" "$OUT" '.step.s-orange{border-left:5px solid var(--gate);background:var(--gate-soft)}'
has "red maps to --risk" "$OUT" '.step.s-red{border-left:5px solid var(--risk);background:var(--risk-soft)}'
has "pill text colour for green" "$OUT" '.s-green .spill{color:var(--ok);border-color:var(--ok)}'
has "pill text colour for yellow" "$OUT" '.s-yellow .spill{color:var(--pr-ink);border-color:var(--pr)}'
has "pill text colour for orange" "$OUT" '.s-orange .spill{color:var(--gate);border-color:var(--gate)}'
has "pill text colour for red" "$OUT" '.s-red .spill{color:var(--risk);border-color:var(--risk)}'
has "the pill says it in words: Completed" "$OUT" '<span class="spill">Completed</span>'
has "  PR out" "$OUT" '<span class="spill">PR out</span>'
has "  Design gate" "$OUT" '<span class="spill">Design gate</span>'
has "  Not started" "$OUT" '<span class="spill">Not started</span>'
expect "count strip: n green · n yellow · n orange · n red" "$(printf '%s' "$OUT" | sed 's/<[^>]*>/ /g' | tr -s ' ')" '1 green *· *1 yellow *· *2 orange *· *2 red'
has "legend names all four" "$OUT" 'Orange: design gate'
expect "  green, yellow and red" "$OUT" 'Green: completed.*Yellow: PR out.*Red: not started'
has "a stale step gets a stale pill" "$OUT" '<span class="spill stale">stale</span>'
has "statusWhy is shown" "$OUT" '<p class="why">why A1</p>'

# ---- content ------------------------------------------------------------------------------
has "summary" "$OUT" 'Summary &lt;script&gt;alert(1)&lt;/script&gt;'
has "decisions section" "$OUT" '<h2>What is decided</h2>'
has "decision detail with inline code" "$OUT" 'Detail <code>x</code> '
has "epic chip links to Jira" "$OUT" '<a class="chip t" href="https://fullbay.atlassian.net/browse/ZZ-100">ZZ-100</a>'
has "ticket chip links to Jira" "$OUT" 'href="https://fullbay.atlassian.net/browse/ZZ-2">ZZ-2</a>'
has "PR chip links to GitHub with its state" "$OUT" '<a class="chip pr prs-merged" href="https://github.com/fullbay/widgets/pull/11">fullbay/widgets#11 · merged</a>'
has "  an open PR" "$OUT" 'class="chip pr prs-open" href="https://github.com/fullbay/widgets/pull/13">fullbay/widgets#13 · open</a>'
has "  a closed PR" "$OUT" 'class="chip pr prs-closed" href="https://github.com/fullbay/widgets/pull/14">fullbay/widgets#14 · closed</a>'
has "a new repo gets a new chip" "$OUT" '<span class="chip">gizmos</span> <span class="chip new">new</span>'
lacks "an existing repo does not" "$OUT" '<span class="chip">widgets</span> <span class="chip new">'
has "an owner-qualified repo name is shown as given" "$OUT" '<span class="chip">acme/widgets</span>'
has "Depends on links are anchors to the step" "$OUT" '<a class="chip dep" href="#step-A2">A2</a><a class="chip dep" href="#step-A1">A1</a>'
has "  and the target exists" "$OUT" 'id="step-A1"'
has "Prerequisites list" "$OUT" '<dt>Prerequisites</dt><dd><ul><li>Prereq one</li><li>Prereq <code>two</code></li></ul></dd>'
has "a required gate shows a chip, not approved" "$OUT" '<span class="chip gate">design gate not approved</span>'
has "  approved with its date" "$OUT" '<span class="chip gate">design gate approved 2026-11-02</span>'
has "  and its reason" "$OUT" 'new mechanism touching durable state (not approved)'
has "work: paragraphs and code" "$OUT" '<p>First paragraph with <code>code &lt;b&gt;</code>.</p><p>Second paragraph.</p><ul><li>item one</li><li>item &lt;two&gt;</li></ul>'
has "Work, Repos, Plain English labels" "$OUT" '<dt>Plain English</dt>'
has "phase progress counts only completed steps" "$OUT" '1 of 2 completed'
has "  a phase with none completed" "$OUT" '0 of 3 completed'
has "an empty phase says so" "$OUT" 'No steps in this phase.'
has "an open question blocks steps: the step links to it" "$OUT" '<dt>Blocked by</dt><dd><div class="chips"><a class="chip dep" href="#q-q1">q1</a>'

# ---- open questions -----------------------------------------------------------------------
has "Open questions section" "$OUT" '<h2>Open questions</h2>'
expect "open questions come before the resolved details" "$(printf '%s' "$OUT" | tr -d '\n')" 'Open one\?.*Open two\?.*<details><summary>Resolved \(1\)</summary>.*Resolved one\?'
has "an open question lists the steps it blocks" "$OUT" '<span class="owner">Blocks:</span><a class="chip dep" href="#step-B1">B1</a><a class="chip dep" href="#step-B3">B3</a>'
has "  and its owner" "$OUT" 'Owner: Someone'
has "a resolved question shows its answer, escaped" "$OUT" '<p><b>Answer:</b> Answer &lt;script&gt;'
expect "the resolved question is inside <details>" "$(printf '%s' "$OUT" | tr -d '\n')" '<details>.*Resolved one\?.*</details>'
lacks "an open question is not inside <details>" "$(printf '%s' "$OUT" | tr -d '\n' | sed 's/<details>.*<\/details>//')" 'Resolved one?'

# ---- warnings callout ---------------------------------------------------------------------
has "warnings are a callout" "$OUT" '<aside class="callout" role="note" aria-label="Warnings"><b>Warnings</b><ul><li>B3 is red but '
has "  every warning is listed" "$OUT" '<li>second warning</li>'

# ---- escaping -----------------------------------------------------------------------------
reject "no raw <script> from the plan" "$OUT" '<script'
reject "no raw <img> from the plan" "$OUT" '<img'
reject "no tag with an event-handler attribute can come out" "$OUT" '<[a-z][^>]* onerror='
has "hostile strings are escaped everywhere (title field)" "$OUT" '&lt;script&gt;alert(1)&lt;/script&gt; &quot;q&quot; &amp; &lt;img src=x onerror=alert(2)&gt;'
reject "the raw hostile string never appears" "$OUT" '<script>alert'
expect "the escaped hostile string appears in every text field (>= 12 times)" "$([ "$(printf '%s' "$OUT" | grep -o '&lt;script&gt;alert(1)' | wc -l)" -ge 12 ] && echo yes)" '^yes$'

# ---- development-flow graph ---------------------------------------------------------------
# graph.py HTML PLAN: parses the <svg> and recomputes the expected layout facts from the plan
# with its own (different) algorithms: longest path by relaxation and transitive reduction by
# searching for an alternative path. One "key: value" line per fact.
cat > "$WORK/graph.py" <<'EOS'
import json, re, sys
from html.parser import HTMLParser
html_text = open(sys.argv[1]).read()
plan = json.load(open(sys.argv[2]))

class P(HTMLParser):
    def __init__(self):
        super().__init__(); self.svg = 0; self.tags = []; self.nodes = {}; self.edges = []; self.lanes = []
        self.cur = None; self.text = None; self.root = None; self.markers = []; self.in_fig = False
        self.fig_pos = None; self.order = []
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "section": self.order.append("section")
        if tag == "h2": self.order.append("h2")
        if tag == "svg": self.svg += 1; self.root = a
        if not self.svg: return
        self.tags.append(tag)
        if tag == "a": self.cur = {"cls": a.get("class", ""), "href": a.get("href"), "step": a.get("data-step"),
                                   "col": int(a["data-col"]), "lane": int(a["data-lane"]), "texts": [], "title": ""}
        elif tag == "rect" and self.cur is not None:
            self.cur.update(x=int(a["x"]), y=int(a["y"]), w=int(a["width"]), h=int(a["height"]), dash=a.get("stroke-dasharray"))
        elif tag == "path" and "data-from" in a: self.edges.append(a)
        elif tag == "marker": self.markers.append(a.get("id"))
        elif tag == "g" and a.get("class") == "lane": self.lanes.append("")
        if tag in ("text", "title"): self.text = tag; self.buf = ""
    def handle_data(self, d):
        if self.text: self.buf += d
    def handle_endtag(self, tag):
        if tag == "svg": self.svg -= 1
        if not self.svg: return
        if tag in ("text", "title") and self.text:
            if self.cur is not None:
                if tag == "title": self.cur["title"] = self.buf
                else: self.cur["texts"].append(self.buf)
            elif tag == "text": self.lanes[-1] = self.buf
            self.text = None
        if tag == "a" and self.cur is not None: self.nodes[self.cur["step"]] = self.cur; self.cur = None

p = P(); p.feed(html_text)
steps = plan["steps"]
deps = {s["id"]: set(s.get("dependsOn", [])) for s in steps}
# expected columns: relax until stable
col = {i: 0 for i in deps}
for _ in range(len(deps) + 1):
    for i, ds in deps.items():
        for d in ds: col[i] = max(col[i], col[d] + 1)
edges = {(d, i) for i, ds in deps.items() for d in ds}
def alt_path(a, c):  # a path a -> ... -> c that does not use the direct edge
    seen, todo = set(), [x for (u, x) in edges if u == a and x != c]
    while todo:
        n = todo.pop()
        if n == c: return True
        if n in seen: continue
        seen.add(n); todo += [x for (u, x) in edges if u == n]
    return False
reduced = sorted("%s>%s" % e for e in edges if not alt_path(*e))
drawn = sorted("%s>%s" % (e["data-from"], e["data-to"]) for e in p.edges)
N = p.nodes
def out(k, v): print("%s: %s" % (k, v))
out("svg_count", len(re.findall(r"<svg\b", html_text)))
out("role", p.root.get("role") if p.root else None)
out("aria_label_len", len(p.root.get("aria-label", "")) if p.root else 0)
out("nodes", len(N))
out("one_link_per_step", sorted(N) == sorted(s["id"] for s in steps) and all(n["href"] == "#step-" + n["step"] for n in N.values()))
out("classes", " ".join("%s=%s" % (s["id"], N[s["id"]]["cls"]) for s in steps))
out("total_dep_edges", len(edges))
out("drawn_edges", len(drawn))
out("expected_edges", len(reduced))
out("edges_match", drawn == reduced)
out("edges_right", all(N[e["data-from"]]["col"] < N[e["data-to"]]["col"] for e in p.edges))
out("cols_match", all(N[i]["col"] == col[i] for i in N))
over = [(a, b) for a in N for b in N if a < b and N[a]["x"] < N[b]["x"] + N[b]["w"] and N[b]["x"] < N[a]["x"] + N[a]["w"]
        and N[a]["y"] < N[b]["y"] + N[b]["h"] and N[b]["y"] < N[a]["y"] + N[a]["h"]]
out("overlaps", over or 0)
vb = [int(float(v)) for v in p.root["viewbox"].split()]
out("inside_viewbox", all(n["x"] >= 0 and n["y"] >= 0 and n["x"] + n["w"] <= vb[2] and n["y"] + n["h"] <= vb[3] for n in N.values()))
out("size_attrs_match_viewbox", [int(p.root["width"]), int(p.root["height"])] == vb[2:])
ph_title = {ph["id"]: ph["title"] for ph in plan["phases"]}
want_lanes = [ph["title"] for ph in plan["phases"] if any(s["phase"] == ph["id"] for s in steps)]
out("lanes_ok", p.lanes == want_lanes)
lane_of = {s["id"]: want_lanes.index(ph_title[s["phase"]]) for s in steps}
out("node_lane_ok", all(N[i]["lane"] == lane_of[i] for i in N))
out("dashed", " ".join(sorted(i for i in N if N[i]["dash"])))
out("forbidden_tags", sorted({t for t in p.tags if t in ("script", "style", "foreignobject")}) or 0)
out("marker_ids", p.markers)
out("marker_used", ('url(#%s)' % p.markers[0]) in html_text and html_text.count('id="%s"' % p.markers[0]) == 1)
out("edge_geometry_ok", all(
    re.fullmatch(r"M%d,%d C[\d-]+,%d [\d-]+,%d %d,%d" % (N[e["data-from"]]["x"] + N[e["data-from"]]["w"], N[e["data-from"]]["y"] + 22,
                 N[e["data-from"]]["y"] + 22, N[e["data-to"]]["y"] + 22, N[e["data-to"]]["x"], N[e["data-to"]]["y"] + 22), e["d"])
    for e in p.edges))
for i in sys.argv[3:]:
    out("title[%s]" % i, repr(N[i]["title"]))
    out("text[%s]" % i, repr(N[i]["texts"]))
    out("y[%s]" % i, N[i]["y"])
    out("col[%s]" % i, N[i]["col"])
fig = html_text.find("<figure"); decided = html_text.find("What is decided"); head_end = html_text.find("</header>")
out("figure_between_header_and_decided", head_end < html_text.find("Development flow") < fig < html_text.find("<svg") < decided)
out("figcaption_after_graph", html_text.find("<figcaption") > html_text.find("</svg>"))
EOS

python3 "$WORK/graph.py" "$WORK/index.html" "$WORK/plan.json" E1 A1 > "$WORK/graph.txt"
G=$(cat "$WORK/graph.txt")
has "graph: a Development flow section with a <figure> and <figcaption>" "$OUT" '<section><h2>Development flow</h2><figure><div class="graph"><svg role="group" aria-label="'
expect "graph: exactly one svg" "$G" '^svg_count: 1$'
expect "  role=group (not img, which would hide the node links) with a real aria-label" "$G" '^role: group$'
expect "  aria-label is not empty" "$G" '^aria_label_len: [1-9][0-9]+$'
expect "graph: sits under the header and above What is decided, caption after the drawing" "$G" '^figure_between_header_and_decided: True$'
expect "  caption comes after the svg" "$G" '^figcaption_after_graph: True$'
expect "graph: one node per step" "$G" '^nodes: 6$'
expect "  each is a link to its step card" "$G" '^one_link_per_step: True$'
expect "  each carries its status class" "$G" '^classes: A1=gnode s-green A2=gnode s-yellow B1=gnode s-orange B2=gnode s-orange B3=gnode s-red E1=gnode s-red$'
expect "graph: the edge count is the reduced count (B1 -> A2, A1 with A2 -> A1 drops A1->B1)" "$G" '^drawn_edges: 3$'
expect "  that equals the independently computed reduction" "$G" '^expected_edges: 3$'
expect "  the plan lists 4 dependencies in all" "$G" '^total_dep_edges: 4$'
expect "  and the drawn edges are exactly the reduced ones" "$G" '^edges_match: True$'
expect "graph: every edge runs from a lower column to a higher one" "$G" '^edges_right: True$'
expect "  columns are the longest-path depth" "$G" '^cols_match: True$'
expect "graph: no two nodes overlap" "$G" '^overlaps: 0$'
expect "  all nodes are inside the viewBox" "$G" '^inside_viewbox: True$'
expect "  the width and height attributes are the viewBox size (natural size)" "$G" '^size_attrs_match_viewbox: True$'
expect "graph: one lane per non-empty phase, in phase order (the empty phase gets none)" "$G" '^lanes_ok: True$'
expect "  and each step sits in its phase's lane" "$G" '^node_lane_ok: True$'
expect "graph: edges leave a node's right edge and enter the next one's left edge" "$G" '^edge_geometry_ok: True$'
expect "graph: only the stale step is dashed" "$G" '^dashed: A2$'
expect "graph: no script, style or foreignObject inside the svg" "$G" '^forbidden_tags: 0$'
expect "graph: one arrowhead marker, defined once, with an id of its own" "$G" "^marker_ids: \\['graph-arrow'\\]$"
expect "  and it is the one the edges use" "$G" '^marker_used: True$'
has "graph: node text is a bold mono id and a title line" "$OUT" '<text class="nid" '
expect "graph: edges use currentColor and node colours come from the page variables" "$(printf '%s' "$OUT" | tr -d '\n')" '\.gedge\{[^}]*stroke:currentColor.*\.gnode\.s-green \.nbox\{fill:var\(--ok-soft\);stroke:var\(--ok\)\}.*\.gnode\.s-red \.nbox\{fill:var\(--risk-soft\);stroke:var\(--risk\)\}'
expect "graph: keyboard focus on a node is visible (focus-visible rule on .gnode, drawn on the box)" "$(printf '%s' "$OUT" | tr -d '\n')" '\.gnode:focus-visible\{outline:none\}\.gnode:focus-visible \.nbox\{stroke:var\(--accent\);stroke-width:3\}'
expect "  and no role=img remains anywhere in the page" "$(printf '%s' "$OUT" | grep -c 'role="img"' || true)" '^0$'
expect "  text stays between 11 and 13px" "$(printf '%s' "$OUT" | grep -oE '\.(nid|nttl|lane-label)\{[^}]*\}' | grep -oE '[0-9]+px' | tr '\n' ' ')" '^(1[123]px )+$'
has "graph: the caption says implied dependencies are omitted" "$OUT" 'Implied (transitive) dependencies are omitted here'
expect "  and has a four-colour key" "$(python3 - "$WORK/index.html" <<'EOF'
import re, sys
t = open(sys.argv[1]).read()
cap = t[t.find("<figcaption"):t.find("</figcaption>")]
print(" ".join(re.findall(r'class="sw (s-\w+)"', cap)))
EOF
)" '^s-green s-yellow s-orange s-red$'
expect "  and says what the colours and clicks mean" "$OUT" 'Colour is status;.*click a step to jump to its card'

# Hostile strings in a node: escaped in <text> and in <title>, never raw.
expect "graph: a hostile title reads back as plain text in <title> (full)" "$G" "^title\\[E1\\]: .*<script>alert\\(1\\)</script> \"q\" & <img src=x onerror=alert\\(2\\)>"
expect "  and as a cut-down plain string in <text>" "$G" "^text\\[E1\\]: \\['E1', '<script>alert\\(1\\)</scrip…'\\]$"
has "  the raw page carries it escaped in <text>" "$OUT" '<text class="nttl" x="'
has "  escaped in <title>" "$OUT" '<title>E1: &lt;script&gt;alert(1)&lt;/script&gt; &quot;q&quot; &amp; &lt;img src=x onerror=alert(2)&gt;'
python3 - "$WORK/index.html" > "$WORK/svg.txt" <<'EOF'
import sys
t = open(sys.argv[1]).read()
print(t[t.find("<svg"):t.find("</svg>")])
EOF
reject "  no raw script, img, style or foreignObject tag in the svg source" "$(cat "$WORK/svg.txt")" '<(script|img|style|foreignObject)'
reject "  no event-handler attribute in the svg source" "$(cat "$WORK/svg.txt")" '<[a-z][^>]* on[a-z]+='
has "graph: the status label and statusWhy are in the tooltip" "$OUT" '<title>A1: Done thing
Completed
why A1</title>'

# A second fixture: stacking in one lane and column, barycentre ordering, an implied edge
# that spans columns (R3 -> S3 beside R3 -> S1 -> S3), a long title.
python3 "$WORK/gen.py" "$WORK/wide.json" wide
render "$WORK/wide.json"
printf '%s' "$OUT" > "$WORK/wide.html"
rc_is "wide plan renders: exit 0" "$RC" 0
python3 "$WORK/graph.py" "$WORK/wide.html" "$WORK/wide.json" R1 R3 S1 S2 U1 > "$WORK/wide.txt"
W=$(cat "$WORK/wide.txt")
expect "wide: reduced edge set matches" "$W" '^edges_match: True$'
expect "  8 steps, 9 listed dependencies, 7 drawn (R3->S3 and R2->W1 are implied)" "$(printf '%s\n' "$W" | grep -E '^(nodes|total_dep_edges|drawn_edges):' | tr '\n' ' ')" '^nodes: 8 total_dep_edges: 9 drawn_edges: 7 $'
expect "  columns, rights, overlaps" "$(printf '%s\n' "$W" | grep -E '^(cols_match|edges_right|overlaps|inside_viewbox):' | tr '\n' ' ')" '^edges_right: True cols_match: True overlaps: 0 inside_viewbox: True $'
expect "  stacked roots in one lane and column get different rows" "$(printf '%s\n' "$W" | grep -E '^y\[(R1|R3)\]:' | sort -u | wc -l | tr -d ' ')" '^2$'
expect "  the stack is ordered by dependency position, not plan order: S2 (dep R1) above S1 (dep R3)" "$(python3 - "$WORK/wide.txt" <<'EOF'
import re, sys
y = dict(re.findall(r"^y\[(\w+)\]: (\d+)$", open(sys.argv[1]).read(), re.M))
print("above" if int(y["S2"]) < int(y["S1"]) else "below")
EOF
)" '^above$'
expect "  the stale step is the only dashed one" "$W" '^dashed: U1$'
expect "  a long title is cut with an ellipsis" "$W" "text\\[R1\\]: \\['R1', 'A very long title that…'\\]"
has "  the full long title is in the tooltip" "$W" 'A very long title that has to be cut short'
if [ "$(python3 "$WORK/check.py" "$WORK/wide.html")" = clean ]; then ok "  markup balances and every anchor has a target"; else bad "wide markup check" "$(python3 "$WORK/check.py" "$WORK/wide.html")"; fi

# Determinism and the empty plan.
python3 "$WORK/gen.py" "$WORK/wide2.json" wide
if [ "$("$RENDER" "$WORK/wide.json")" = "$("$RENDER" "$WORK/wide2.json")" ]; then ok "graph: two renders of the same plan are byte-identical"; else bad "graph output differs between renders" ""; fi
python3 "$WORK/gen.py" "$WORK/nosteps.json" nosteps
render "$WORK/nosteps.json"
rc_is "a plan with no steps renders: exit 0" "$RC" 0
lacks "  and has no Development flow section" "$OUT" 'Development flow'
lacks "  and no svg" "$OUT" '<svg'
has "  but still has the rest" "$OUT" '<h2>Where it stands</h2>'
python3 "$WORK/gen.py" "$WORK/bare.json" bare
render "$WORK/bare.json"
has "a one-step plan with no dependsOn still draws its node" "$OUT" 'data-step="A" data-col="0" data-lane="0"'

# ---- bare plan and failures ---------------------------------------------------------------
python3 "$WORK/gen.py" "$WORK/bare.json" bare
render "$WORK/bare.json"
rc_is "a minimal plan renders: exit 0" "$RC" 0
has "  no decisions section" "$OUT" '<section><h2>Where it stands</h2>'
lacks "  and no decisions heading" "$OUT" 'What is decided'
lacks "  no warnings callout" "$OUT" 'class="callout"'
has "  no open questions says so" "$OUT" '<p>No open questions.</p>'
lacks "  no resolved details" "$OUT" '<details>'

python3 "$WORK/gen.py" "$WORK/nostatus.json" nostatus
render "$WORK/nostatus.json"
rc_is "a step with no status: exit 2" "$RC" 2
has "  names the field and the fix" "$ERR" 'steps[0].status: is missing; run impl-plan-status --write first'
if [ -z "$OUT" ]; then ok "  prints no page"; else bad "  printed a page" "$OUT"; fi

python3 - "$WORK/plan.json" "$WORK/cycle.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1])); d["steps"][0]["dependsOn"] = ["A2"]; json.dump(d, open(sys.argv[2], "w"))
EOF
render "$WORK/cycle.json"
rc_is "an invalid plan (cycle): exit 2" "$RC" 2
has "  uses the shared validator" "$ERR" 'dependency cycle'
python3 - "$WORK/plan.json" "$WORK/nested.json" "$WORK/dup.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1])); d["questions"][0]["blocks"] = [["B1"]]; json.dump(d, open(sys.argv[2], "w"))
d["questions"][0]["blocks"] = ["B1", "B1"]; json.dump(d, open(sys.argv[3], "w"))
EOF
render "$WORK/nested.json"
rc_is "a question block that is a nested list: exit 2, not a TypeError" "$RC" 2
has "  names the field" "$ERR" 'questions[0].blocks[0]: must be a string'
reject "  no traceback" "$ERR" 'Traceback'
render "$WORK/dup.json"
rc_is "a question blocking the same step twice: exit 2" "$RC" 2
has "  names the field" "$ERR" 'questions[0].blocks: has duplicate entries'
echo '{nope' > "$WORK/junk.json"
render "$WORK/junk.json"
rc_is "invalid JSON: exit 2" "$RC" 2
render "$WORK/missing.json"
rc_is "a missing file: exit 2" "$RC" 2
reject "  no traceback" "$ERR" 'Traceback'
OUT=$("$RENDER" 2>&1); RC=$?
rc_is "no arguments: usage, exit 2" "$RC" 2
# --out PATH: the page goes to the file (through a temp file and a rename), stdout stays empty
OUTF="$WORK/outdir/page.html"; mkdir -p "$WORK/outdir"
"$RENDER" "$WORK/plan.json" > "$WORK/stdout.html" 2>/dev/null   # raw stdout (the $(...) captures above drop the trailing newline)
OUT=$("$RENDER" "$WORK/plan.json" --out "$OUTF" 2>"$WORK/err.txt"); RC=$?; ERR=$(cat "$WORK/err.txt")
rc_is "--out: exit 0" "$RC" 0
if [ -z "$OUT" ]; then ok "  --out prints nothing on stdout"; else bad "  --out printed on stdout" "$OUT"; fi
if cmp -s "$OUTF" "$WORK/stdout.html"; then ok "  the file is byte-identical to the stdout rendering"; else bad "  the file differs from the stdout rendering" "$(head -c 200 "$OUTF")"; fi
if [ -z "$(find "$WORK/outdir" -name '.impl-plan-render.*')" ]; then ok "  no temp file left behind"; else bad "  temp file left behind" "$(ls -A "$WORK/outdir")"; fi
case "$(stat -f %Lp "$OUTF" 2>/dev/null || stat -c %a "$OUTF")" in 6[0-9][0-9]) ok "  the file is not an unreadable 0600 temp file (mode follows the umask)" ;; *) bad "  odd mode" "$(stat -f %Lp "$OUTF" 2>/dev/null)" ;; esac
OUT=$("$RENDER" --out "$OUTF" "$WORK/plan.json" 2>"$WORK/err.txt"); RC=$?
rc_is "--out before the plan: exit 0" "$RC" 0
OUT=$("$RENDER" "$WORK/plan.json" --out="$WORK/outdir/eq.html" 2>"$WORK/err.txt"); RC=$?
rc_is "--out=PATH: exit 0" "$RC" 0
if cmp -s "$WORK/outdir/eq.html" "$WORK/stdout.html"; then ok "  --out=PATH wrote the page"; else bad "  --out=PATH page differs" ""; fi
# a replace is whole: an existing file is overwritten, and a failed render leaves it alone
printf 'OLD PAGE' > "$OUTF"
render "$WORK/nostatus.json"
OUT=$("$RENDER" "$WORK/nostatus.json" --out "$OUTF" 2>"$WORK/err.txt"); RC=$?; ERR=$(cat "$WORK/err.txt")
rc_is "--out with an unscored plan: exit 2" "$RC" 2
has "  names the field" "$ERR" 'steps[0].status: is missing'
if [ "$(cat "$OUTF")" = "OLD PAGE" ]; then ok "  the old file is left alone"; else bad "  the old file was changed" "$(head -c 100 "$OUTF")"; fi
OUT=$("$RENDER" "$WORK/plan.json" --out "$OUTF" 2>"$WORK/err.txt"); RC=$?
if cmp -s "$OUTF" "$WORK/stdout.html"; then ok "  an existing file is replaced by the new page"; else bad "  existing file not replaced" "$(head -c 100 "$OUTF")"; fi
OUT=$("$RENDER" "$WORK/plan.json" --out "$WORK/no-such-dir/p.html" 2>"$WORK/err.txt"); RC=$?; ERR=$(cat "$WORK/err.txt")
rc_is "--out into a missing directory: exit 1" "$RC" 1
has "  says it could not write" "$ERR" "cannot write $WORK/no-such-dir/p.html"
reject "  no traceback" "$ERR" 'Traceback'
# --out the plan itself (directly, by a different spelling, or through a symlink) is refused and the plan survives
cp "$WORK/plan.json" "$WORK/self.json"; ln -sf "$WORK/self.json" "$WORK/self-link.json"
for selfout in "$WORK/self.json" "$WORK/outdir/../self.json" "$WORK/self-link.json"; do
  OUT=$("$RENDER" "$WORK/self.json" --out "$selfout" 2>"$WORK/err.txt"); RC=$?; ERR=$(cat "$WORK/err.txt")
  rc_is "--out the plan itself [$selfout]: exit 2" "$RC" 2
  has "  says it would overwrite the plan" "$ERR" "would overwrite the plan itself"
  if cmp -s "$WORK/self.json" "$WORK/plan.json"; then ok "  the plan is untouched"; else bad "  the plan was overwritten" "$(head -c 100 "$WORK/self.json")"; fi
done
for badargs in "--out" "--out $WORK/x.html" "$WORK/plan.json --out" "$WORK/plan.json --out a --out b" "$WORK/plan.json $WORK/plan.json --out a"; do
  # shellcheck disable=SC2086  # the words are split on purpose
  OUT=$("$RENDER" $badargs 2>"$WORK/err.txt"); RC=$?
  rc_is "bad --out usage [$badargs]: exit 2" "$RC" 2
done
if [ ! -e "$WORK/x.html" ]; then ok "  a usage error writes nothing"; else bad "  a usage error wrote a file" ""; fi
if ls "$HERE"/../__pycache__ >/dev/null 2>&1; then bad "importing the validator left bytecode in bin/" "$(ls "$HERE"/../__pycache__)"; else ok "importing the validator leaves no bytecode in bin/"; fi

echo
echo "impl-plan-render: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

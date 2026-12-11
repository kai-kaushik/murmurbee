"""M15: reads what the speaker probe saw during a call (app/Sources/MurmurBee/SpeakerProbe.swift) and answers:

  1. Can the window be read at all, and what does a look cost?
  2. Are the people's names in it, and for how much of the call?
  3. Does anything in it change when somebody speaks? Every label and every class that came and went is scored against
     the call audio having sound, and against the transcript's other speakers once the meeting has been transcribed.

  python3 scripts/meetings/speaker_probe.py <meeting id or .jsonl> [--names]

Names are shown as "name 1", "name 2" unless you pass --names. The probe's files hold other people's names: they stay in
~/Library/Application Support/MurmurBee/speaker-probe and are never committed.
"""
import json, math, re, sqlite3, statistics, sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path.home() / "Library/Application Support/MurmurBee"
# Words that start with a capital in a call window and aren't anybody's name.
NOT_NAMES = set("""mute unmute leave chat people participants share screen stop start record more view raise hand reactions
camera microphone mic video audio settings meeting call calls huddle zoom slack meet google teams microsoft present presenting
now pin unpin spotlight invite add everyone host you me options details activities captions send a an the in on off turn open close
show hide minimize maximize fullscreen full layout gallery speaker speaking security apps notes end join back next
ok cancel done copy link info help home whiteboard breakout rooms polls effects backgrounds window menu button this your my for
to and of with no not new all other others device devices good signal network connection""".split())
NAME = re.compile(r"^[^\W\d_][\w'’.\-]*( [^\W\d_][\w'’.\-]*){0,3}$")
YOU = re.compile(r"\((you|me)\b", re.I)
STATES = re.compile(r"\s*[,(|].*$|\s+[-–]\s.*$|\s+(is )?(speaking|talking|muted|unmuted|presenting|presentation)\b.*$", re.I)


def person(label):
    """The name in a label ("Dana Cruz, speaking", "Dana's tile"), or None."""
    s = re.sub(r"['’]s\b.*$", "", STATES.sub("", label)).strip()
    if not 2 <= len(s) <= 40 or not NAME.match(s) or not all(w[0].isupper() for w in s.split()):
        return None
    return None if any(w.lower().strip("().") in NOT_NAMES for w in s.split()) else s


def load(path):
    """The events, and the whole window at each look: (look, {path: (role, label, id, classes, size)})."""
    looks, events, state = [], [], {}
    for line in path.read_text().splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue  # cut off by a crash
        if e["e"] != "look":
            events.append(e)
            continue
        if not e.get("app"):
            looks.append((e, None))  # nothing that could be a call held the mic
            continue
        if "full" in e:
            state = dict(e["full"])
        else:
            state = {k: v for k, v in state.items() if k not in set(e.get("del", []))}
            state.update(e.get("set", {}))
        looks.append((e, state))
    return events, looks


def phi(a, b):
    """Correlation of two yes/no series: 1 always together, 0 unrelated, -1 never together."""
    n11 = sum(x and y for x, y in zip(a, b)); n10 = sum(x and not y for x, y in zip(a, b))
    n01 = sum(y and not x for x, y in zip(a, b)); n00 = len(a) - n11 - n10 - n01
    d = (n11 + n10) * (n01 + n00) * (n11 + n01) * (n10 + n00)
    return (n11 * n00 - n10 * n01) / math.sqrt(d) if d else 0.0


def best_lag(feature, sound, most=3):
    """The marker follows the voice by up to a few looks (it lights up late and fades slowly), so try each."""
    return max(((phi(feature[k:], sound[:len(sound) - k]), k) for k in range(most + 1)), key=lambda x: x[0])


def nearest_person(node, state):
    """Whose tile a part of the window belongs to: the only person named under its closest named ancestor."""
    parts = node.split(".")
    for up in range(len(parts), max(1, len(parts) - 7), -1):
        root = ".".join(parts[:up])
        near = {person(v[1]) for k, v in state.items() if (k == root or k.startswith(root + ".")) and person(v[1])}
        if len(near) == 1:
            return near.pop()
        if near:
            return None
    return None


def features(looks):
    """Yes/no series over the looks: each class token and each label at each place in the window."""
    on = defaultdict(set)
    for i, (_, state) in enumerate(looks):
        for p, (role, label, ident, classes, _) in state.items():
            for c in classes.split():
                on[("class", c, p)].add(i)
            if label:
                on[("label", label, p)].add(i)
    n = len(looks)
    out = {}
    for key, idx in on.items():
        series = [i in idx for i in range(n)]
        flips = sum(a != b for a, b in zip(series, series[1:]))
        if flips >= 4 and 0.02 <= len(idx) / n <= 0.98:
            out[key] = series
    return out


def transcript(meeting):
    """(you, [(second, speaker)]) from the meeting's transcript, read-only."""
    db = ROOT / "history.sqlite"
    if meeting is None or not db.exists():
        return None, []
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        row = con.execute("SELECT transcript, you FROM meetings WHERE id=?", (meeting,)).fetchone()
    finally:
        con.close()
    if not row or not row[0]:
        return None, []
    turns = []
    for line in row[0].splitlines():
        m = re.match(r"\[(?:(\d+):)?(\d+):(\d+)\] ([^:]+):", line)
        if m:
            turns.append((int(m[1] or 0) * 3600 + int(m[2]) * 60 + int(m[3]), m[4]))
    return row[1], turns


def speaker_at(turns, t):
    who = None
    for at, name in turns:
        if at > t:
            break
        who = name
    return who


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        sys.exit(__doc__)
    path = ROOT / "speaker-probe" / f"{args[0]}.jsonl" if args[0].isdigit() else Path(args[0])
    events, every = load(path)
    looks = [(e, s) for e, s in every if s is not None]
    start = next((e for e in events if e["e"] == "start"), {})
    you, turns = transcript(start.get("meeting"))
    alias = {}
    def show(name):
        if "--names" in sys.argv:
            return name
        return alias.setdefault(name, f"name {len(alias) + 1}")
    def hide(text):
        p = person(text)
        return text.replace(p, show(p)) if p else text

    print(f"meeting {start.get('meeting')}, {start.get('macos', '')}, Accessibility {'allowed' if start.get('trusted') else 'NOT ALLOWED'}")
    if not looks:
        sys.exit(f"{len(every)} looks, none with a calling app using the mic: nothing to read")
    ms = sorted(e["ms"] for e, _ in looks)
    sizes = [len(s) for _, s in looks]
    print(f"\n1. Reading the window\n   {', '.join(sorted({e['app'] for e, _ in looks}))}: {len(looks)} looks over "
          f"{looks[-1][0]['t'] / 60:.1f} min ({len(every) - len(looks)} more with no call)")
    print(f"   a look takes {statistics.median(ms):.0f} ms (95th percentile {ms[int(len(ms) * .95) - 1]}), "
          f"{statistics.median(e['visited'] for e, _ in looks):.0f} parts visited, {statistics.median(sizes):.0f} kept; "
          f"{sum(e['cut'] for e, _ in looks)} looks ran out of time")
    print(f"   {sum(n == 0 for n in sizes)} looks found nothing (tab in the background, window closed, or nothing to read)")
    kinds = Counter((w.get("host") or "window", w["scope"]) for e, _ in looks for w in e["windows"])
    for (where, scope), n in kinds.most_common():
        print(f"   {where}, read {'in full' if scope == 'all' else 'only the call parts'}: {n} looks")
    skipped = Counter()
    for e, _ in looks:
        skipped.update(e.get("skipped", {}))
    if skipped:
        print("   left out as private: " + ", ".join(f"{w} ({n / len(looks):.1f} a look)" for w, n in skipped.most_common()))
    for e in events:
        if e["e"] == "wake":
            print(f"   had to ask for the page at {e['t']:.0f} s: {e['attribute']} {'worked' if e['result'] == 0 else 'refused (%d)' % e['result']}")

    seen, roles, me = Counter(), defaultdict(Counter), set()
    for e, s in looks:
        here = {}
        for role, label, *_ in s.values():
            if (p := person(label)):
                here[p] = role
                if YOU.search(label):
                    me.add(p)
        for w in e["windows"]:
            for piece in re.split(r"\s+[-–|:]\s+|: ", w.get("title", "")):
                if (p := person(piece)):
                    here.setdefault(p, "window title")
        for p, role in here.items():
            seen[p] += 1
            roles[p][role] += 1
    print("\n2. Names (anything that reads like one; some may be buttons)")
    for p, n in seen.most_common(15):
        print(f"   {show(p):28} {100 * n / len(looks):5.1f}% of looks   {roles[p].most_common(1)[0][0]}")
    if not seen:
        print("   none")

    call = [bool(e["call"]) for e, _ in looks]
    print(f"\n3. What changes when somebody speaks (call audio had sound in {100 * sum(call) / len(call):.0f}% of looks)")
    if min(sum(call), len(call) - sum(call)) < 10:
        print("   too little of one or the other to tell")
    rows = []
    for (kind, what, p), series in features(looks).items():
        r, lag = best_lag(series, call)
        rows.append((r, lag, kind, what, p, series))
    rows.sort(key=lambda x: -x[0])
    shown = Counter()
    for r, lag, kind, what, p, series in rows:
        if r < 0.2 or sum(shown.values()) >= 12:
            break
        if shown[(kind, what)] >= 2:
            continue
        shown[(kind, what)] += 1
        owner = Counter(o for i, (_, s) in enumerate(looks) if series[i] and (o := nearest_person(p, s))).most_common(1)
        print(f"   {r:+.2f}, {lag} looks late   {kind} \"{hide(what)}\"   near {show(owner[0][0]) if owner else 'nobody named'}")
    if not shown:
        print(f"   nothing above 0.2 ({len(rows)} things came and went)")

    others = sorted({w for _, w in turns if w != you})
    print(f"\n4. Against the transcript: {len(others)} other speaker{'s' * (len(others) != 1)}" if turns else "\n4. No transcript for this meeting yet")
    if len(others) == 1 and seen:
        mine = {w.lower() for w in (you or "").split()}
        names = [p for p, n in seen.items() if n >= len(looks) * .2 and p not in me and not mine & set(p.lower().split())]
        print(f"   one other voice and {len(names)} other name{'s' * (len(names) != 1)}: "
              + (f"{others[0]} would be {show(names[0])}" if len(names) == 1 else "can't be settled by counting"))
    elif len(others) > 1:
        who = [speaker_at(turns, e["t"]) for e, _ in looks]
        for o in others:
            is_o = [w == o for w in who]
            best = max(((best_lag(s, is_o)[0], kind, what, p, s) for _, _, kind, what, p, s in rows), default=None, key=lambda x: x[0])
            if best and best[0] >= 0.2:
                owner = Counter(n for i, (_, st) in enumerate(looks) if best[4][i] and (n := nearest_person(best[3], st))).most_common(1)
                print(f"   {o}: {best[0]:+.2f} with {best[1]} \"{hide(best[2])}\" near {show(owner[0][0]) if owner else 'nobody named'}")
            else:
                print(f"   {o}: nothing follows this voice")


if __name__ == "__main__":
    main()

"""M0 probe: a tiny MCP server (stdio) that lets Claude read and edit one song JSON file.

usage: mcp_server.py <song.json> <rows|objects>

The two note formats are what the probe compares:
  rows     one note per line, "bar beat pitch length velocity", pitch as a name (C4 = middle C) or a MIDI number
  objects  a JSON array of {bar, beat, pitch, length, velocity}
Bars and beats are 1-based, 4 beats to the bar, beats may be fractional.
"""
import json, re, sys

PATH, FORMAT = sys.argv[1], sys.argv[2]
NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
PATCHES = {
    "piano": "melodic, grand piano", "strings": "melodic, string ensemble", "guitar": "melodic, nylon guitar",
    "steel-guitar": "melodic, steel-string guitar", "bass": "melodic, fingered electric bass, plays E1 to G3",
    "upright-bass": "melodic, acoustic upright bass, plays E1 to G3",
    "drums": "drum kit, standard", "drums-room": "drum kit, roomy", "drums-power": "drum kit, big rock", "drums-brush": "drum kit, brushes",
}
DRUM_MAP = "36 kick, 37 side stick, 38 snare, 39 clap, 42 closed hi-hat, 44 pedal hi-hat, 46 open hi-hat, 41/45/48 low/mid/high tom, 49 crash, 51 ride, 53 ride bell"


def load():
    return json.load(open(PATH))


def save(song):
    json.dump(song, open(PATH, "w"))


def name(pitch):
    return f"{NAMES[int(pitch) % 12]}{int(pitch) // 12 - 1}"


def number(pitch):
    if isinstance(pitch, (int, float)) or str(pitch).lstrip("-").isdigit():
        return int(pitch)
    m = re.fullmatch(r"([A-Ga-g])([#b]?)(-?\d+)", str(pitch).strip())
    if not m:
        raise ValueError(f"bad pitch {pitch!r}")
    semitone = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}[m[1].upper()] + {"#": 1, "b": -1, "": 0}[m[2]]
    return 12 * (int(m[3]) + 1) + semitone


def fmt(x):
    return f"{x:g}"


def show(track):
    drums = track["patch"].startswith("drums")
    rows = []
    for start, length, pitch, velocity in sorted(track["notes"]):
        bar, beat = int(start // 4) + 1, start % 4 + 1
        if FORMAT == "rows":
            rows.append(f"{bar} {fmt(round(beat, 3))} {int(pitch) if drums else name(pitch)} {fmt(round(length, 3))} {int(velocity)}")
        else:
            rows.append({"bar": bar, "beat": round(beat, 3), "pitch": int(pitch), "length": round(length, 3), "velocity": int(velocity)})
    return "\n".join(rows) if FORMAT == "rows" else json.dumps(rows)


def parse(notes):
    out = []
    if FORMAT == "rows":
        for line in str(notes).strip().splitlines():
            parts = line.split()
            if len(parts) != 5 or parts[0] == "bar":
                if parts and parts[0] != "bar":
                    raise ValueError(f"bad row {line!r}: expected 'bar beat pitch length velocity'")
                continue
            bar, beat, pitch, length, velocity = parts
            out.append([(int(bar) - 1) * 4 + float(beat) - 1, float(length), number(pitch), int(float(velocity))])
    else:
        for n in notes:
            out.append([(int(n["bar"]) - 1) * 4 + float(n["beat"]) - 1, float(n["length"]), number(n["pitch"]), int(n["velocity"])])
    for start, length, pitch, velocity in out:
        if start < 0 or length <= 0 or not 0 <= pitch <= 127 or not 1 <= velocity <= 127:
            raise ValueError(f"note out of range: start beat {start}, length {length}, pitch {pitch}, velocity {velocity}")
    return out


NOTES_SCHEMA = (
    {"type": "string", "description": "One note per line: 'bar beat pitch length velocity'. Bar and beat are 1-based, beat may be fractional (2.5 is the and of 2), length is in beats, pitch is a note name (C4 is middle C) or a MIDI number (use numbers for drums), velocity is 1 to 127."}
    if FORMAT == "rows" else
    {"type": "array", "items": {"type": "object", "required": ["bar", "beat", "pitch", "length", "velocity"], "properties": {
        "bar": {"type": "integer", "description": "1-based"}, "beat": {"type": "number", "description": "1-based, fractional allowed"},
        "pitch": {"type": "integer", "description": "MIDI note number"}, "length": {"type": "number", "description": "in beats"},
        "velocity": {"type": "integer", "description": "1 to 127"}}}}
)
TOOLS = [
    {"name": "get_song", "description": "Read the open song: tempo, tracks, and every note.", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "list_patches", "description": "List the sounds a track can use, and the drum map.", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "add_track", "description": "Add a new track with its notes.", "inputSchema": {"type": "object", "required": ["name", "patch", "notes"], "properties": {
        "name": {"type": "string"}, "patch": {"type": "string", "description": "a patch id from list_patches"}, "notes": NOTES_SCHEMA}}},
    {"name": "replace_notes", "description": "Replace the notes of an existing track between two bars (inclusive). Notes outside that range are kept.", "inputSchema": {"type": "object", "required": ["track", "from_bar", "to_bar", "notes"], "properties": {
        "track": {"type": "string"}, "from_bar": {"type": "integer"}, "to_bar": {"type": "integer"}, "notes": NOTES_SCHEMA}}},
]


def call(tool, a):
    song = load()
    if tool == "get_song":
        last = max((n[0] + n[1] for t in song["tracks"] for n in t["notes"]), default=0)
        head = f"tempo {fmt(song['tempo'])} bpm, 4/4, {int(-(-last // 4))} bars"
        return head + "".join(f"\n\ntrack \"{t['name']}\", patch {t['patch']}, {len(t['notes'])} notes\n{show(t)}" for t in song["tracks"])
    if tool == "list_patches":
        return "\n".join(f"{k}: {v}" for k, v in PATCHES.items()) + f"\n\ndrum map (all kits): {DRUM_MAP}"
    if tool == "add_track":
        if a["patch"] not in PATCHES:
            raise ValueError(f"unknown patch {a['patch']!r}; call list_patches")
        notes = parse(a["notes"])
        song["tracks"].append({"name": a["name"], "patch": a["patch"], "notes": notes})
        save(song)
        return f"added track \"{a['name']}\" with {len(notes)} notes"
    if tool == "replace_notes":
        track = next((t for t in song["tracks"] if t["name"].lower() == a["track"].lower()), None)
        if not track:
            raise ValueError(f"no track named {a['track']!r}")
        lo, hi = (a["from_bar"] - 1) * 4, a["to_bar"] * 4
        notes = parse(a["notes"])
        if any(not lo <= n[0] < hi for n in notes):
            raise ValueError(f"every new note must start inside bars {a['from_bar']} to {a['to_bar']}")
        track["notes"] = sorted([n for n in track["notes"] if not lo <= n[0] < hi] + notes)
        save(song)
        return f"track \"{track['name']}\" now has {len(track['notes'])} notes ({len(notes)} in bars {a['from_bar']} to {a['to_bar']})"
    raise ValueError(f"unknown tool {tool}")


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


for line in sys.stdin:
    if not line.strip():
        continue
    m = json.loads(line)
    mid, method = m.get("id"), m.get("method")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": m["params"].get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}}, "serverInfo": {"name": "ctsounds", "version": "0.0.1"}}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
    elif method == "tools/call":
        try:
            text, failed = call(m["params"]["name"], m["params"].get("arguments") or {}), False
        except Exception as e:  # report bad input back to the model so it can correct itself
            text, failed = f"error: {e}", True
        send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": text}], "isError": failed}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})

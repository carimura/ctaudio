"""M0 probe: one headless Claude run against a copy of a song, then render and measure the result.

usage: run.py <label> <model> <effort> <rows|objects> <source-song.json> "<prompt>"
Writes out/ai/<label>.json, .wav and .result.json.
"""
import json, os, shutil, subprocess, sys, time
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "out", "ai")
SYSTEM = (
    "You are the music assistant inside a small music workstation. Change the open song only by calling the ctsounds tools. "
    "Read the song first, and check the patch list before choosing a sound. Everything you write must sit on the song's tempo and bar grid "
    "and fit the harmony and feel of what is already there. Write parts a good session player would play: musical, not mechanical. "
    "When you are done, reply with one or two short sentences saying what you changed."
)


def claude(model, effort, fmt, song_path, prompt):
    config = {"mcpServers": {"ctsounds": {"command": sys.executable, "args": ["-I", os.path.join(HERE, "mcp_server.py"), song_path, fmt]}}}
    # Subscription only: with a key in the environment, headless mode would silently bill the API instead.
    env = {k: v for k, v in os.environ.items() if k not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDECODE")}
    neutral = os.path.join(OUT, "cwd")  # an empty folder, so no project instructions or hooks are picked up
    os.makedirs(neutral, exist_ok=True)
    start = time.time()
    p = subprocess.run(
        ["claude", "-p", prompt, "--output-format", "json", "--model", model, "--effort", effort, "--tools", "",
         "--strict-mcp-config", "--mcp-config", json.dumps(config), "--allowedTools", "mcp__ctsounds__*",
         "--system-prompt", SYSTEM, "--no-session-persistence"],
        cwd=neutral, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=900)
    wall = time.time() - start
    try:
        result = json.loads(p.stdout)
        result = result[-1] if isinstance(result, list) else result
    except Exception:
        result = {"is_error": True, "result": (p.stdout or p.stderr)[:500]}
    return wall, result


def measure(song):
    lines = []
    for t in song["tracks"]:
        notes = t["notes"]
        if not notes:
            lines.append(f"  {t['name']} ({t['patch']}): empty"); continue
        on_grid = sum(1 for n in notes if abs(n[0] * 4 - round(n[0] * 4)) < 0.02) / len(notes)
        vel = [n[3] for n in notes]
        per_bar = Counter(int(n[0] // 4) + 1 for n in notes)
        line = f"  {t['name']} ({t['patch']}): {len(notes)} notes, pitch {int(min(n[2] for n in notes))}-{int(max(n[2] for n in notes))}, velocity {int(min(vel))}-{int(max(vel))}, {on_grid:.0%} on the 16th grid, per bar {[per_bar.get(b, 0) for b in range(1, max(per_bar) + 1)]}"
        if t["patch"].startswith("drums"):
            line += f", pieces {dict(Counter(int(n[2]) for n in notes).most_common(6))}"
        lines.append(line)
    return "\n".join(lines)


if __name__ == "__main__":
    label, model, effort, fmt, source, prompt = sys.argv[1:7]
    os.makedirs(OUT, exist_ok=True)
    song_path = os.path.join(OUT, f"{label}.json")
    shutil.copy(source, song_path)
    wall, result = claude(model, effort, fmt, song_path, prompt)
    json.dump(result, open(os.path.join(OUT, f"{label}.result.json"), "w"), indent=1)
    usage = result.get("usage") or {}
    print(f"== {label}: {model}, effort {effort}, {fmt}")
    print(f"  {wall:.0f} s wall, {result.get('num_turns')} turns, output tokens {usage.get('output_tokens')}, input {usage.get('input_tokens')} (+{usage.get('cache_read_input_tokens')} cached, +{usage.get('cache_creation_input_tokens')} newly cached), error {result.get('is_error')}")
    print(f"  reply: {str(result.get('result'))[:260]}")
    song = json.load(open(song_path))
    print(measure(song))
    r = subprocess.run([os.path.join(ROOT, ".build", "release", "render"), song_path, os.path.join(OUT, f"{label}.wav")], capture_output=True, text=True)
    print("  " + (r.stdout.strip() or r.stderr.strip()[:200]))

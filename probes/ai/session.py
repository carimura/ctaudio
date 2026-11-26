"""M0 probe: keep one headless Claude process alive and send it several prompts over stdin.

usage: session.py <label> <model> <effort> <source-song.json> "<prompt 1>" "<prompt 2>" ...
Answers: does multi-turn over stdin work, does context carry, and how long does each turn take?
"""
import json, os, shutil, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run import HERE, ROOT, OUT, SYSTEM, measure

label, model, effort, source, prompts = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
song_path = os.path.join(OUT, f"{label}.json")
shutil.copy(source, song_path)
config = {"mcpServers": {"ctsounds": {"command": sys.executable, "args": ["-I", os.path.join(HERE, "mcp_server.py"), song_path, "rows"]}}}
env = {k: v for k, v in os.environ.items() if k not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDECODE")}
neutral = os.path.join(OUT, "cwd"); os.makedirs(neutral, exist_ok=True)
launched = time.time()
p = subprocess.Popen(
    ["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--model", model, "--effort", effort,
     "--tools", "", "--strict-mcp-config", "--mcp-config", json.dumps(config), "--allowedTools", "mcp__ctsounds__*",
     "--system-prompt", SYSTEM, "--no-session-persistence"],
    cwd=neutral, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)

for i, prompt in enumerate(prompts, 1):
    sent = time.time()
    p.stdin.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    p.stdin.flush()
    first, tools = None, 0
    while True:
        line = p.stdout.readline()
        if not line:
            print(f"turn {i}: process ended early. stderr: {p.stderr.read()[:300]}"); sys.exit(1)
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("type") == "assistant":
            first = first or time.time()
            tools += sum(1 for block in event["message"].get("content", []) if block.get("type") == "tool_use")
        if event.get("type") == "result":
            startup = f" (includes {sent - launched:.1f} s since launch)" if i == 1 else ""
            print(f"turn {i}: {time.time() - sent:.0f} s, first activity after {((first or time.time()) - sent):.1f} s, {tools} tool calls, output tokens {(event.get('usage') or {}).get('output_tokens')}{startup}")
            print(f"  asked: {prompt}\n  reply: {str(event.get('result'))[:230]}")
            break
    shutil.copy(song_path, os.path.join(OUT, f"{label}-turn{i}.json"))
    subprocess.run([os.path.join(ROOT, ".build", "debug", "render"), song_path, os.path.join(OUT, f"{label}-turn{i}.wav")], capture_output=True)
p.stdin.close()
p.wait(timeout=30)
print(measure(json.load(open(song_path))))

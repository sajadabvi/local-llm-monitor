# Local LLM Monitor

A native macOS dashboard for local Ollama models. It stays open while you work and shows:

- installed and loaded models, allocated context capacity, and model footprint;
- live Ollama process CPU and resident memory;
- system unified-memory use, compression, swap, and memory pressure;
- a 30-minute visual activity timeline;
- exact request timing, prompt/evaluation tokens, context use, and token rate when traffic uses the bundled bridge;
- scheduled tasks, agents, sub-agents, and tool activity emitted by `monitorctl`.

The app is dependency-free at runtime for core monitoring. It is a native AppKit application with a local WebKit dashboard and does not need Electron or a web service.

## Open the app

The built application is at:

```text
build/Local LLM Monitor.app
```

Double-click it in Finder, or run:

```bash
open "build/Local LLM Monitor.app"
```

If you need to rebuild it:

```bash
./scripts/build-app.sh
```

The build requires the Apple Command Line Tools and targets macOS 13 or newer.

## What works automatically

The dashboard polls the local Ollama API at `127.0.0.1:11434`, reads the local model manifests, and samples native macOS process/memory counters. This works with any client already talking directly to Ollama.

Automatic measurements include:

- models installed under `~/.ollama/models`;
- models currently returned by Ollama `/api/ps`;
- configured/allocated context capacity returned by Ollama;
- model allocation in Apple silicon unified memory;
- combined Ollama process RSS and CPU;
- system RAM, compressed memory, swap, and pressure;
- inferred inference start/idle transitions based on runner CPU.

Ollama does not expose another client's prompt, current context usage, task scheduler, or agent tree. The dashboard marks those values as unavailable instead of showing a misleading zero.

## Exact request and context telemetry

The app starts a metadata-only streaming proxy on `127.0.0.1:11435`. Point an Ollama client or local agent at it:

```bash
OLLAMA_HOST=http://127.0.0.1:11435 ollama run gemma4
```

For an SDK, use `http://127.0.0.1:11435` as its Ollama base URL. The proxy forwards streaming responses and records only:

- model and endpoint;
- request start/end/failure;
- token counts and timing returned by Ollama;
- context size/count metadata;
- optional task and agent IDs.

Prompts, messages, tool arguments, generated text, and embeddings are never written to the monitor log.

Optional HTTP headers let an agent associate a request with orchestration activity:

```text
X-LLM-Task-ID: nightly-research
X-LLM-Agent-ID: researcher-1
X-LLM-Parent-ID: nightly-research
X-LLM-Scheduled-For: 2026-07-15T02:00:00Z
```

## Tasks, scheduled jobs, and sub-agents

The built app includes `monitorctl`:

```bash
MONITOR="build/Local LLM Monitor.app/Contents/Resources/monitorctl"

"$MONITOR" schedule schedule \
  --id nightly-research \
  --title "Nightly local research" \
  --model qwen3.5:122b \
  --at 2026-07-15T02:00:00Z

"$MONITOR" task start \
  --id nightly-research \
  --title "Nightly local research" \
  --model qwen3.5:122b

"$MONITOR" subagent start \
  --id researcher-1 \
  --parent-id nightly-research \
  --title "Research sub-agent" \
  --model qwen3.5:122b

"$MONITOR" subagent complete \
  --id researcher-1 \
  --parent-id nightly-research \
  --title "Research sub-agent"

"$MONITOR" task complete \
  --id nightly-research \
  --title "Nightly local research"
```

Context can also be published by an agent runtime directly:

```bash
"$MONITOR" context \
  --model qwen3.5:122b \
  --used 6240 \
  --limit 32768 \
  --tokens-per-second 31.4
```

Run `monitorctl --help` or `monitorctl emit --help` for the generic event interface. Events are newline-delimited JSON in:

```text
~/Library/Application Support/Local LLM Monitor/events.jsonl
```

The dashboard's **Open event folder** action reveals this location.

## Data labels

- **Measured**: native macOS counters or bridge-observed request metadata.
- **Reported**: values returned directly by Ollama.
- **Inferred**: activity estimated from Ollama runner CPU.
- **Unavailable**: the source does not expose the value.

On Apple silicon, model allocation and CPU/GPU memory share the same physical RAM. The dashboard therefore keeps Ollama's reported model allocation, process RSS, and system memory use separate rather than adding them together.

## Development checks

```bash
node --check resources/app.js
/usr/bin/python3 tools/ollama_monitor_proxy.py --help
/usr/bin/python3 tools/monitorctl.py --help
./scripts/build-app.sh
codesign --verify --deep --strict "build/Local LLM Monitor.app"
```

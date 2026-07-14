(() => {
  if (!new URLSearchParams(window.location.search).has("demo") || !window.monitor) return;
  const now = Date.now();
  const iso = (offsetSeconds) => new Date(now + offsetSeconds * 1000).toISOString();
  const gib = 1024 ** 3;
  const state = {
    timestamp: iso(0),
    paused: false,
    ollama: { online: true, version: "0.30.10", latencyMs: 7, error: "" },
    proxy: { online: true, port: 11435, command: "OLLAMA_HOST=http://127.0.0.1:11435", owned: true },
    system: {
      total: 128 * gib, used: 101.4 * gib, available: 26.6 * gib, percent: 79.2,
      compressed: 5.8 * gib, wired: 23.1 * gib, swapUsed: 0.4 * gib,
      swapTotal: 4 * gib, pressure: "normal"
    },
    ollamaProcesses: { cpuPercent: 684.3, rss: 78.6 * gib, count: 2, runnerCount: 1 },
    models: [
      {
        name: "qwen3.5:122b", family: "qwen35moe", parameterSize: "125.1B", quantization: "Q4_K_M",
        diskSize: 75.8 * gib, loadedSize: 75.8 * gib, unifiedMemory: 76.2 * gib,
        loaded: true, contextUsed: 6240, contextLimit: 32768, tokensPerSecond: 31.4,
        promptTokensPerSecond: 122.7, status: "generating", activityConfidence: "measured",
        activeTask: { title: "Research sub-agent · comparing sources" }
      },
      {
        name: "gemma4:latest", family: "gemma4", parameterSize: "8.0B", quantization: "Q4_K_M",
        diskSize: 8.95 * gib, loadedSize: 8.95 * gib, unifiedMemory: 9.1 * gib,
        loaded: true, contextLimit: 8192, status: "idle", activityConfidence: "reported"
      }
    ],
    activeRuns: [],
    events: [
      { id: "request-live", task_id: "nightly-research", timestamp: iso(-78), type: "request.started", title: "qwen3.5:122b request started", detail: "Streaming through the local metadata bridge; content is not recorded.", model: "qwen3.5:122b", confidence: "measured", status: "running" },
      { id: "subagent-live", task_id: "researcher-1", parent_id: "nightly-research", timestamp: iso(-92), type: "subagent.started", title: "Research sub-agent", detail: "Comparing three local documents", model: "qwen3.5:122b", confidence: "measured", status: "running" },
      { id: "task-live", task_id: "nightly-research", timestamp: iso(-110), type: "task.started", title: "Nightly local research", detail: "Scheduled research and synthesis", model: "qwen3.5:122b", confidence: "measured", status: "running" },
      { id: "schedule-next", task_id: "nightly-research", timestamp: iso(-180), scheduled_for: iso(86100), type: "schedule.scheduled", title: "Nightly local research", detail: "Runs every day at 02:00", model: "qwen3.5:122b", confidence: "measured", status: "scheduled" },
      { id: "gemma-done", task_id: "quick-summary", timestamp: iso(-360), type: "request.completed", title: "gemma4:latest request completed", detail: "32 tokens generated in 1.8 seconds", model: "gemma4:latest", confidence: "measured", status: "completed", duration_ms: 1800, prompt_tokens: 840, generated_tokens: 32, context_used: 872, context_limit: 8192, tokens_per_second: 17.8 },
      { id: "gemma-start", task_id: "quick-summary", timestamp: iso(-362), type: "request.started", title: "gemma4:latest request started", model: "gemma4:latest", confidence: "measured", status: "running" },
      { id: "earlier-done", task_id: "document-review", timestamp: iso(-860), type: "request.completed", title: "qwen3.5:122b request completed", detail: "Document review completed", model: "qwen3.5:122b", confidence: "measured", status: "completed", duration_ms: 48000, prompt_tokens: 5200, generated_tokens: 1210, context_used: 6410, context_limit: 32768, tokens_per_second: 25.2 },
      { id: "earlier-start", task_id: "document-review", timestamp: iso(-908), type: "request.started", title: "qwen3.5:122b request started", model: "qwen3.5:122b", confidence: "measured", status: "running" },
      { id: "loaded", timestamp: iso(-1200), type: "model.loaded", title: "qwen3.5:122b loaded", detail: "Ollama reports the model resident in unified memory.", model: "qwen3.5:122b", confidence: "reported", status: "completed" }
    ]
  };
  for (let index = 44; index >= 0; index -= 1) {
    const wave = Math.sin(index / 5) * 1.8;
    window.monitor.receive({
      ...state,
      timestamp: iso(-index * 1.5),
      system: { ...state.system, percent: state.system.percent + wave, used: (101.4 + wave * 0.7) * gib },
      ollamaProcesses: { ...state.ollamaProcesses, rss: (78.6 + Math.cos(index / 7) * 1.5) * gib, cpuPercent: 540 + Math.sin(index / 3) * 180 }
    });
  }
})();

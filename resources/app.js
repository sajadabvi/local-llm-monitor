(() => {
  "use strict";

  const byId = (id) => document.getElementById(id);
  const elements = {
    ollamaPill: byId("ollama-pill"),
    ollamaLabel: byId("ollama-label"),
    bridgePill: byId("bridge-pill"),
    bridgeLabel: byId("bridge-label"),
    pauseButton: byId("pause-button"),
    refreshButton: byId("refresh-button"),
    modelGrid: byId("model-grid"),
    loadedCount: byId("loaded-model-count"),
    ollamaRSS: byId("ollama-rss"),
    ramPercent: byId("ram-percent"),
    pressureBadge: byId("pressure-badge"),
    memoryMain: byId("memory-main"),
    memoryTotal: byId("memory-total"),
    memoryFill: byId("memory-fill"),
    compressedMemory: byId("compressed-memory"),
    swapMemory: byId("swap-memory"),
    ollamaCPU: byId("ollama-cpu"),
    activityTimeline: byId("activity-timeline"),
    timelineEmpty: byId("timeline-empty"),
    timelineTooltip: byId("timeline-tooltip"),
    resourceChart: byId("resource-chart"),
    eventList: byId("event-list"),
    runTree: byId("run-tree"),
    scheduleSummary: byId("schedule-summary"),
    activeRunCount: byId("active-run-count"),
    offlineCallout: byId("offline-callout"),
    copyConfirmation: byId("copy-confirmation"),
    bridgeCommand: byId("bridge-command")
  };

  const palette = {
    text: "#f3f6fb",
    muted: "#8c95a7",
    faint: "#626b7d",
    line: "rgba(255,255,255,.075)",
    cyan: "#68e1f5",
    cyanFill: "rgba(104,225,245,.13)",
    violet: "#ad8cff",
    violetFill: "rgba(173,140,255,.15)",
    amber: "#f2bd5b",
    red: "#ff737d",
    green: "#59d899"
  };

  let currentState = null;
  let paused = false;
  let resourceHistory = [];
  let timelineHitboxes = [];
  let copyTimer = null;

  function post(action, extra = {}) {
    const handler = window.webkit?.messageHandlers?.monitor;
    if (handler) handler.postMessage({ action, ...extra });
  }

  function escapeHTML(value) {
    return String(value ?? "")
      .replaceAll("&", "&amp;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll('"', "&quot;")
      .replaceAll("'", "&#039;");
  }

  function finiteNumber(value, fallback = 0) {
    const number = Number(value);
    return Number.isFinite(number) ? number : fallback;
  }

  function formatBytes(value, precision = 1) {
    const bytes = finiteNumber(value, NaN);
    if (!Number.isFinite(bytes) || bytes < 0) return "—";
    if (bytes === 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    const exponent = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
    const amount = bytes / Math.pow(1024, exponent);
    const digits = exponent < 2 ? 0 : precision;
    return `${amount.toFixed(digits)} ${units[exponent]}`;
  }

  function formatTokens(value) {
    const number = finiteNumber(value, NaN);
    if (!Number.isFinite(number)) return "—";
    if (number >= 1_000_000) return `${(number / 1_000_000).toFixed(number >= 10_000_000 ? 0 : 1)}M`;
    if (number >= 1_000) return `${(number / 1_000).toFixed(number >= 100_000 ? 0 : 1)}k`;
    return Math.round(number).toLocaleString();
  }

  function formatRate(value) {
    const rate = finiteNumber(value, NaN);
    if (!Number.isFinite(rate)) return "—";
    return rate >= 10 ? rate.toFixed(1) : rate.toFixed(2);
  }

  function parseDate(value) {
    const timestamp = Date.parse(value || "");
    return Number.isFinite(timestamp) ? timestamp : null;
  }

  function relativeTime(value) {
    const timestamp = parseDate(value);
    if (timestamp === null) return "now";
    const seconds = Math.max(0, Math.round((Date.now() - timestamp) / 1000));
    if (seconds < 5) return "now";
    if (seconds < 60) return `${seconds}s ago`;
    const minutes = Math.round(seconds / 60);
    if (minutes < 60) return `${minutes}m ago`;
    const hours = Math.round(minutes / 60);
    if (hours < 24) return `${hours}h ago`;
    return `${Math.round(hours / 24)}d ago`;
  }

  function durationLabel(milliseconds) {
    const ms = finiteNumber(milliseconds, 0);
    if (ms < 1000) return `${Math.round(ms)} ms`;
    if (ms < 60_000) return `${(ms / 1000).toFixed(ms < 10_000 ? 1 : 0)} s`;
    return `${(ms / 60_000).toFixed(1)} min`;
  }

  function setConnectionPill(element, online) {
    element.classList.toggle("online", online);
    element.classList.toggle("offline", !online);
  }

  function updateSnapshot(state) {
    currentState = state;
    const timestamp = parseDate(state.timestamp) ?? Date.now();
    const prior = resourceHistory[resourceHistory.length - 1];
    if (!prior || prior.timestamp !== timestamp) {
      resourceHistory.push({
        timestamp,
        memoryPercent: finiteNumber(state.system?.percent),
        totalMemory: finiteNumber(state.system?.total),
        ollamaRSS: finiteNumber(state.ollamaProcesses?.rss),
        cpu: finiteNumber(state.ollamaProcesses?.cpuPercent)
      });
      if (resourceHistory.length > 240) resourceHistory.splice(0, resourceHistory.length - 240);
    }

    updateHeader(state);
    renderModels(state.models || [], state);
    updateResources(state);
    renderRuns(state);
    renderEvents(state.events || []);
    requestAnimationFrame(() => {
      drawResourceChart();
      drawTimeline();
    });
  }

  function updateHeader(state) {
    const online = Boolean(state.ollama?.online);
    const bridgeOnline = Boolean(state.proxy?.online);
    setConnectionPill(elements.ollamaPill, online);
    setConnectionPill(elements.bridgePill, bridgeOnline);
    elements.ollamaLabel.textContent = online
      ? `Ollama ${state.ollama.version || "connected"}`
      : "Ollama offline";
    elements.bridgeLabel.textContent = bridgeOnline ? "Bridge ready · :11435" : "Bridge unavailable";
    elements.offlineCallout.hidden = online;
    elements.bridgeCommand.textContent = state.proxy?.command || "OLLAMA_HOST=http://127.0.0.1:11435";

    const models = state.models || [];
    elements.loadedCount.textContent = models.filter((model) => model.loaded).length.toString();
    elements.ollamaRSS.textContent = formatBytes(state.ollamaProcesses?.rss);
    elements.ramPercent.textContent = `${Math.round(finiteNumber(state.system?.percent))}%`;
  }

  function statusLabel(status) {
    const labels = {
      generating: "GENERATING",
      active: "ACTIVE · INFERRED",
      idle: "IDLE · LOADED",
      installed: "INSTALLED",
      offline: "OLLAMA OFFLINE"
    };
    return labels[status] || String(status || "UNKNOWN").toUpperCase();
  }

  function renderModels(models, state) {
    if (!models.length) {
      elements.modelGrid.innerHTML = `
        <article class="model-card">
          <div class="model-card-head">
            <div class="model-name-wrap"><h3 class="model-name">No models found</h3><div class="model-meta">Ollama model manifests were not detected</div></div>
            <span class="phase-badge offline">EMPTY</span>
          </div>
          <div class="empty-state"><strong>Install a local model to begin</strong><span>Run <code>ollama pull &lt;model&gt;</code>, then this dashboard will discover it automatically.</span></div>
        </article>`;
      return;
    }

    elements.modelGrid.innerHTML = models.map((model) => {
      const status = model.status || "installed";
      const contextLimit = finiteNumber(model.contextLimit, NaN);
      const contextUsed = finiteNumber(model.contextUsed, NaN);
      const hasContext = Number.isFinite(contextUsed);
      const hasLimit = Number.isFinite(contextLimit) && contextLimit > 0;
      const contextPercent = hasContext && hasLimit ? Math.min(100, Math.max(0, contextUsed / contextLimit * 100)) : 0;
      const memory = finiteNumber(model.unifiedMemory ?? model.loadedSize ?? model.diskSize, NaN);
      const memoryPercent = Number.isFinite(memory) && finiteNumber(state.system?.total) > 0
        ? Math.min(100, memory / finiteNumber(state.system.total) * 100)
        : 0;
      const tps = finiteNumber(model.tokensPerSecond, NaN);
      let primaryValue = "Ready";
      let primaryLabel = "installed locally";
      if (Number.isFinite(tps)) {
        primaryValue = `${formatRate(tps)} tok/s`;
        primaryLabel = "last generation rate";
      } else if (status === "generating") {
        primaryValue = "Running";
        primaryLabel = "instrumented request";
      } else if (status === "active") {
        primaryValue = `${Math.round(finiteNumber(state.ollamaProcesses?.cpuPercent))}% CPU`;
        primaryLabel = "runner activity · inferred";
      } else if (status === "idle") {
        primaryValue = "Loaded";
        primaryLabel = "waiting for a request";
      } else if (status === "offline") {
        primaryValue = "Offline";
        primaryLabel = "Ollama server unavailable";
      }

      const meta = [model.parameterSize, model.quantization, model.family].filter(Boolean).join(" · ") || "Local Ollama model";
      const contextText = hasContext
        ? `${formatTokens(contextUsed)} / ${hasLimit ? formatTokens(contextLimit) : "—"}`
        : hasLimit ? `— / ${formatTokens(contextLimit)}` : "—";
      const contextCaption = hasContext ? "Current context" : hasLimit ? "Context · usage not instrumented" : "Context unavailable";
      const ringProgress = hasContext ? contextPercent : (model.loaded ? memoryPercent : 0);
      const ringLabel = hasContext ? `${Math.round(contextPercent)}%` : model.loaded ? "RAM" : "disk";
      const confidence = model.activityConfidence || "unavailable";
      const activeTask = model.activeTask?.title;

      return `
        <article class="model-card">
          <div class="model-card-head">
            <div class="model-name-wrap">
              <h3 class="model-name" title="${escapeHTML(model.name)}">${escapeHTML(model.name)}</h3>
              <div class="model-meta">${escapeHTML(meta)}</div>
            </div>
            <span class="phase-badge ${escapeHTML(status)}">${escapeHTML(statusLabel(status))}</span>
          </div>
          <div class="model-live-row">
            <div>
              <div class="model-primary-value">${escapeHTML(primaryValue)}</div>
              <div class="model-primary-label">${escapeHTML(primaryLabel)}</div>
            </div>
            <div class="activity-ring" style="--ring-progress:${ringProgress.toFixed(1)}%"><span>${escapeHTML(ringLabel)}</span></div>
          </div>
          <div class="context-block">
            <div class="context-label-row"><span>${escapeHTML(contextCaption)}</span><strong>${escapeHTML(contextText)}</strong></div>
            <div class="context-track" style="--context-progress:${contextPercent.toFixed(1)}%"><span></span></div>
          </div>
          <div class="model-stats">
            <div class="model-stat"><span>${model.loaded ? "Model allocation" : "On disk"}</span><strong>${formatBytes(memory)}</strong></div>
            <div class="model-stat"><span>Context window</span><strong>${hasLimit ? formatTokens(contextLimit) : "—"}</strong></div>
            <div class="model-stat"><span>Activity source</span><strong class="confidence-tag">${escapeHTML(confidence)}</strong></div>
          </div>
          ${activeTask ? `<div class="active-task-line">${escapeHTML(activeTask)}</div>` : ""}
        </article>`;
    }).join("");
  }

  function updateResources(state) {
    const system = state.system || {};
    const percent = Math.min(100, Math.max(0, finiteNumber(system.percent)));
    const pressure = system.pressure || "normal";
    elements.pressureBadge.textContent = `${pressure} pressure`;
    elements.pressureBadge.className = `pressure-badge ${pressure}`;
    elements.memoryMain.textContent = formatBytes(system.used);
    elements.memoryTotal.textContent = `of ${formatBytes(system.total)} used`;
    elements.memoryFill.style.width = `${percent}%`;
    elements.compressedMemory.textContent = formatBytes(system.compressed);
    elements.swapMemory.textContent = formatBytes(system.swapUsed);
    elements.ollamaCPU.textContent = `${finiteNumber(state.ollamaProcesses?.cpuPercent).toFixed(1)}%`;
  }

  function eventKey(event) {
    return String(event.task_id || event.agent_id || event.id || `${event.type}:${event.timestamp}:${event.title}`);
  }

  function isRunType(type) {
    return /^(task|agent|subagent|tool|schedule)\./.test(type || "");
  }

  function mergeRuns(events) {
    const records = new Map();
    [...events].reverse().forEach((event) => {
      const type = String(event.type || "");
      if (!isRunType(type)) return;
      const id = event.id || event.task_id || event.agent_id;
      if (!id) return;
      const [kind, phase = "updated"] = type.split(".");
      const prior = records.get(String(id)) || {
        id: String(id), kind, title: event.title || kind, parent: event.parent_id || null,
        model: event.model || null, started: null, finished: null, status: phase
      };
      prior.title = event.title || prior.title;
      prior.parent = event.parent_id || prior.parent;
      prior.model = event.model || prior.model;
      prior.kind = kind || prior.kind;
      prior.status = phase;
      if (["started", "running", "queued", "scheduled"].includes(phase)) prior.started = event.timestamp || prior.started;
      if (["completed", "failed", "cancelled"].includes(phase)) prior.finished = event.timestamp || prior.finished;
      prior.timestamp = event.timestamp || prior.timestamp;
      records.set(String(id), prior);
    });
    return [...records.values()].sort((a, b) => (parseDate(b.timestamp) || 0) - (parseDate(a.timestamp) || 0));
  }

  function runDepth(run, byID) {
    let depth = 0;
    let parent = run.parent ? byID.get(String(run.parent)) : null;
    const visited = new Set([run.id]);
    while (parent && depth < 3 && !visited.has(parent.id)) {
      visited.add(parent.id);
      depth += 1;
      parent = parent.parent ? byID.get(String(parent.parent)) : null;
    }
    return depth;
  }

  function updateScheduleSummary(runs) {
    const schedules = runs.filter((run) => run.kind === "schedule");
    if (!schedules.length) {
      elements.scheduleSummary.textContent = "No schedule events received";
      return;
    }
    const latest = schedules[0];
    const status = latest.status === "scheduled" || latest.status === "queued" ? "next" : latest.status;
    elements.scheduleSummary.textContent = `${latest.title} · ${status}`;
  }

  function renderRuns(state) {
    const runs = mergeRuns(state.events || []);
    updateScheduleSummary(runs);
    const visibleRuns = runs.filter((run) => run.kind !== "schedule").slice(0, 7);
    const activeCount = runs.filter((run) => !["completed", "failed", "cancelled"].includes(run.status)).length;
    elements.activeRunCount.textContent = `${activeCount} active`;

    if (!visibleRuns.length) {
      elements.runTree.innerHTML = `<div class="empty-state compact-empty"><strong>No active agent tree</strong><span>Agents can emit task, sub-agent, tool, and schedule events with <code>monitorctl</code>.</span></div>`;
      return;
    }
    const byID = new Map(runs.map((run) => [run.id, run]));
    elements.runTree.innerHTML = visibleRuns.map((run) => {
      const depth = runDepth(run, byID);
      const statusClass = run.status === "failed" ? "failed" : (["queued", "scheduled"].includes(run.status) ? "queued" : "");
      const model = run.model ? ` · ${run.model}` : "";
      const time = run.finished ? `${run.status} ${relativeTime(run.finished)}` : `${run.status} · ${relativeTime(run.started || run.timestamp)}`;
      return `<div class="run-row" style="--depth:${depth}">
        <span class="run-status ${statusClass}"></span>
        <div class="run-copy"><strong>${escapeHTML(run.title)}</strong><span>${escapeHTML(time + model)}</span></div>
        <span class="run-kind">${escapeHTML(run.kind)}</span>
      </div>`;
    }).join("");
  }

  function eventPresentation(event) {
    const type = String(event.type || "");
    const status = String(event.status || "");
    if (status === "failed" || type.endsWith(".failed")) return { icon: "!", className: "failed" };
    if (type.includes("disconnected")) return { icon: "×", className: "offline" };
    if (type.startsWith("agent.") || type.startsWith("subagent.") || type.startsWith("tool.")) return { icon: "A", className: "agent" };
    if (type.startsWith("schedule.")) return { icon: "S", className: "schedule" };
    if (status === "completed" || type.endsWith(".completed") || type.includes("connected")) return { icon: "✓", className: "completed" };
    return { icon: "↗", className: "" };
  }

  function renderEvents(events) {
    const visible = events.slice(0, 10);
    if (!visible.length) {
      elements.eventList.innerHTML = `<div class="empty-state"><strong>Waiting for telemetry</strong><span>Connection, model-load, inference, task, and agent events will appear here.</span></div>`;
      return;
    }
    elements.eventList.innerHTML = visible.map((event) => {
      const presentation = eventPresentation(event);
      const detailParts = [event.model, event.detail].filter(Boolean);
      const detail = detailParts.join(" · ") || String(event.type || "event").replaceAll(".", " ");
      return `<article class="event-row" data-event="${escapeHTML(eventKey(event))}">
        <span class="event-icon ${presentation.className}">${presentation.icon}</span>
        <div class="event-copy"><strong>${escapeHTML(event.title || event.type || "Activity")}</strong><span title="${escapeHTML(detail)}">${escapeHTML(detail)}</span></div>
        <div class="event-meta"><time>${escapeHTML(relativeTime(event.timestamp))}</time><span class="event-confidence">${escapeHTML(event.confidence || "reported")}</span></div>
      </article>`;
    }).join("");
  }

  function setupCanvas(canvas) {
    const rect = canvas.getBoundingClientRect();
    const ratio = Math.max(1, Math.min(2, window.devicePixelRatio || 1));
    const width = Math.max(1, Math.round(rect.width));
    const height = Math.max(1, Math.round(rect.height));
    if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) {
      canvas.width = Math.round(width * ratio);
      canvas.height = Math.round(height * ratio);
    }
    const context = canvas.getContext("2d");
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.clearRect(0, 0, width, height);
    return { context, width, height };
  }

  function drawSmoothLine(context, points, stroke, fill, baseline) {
    if (!points.length) return;
    context.beginPath();
    points.forEach((point, index) => {
      if (index === 0) context.moveTo(point.x, point.y);
      else {
        const previous = points[index - 1];
        const midpoint = (previous.x + point.x) / 2;
        context.bezierCurveTo(midpoint, previous.y, midpoint, point.y, point.x, point.y);
      }
    });
    if (fill) {
      const last = points[points.length - 1];
      const first = points[0];
      context.lineTo(last.x, baseline);
      context.lineTo(first.x, baseline);
      context.closePath();
      const gradient = context.createLinearGradient(0, 0, 0, baseline);
      gradient.addColorStop(0, fill);
      gradient.addColorStop(1, "rgba(104,225,245,0)");
      context.fillStyle = gradient;
      context.fill();
      context.beginPath();
      points.forEach((point, index) => {
        if (index === 0) context.moveTo(point.x, point.y);
        else {
          const previous = points[index - 1];
          const midpoint = (previous.x + point.x) / 2;
          context.bezierCurveTo(midpoint, previous.y, midpoint, point.y, point.x, point.y);
        }
      });
    }
    context.strokeStyle = stroke;
    context.lineWidth = 1.6;
    context.stroke();
  }

  function drawResourceChart() {
    const { context, width, height } = setupCanvas(elements.resourceChart);
    const left = 2, right = 2, top = 8, bottom = 20;
    const plotWidth = Math.max(1, width - left - right);
    const plotHeight = Math.max(1, height - top - bottom);

    context.strokeStyle = palette.line;
    context.lineWidth = 1;
    context.font = "9px -apple-system, sans-serif";
    context.fillStyle = palette.faint;
    context.textAlign = "right";
    [0, 50, 100].forEach((tick) => {
      const y = top + plotHeight - tick / 100 * plotHeight;
      context.beginPath();
      context.moveTo(left, y + .5);
      context.lineTo(width - right, y + .5);
      context.stroke();
      if (tick === 100 || tick === 0) context.fillText(`${tick}%`, width - right, Math.max(9, y - 3));
    });

    const samples = resourceHistory.slice(-120);
    if (!samples.length) return;
    const total = Math.max(1, samples.length - 1);
    const memoryPoints = samples.map((sample, index) => ({
      x: left + index / total * plotWidth,
      y: top + plotHeight - Math.min(100, sample.memoryPercent) / 100 * plotHeight
    }));
    const ollamaPoints = samples.map((sample, index) => ({
      x: left + index / total * plotWidth,
      y: top + plotHeight - Math.min(100, sample.ollamaRSS / Math.max(1, sample.totalMemory) * 100) / 100 * plotHeight
    }));
    drawSmoothLine(context, memoryPoints, palette.cyan, palette.cyanFill, top + plotHeight);
    drawSmoothLine(context, ollamaPoints, palette.violet, null, top + plotHeight);

    context.fillStyle = palette.faint;
    context.textAlign = "left";
    context.fillText(samples.length < 2 ? "now" : `${Math.round(samples.length * 1.5 / 60)}m ago`, left, height - 4);
    context.textAlign = "right";
    context.fillText("now", width - right, height - 4);
  }

  function roundedRect(context, x, y, width, height, radius) {
    const r = Math.min(radius, width / 2, height / 2);
    context.beginPath();
    context.moveTo(x + r, y);
    context.arcTo(x + width, y, x + width, y + height, r);
    context.arcTo(x + width, y + height, x, y + height, r);
    context.arcTo(x, y + height, x, y, r);
    context.arcTo(x, y, x + width, y, r);
    context.closePath();
  }

  function activityIntervals(events, now) {
    const starts = new Map();
    const intervals = [];
    const sorted = [...events].sort((a, b) => (parseDate(a.timestamp) || 0) - (parseDate(b.timestamp) || 0));
    sorted.forEach((event) => {
      const type = String(event.type || "");
      const timestamp = parseDate(event.timestamp);
      if (timestamp === null) return;
      const id = event.task_id || event.agent_id || event.id;
      const isTracked = /^(request|task|agent|subagent|tool|schedule|inference)\./.test(type);
      if (!isTracked) return;
      const startLike = type.endsWith(".started") || type.endsWith(".queued") || type.endsWith(".scheduled");
      const endLike = type.endsWith(".completed") || type.endsWith(".failed") || type.endsWith(".cancelled") || type.endsWith(".idle");
      const family = type.split(".")[0] || "event";
      const key = type.startsWith("inference.") ? `inference:${event.model || "shared"}` : `${family}:${String(id || timestamp)}`;
      if (type === "schedule.scheduled") {
        intervals.push({ start: timestamp, end: timestamp + 30_000, event });
      } else if (startLike) {
        starts.set(key, event);
      } else if (endLike) {
        const start = starts.get(key);
        const explicitDuration = finiteNumber(event.duration_ms, NaN);
        const startTime = start ? parseDate(start.timestamp) : (Number.isFinite(explicitDuration) ? timestamp - explicitDuration : timestamp - 12_000);
        intervals.push({ start: startTime ?? timestamp - 5_000, end: timestamp, event: { ...(start || {}), ...event } });
        starts.delete(key);
      }
    });
    starts.forEach((event) => {
      const start = parseDate(event.timestamp);
      if (start !== null) intervals.push({ start, end: now, event: { ...event, ongoing: true } });
    });
    return intervals;
  }

  function intervalLane(interval, modelNames) {
    const event = interval.event;
    const type = String(event.type || "");
    if (type.startsWith("schedule.")) return "Scheduled";
    if (/^(agent|subagent|tool|task)\./.test(type)) return "Agents";
    if (event.model && modelNames.includes(event.model)) return event.model;
    if (modelNames.length === 1) return modelNames[0];
    return modelNames[0] || "Models";
  }

  function intervalColor(event) {
    const type = String(event.type || "");
    if (type.endsWith(".failed") || event.status === "failed") return palette.red;
    if (type.startsWith("schedule.")) return palette.amber;
    if (/^(agent|subagent|tool|task)\./.test(type)) return palette.violet;
    return palette.cyan;
  }

  function drawTimeline() {
    if (!currentState) return;
    const { context, width, height } = setupCanvas(elements.activityTimeline);
    const models = (currentState.models || []).map((model) => model.name);
    const lanes = [...models, "Agents", "Scheduled"];
    const labelWidth = Math.min(138, Math.max(102, width * .13));
    const right = 8, top = 20, bottom = 24;
    const plotWidth = Math.max(1, width - labelWidth - right);
    const laneHeight = Math.max(30, (height - top - bottom) / Math.max(1, lanes.length));
    const now = Date.now();
    const startWindow = now - 30 * 60 * 1000;

    context.font = "10px -apple-system, sans-serif";
    context.textBaseline = "middle";
    lanes.forEach((lane, index) => {
      const centerY = top + index * laneHeight + laneHeight / 2;
      context.fillStyle = palette.muted;
      context.textAlign = "left";
      const shortLane = lane.length > 20 ? `${lane.slice(0, 18)}…` : lane;
      context.fillText(shortLane, 1, centerY);
      context.strokeStyle = palette.line;
      context.beginPath();
      context.moveTo(labelWidth, top + (index + 1) * laneHeight);
      context.lineTo(width - right, top + (index + 1) * laneHeight);
      context.stroke();
    });

    context.font = "9px -apple-system, sans-serif";
    context.fillStyle = palette.faint;
    context.textAlign = "center";
    for (let minute = 0; minute <= 30; minute += 5) {
      const x = labelWidth + minute / 30 * plotWidth;
      context.strokeStyle = minute === 30 ? "rgba(104,225,245,.2)" : palette.line;
      context.beginPath();
      context.moveTo(x + .5, top - 4);
      context.lineTo(x + .5, height - bottom + 3);
      context.stroke();
      const label = minute === 30 ? "now" : `−${30 - minute}m`;
      context.fillText(label, x, height - 7);
    }

    const intervals = activityIntervals(currentState.events || [], now)
      .filter((interval) => interval.end >= startWindow && interval.start <= now);
    elements.timelineEmpty.hidden = intervals.length > 0;
    timelineHitboxes = [];

    intervals.forEach((interval) => {
      const lane = intervalLane(interval, models);
      const laneIndex = Math.max(0, lanes.indexOf(lane));
      const clippedStart = Math.max(startWindow, interval.start);
      const clippedEnd = Math.min(now, interval.end);
      const x = labelWidth + (clippedStart - startWindow) / (now - startWindow) * plotWidth;
      const endX = labelWidth + (clippedEnd - startWindow) / (now - startWindow) * plotWidth;
      const barWidth = Math.max(4, endX - x);
      const barHeight = Math.min(17, laneHeight * .48);
      const y = top + laneIndex * laneHeight + (laneHeight - barHeight) / 2;
      const color = intervalColor(interval.event);

      context.save();
      context.globalAlpha = interval.event.ongoing ? .92 : .72;
      roundedRect(context, x, y, barWidth, barHeight, 5);
      context.fillStyle = color;
      context.fill();
      if (interval.event.ongoing) {
        context.globalAlpha = .9;
        context.fillStyle = palette.text;
        context.fillRect(Math.max(x, x + barWidth - 2), y + 3, 1, barHeight - 6);
      }
      context.restore();
      timelineHitboxes.push({ x, y, width: barWidth, height: barHeight, interval, lane });
    });
  }

  function handleTimelinePointer(event) {
    const rect = elements.activityTimeline.getBoundingClientRect();
    const x = event.clientX - rect.left;
    const y = event.clientY - rect.top;
    const hit = [...timelineHitboxes].reverse().find((box) => x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height);
    if (!hit) {
      elements.timelineTooltip.classList.remove("visible");
      return;
    }
    const item = hit.interval.event;
    const duration = hit.interval.end - hit.interval.start;
    elements.timelineTooltip.innerHTML = `<strong>${escapeHTML(item.title || item.type || "Activity")}</strong><span>${escapeHTML(hit.lane)} · ${escapeHTML(durationLabel(duration))} · ${escapeHTML(item.confidence || "reported")}</span>`;
    elements.timelineTooltip.classList.add("visible");
    const tooltipWidth = elements.timelineTooltip.offsetWidth || 220;
    elements.timelineTooltip.style.left = `${Math.min(rect.width - tooltipWidth - 8, Math.max(8, x + 12))}px`;
    elements.timelineTooltip.style.top = `${Math.max(4, y - 48)}px`;
  }

  function setPaused(value) {
    paused = Boolean(value);
    elements.pauseButton.querySelector("span").textContent = paused ? "Resume" : "Pause";
    elements.pauseButton.querySelector("svg").innerHTML = paused
      ? '<path d="m8 5 11 7-11 7z"/>'
      : '<path d="M8 5v14M16 5v14"/>';
    document.querySelector(".live-pulse").style.opacity = paused ? ".28" : "1";
  }

  function showCopyConfirmation() {
    clearTimeout(copyTimer);
    elements.copyConfirmation.classList.add("visible");
    copyTimer = setTimeout(() => elements.copyConfirmation.classList.remove("visible"), 2200);
  }

  elements.refreshButton.addEventListener("click", () => post("refresh"));
  elements.pauseButton.addEventListener("click", () => post("togglePause"));
  byId("copy-bridge-button").addEventListener("click", () => {
    post("copyProxyCommand");
    showCopyConfirmation();
  });
  byId("reveal-events-button").addEventListener("click", () => post("revealEvents"));
  byId("restart-bridge-button").addEventListener("click", () => post("restartProxy"));
  byId("start-ollama-button").addEventListener("click", () => post("startOllama"));
  byId("always-on-top").addEventListener("change", (event) => post("toggleAlwaysOnTop", { enabled: event.target.checked }));
  elements.activityTimeline.addEventListener("mousemove", handleTimelinePointer);
  elements.activityTimeline.addEventListener("mouseleave", () => elements.timelineTooltip.classList.remove("visible"));
  window.addEventListener("resize", () => requestAnimationFrame(() => { drawResourceChart(); drawTimeline(); }));

  window.monitor = {
    receiveBase64(encoded) {
      try {
        const bytes = Uint8Array.from(atob(encoded), (character) => character.charCodeAt(0));
        const state = JSON.parse(new TextDecoder().decode(bytes));
        updateSnapshot(state);
      } catch (error) {
        console.error("Unable to decode monitor snapshot", error);
      }
    },
    receive(state) { updateSnapshot(state); },
    setPaused
  };
})();

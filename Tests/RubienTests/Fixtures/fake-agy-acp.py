#!/usr/bin/env python3
"""A fake `agy acp` speaking the Agent Client Protocol (JSON-RPC 2.0 over stdio), for
driving `AntigravityProviderTests` end-to-end WITHOUT the real binary (or a sign-in).

Long-lived like the real server: ONE process answers `initialize` and then any
number of session requests. Each `session/prompt` runs on its own worker thread so
the main loop keeps routing permission responses and `session/cancel`. Shapes follow
the sanitized agy 1.5.23 transcripts in Fixtures/agy-*.ndjson.

Behavior is read from `fake-agy.json` in the process cwd (the provider spawns with
cwd = the turn's workspace) at every request, so tests may rewrite it between sends.

  * `--version` prints "1.5.23" (or config-free `FAKE_AGY_VERSION`).
  * Records argv + selected environment to `fake-agy-argv.json`.
  * Appends every inbound frame to `fake-agy-log.jsonl` as {pid, kind, method, id,
    params|result} so tests can assert requests across processes.

Config keys (all optional):
  systemPromptAppend (bool, default true)   advertise the seed key in initialize
  sessionId (str)                           id for session/new (default "sess-<n>")
  newError / resumeError / loadError / promptError  {code, message}
  resumeDelayMs (int)                       wait before answering session/resume
                                            (the main loop blocks meanwhile)
  ignoreCancel (bool)                       never act on session/cancel, so a
                                            hanging prompt never settles
  configError {configId: {code, message}}   reject one set_config_option
  defaultModel (default "gemini-4-neon"), defaultThought (default "high")
  replay [updates]                          session/update payloads sent before
                                            the session/load response
  replays {sessionId: [updates]}            per-session replay (wins over replay)
  sessions [entry]                          session/list entries ({sessionId,
                                            cwd, title, updatedAt}); see
                                            HISTORY_HANDLERS below
  listPageSize (int)                        page session/list with nextCursor
  listError {code, message}                 reject session/list
  listCapability (bool, default true)       advertise sessionCapabilities.list
  turns [turn] or turn {...}                per prompt (by prompt index, last repeats):
      steps [step]   in order; a step is one of
          {"update": {...}}                 a session/update payload
          {"text": "..."}                   an agent_message_chunk
          {"permission": {toolCall}, "id": <json id>,
           "onAllow": [steps], "onDeny": [steps]}
                                            request permission and wait
          {"hang": true}                    wait for session/cancel
          {"sleepMs": n}
          {"exit": n}                       exit the process
      stopReason (default "end_turn"), usage {...}
      after [steps]                         emitted AFTER the prompt response
  authMethods [{id, name}]                  advertised by initialize (default: oauth-personal)
  authenticate {delayMs, error {code, message}, hang (bool)}
                                            how `authenticate` answers (default: {} at once).
                                            Never opens a browser: the real agy does that.
"""
import json
import os
import queue
import sys
import threading
import time

if len(sys.argv) > 1 and sys.argv[1] == "--version":
    print(os.environ.get("FAKE_AGY_VERSION", "1.5.23"))
    sys.exit(0)

OUTPUT_LOCK = threading.Lock()
LOG_LOCK = threading.Lock()
STATE_LOCK = threading.Lock()
PENDING = {}            # agent->client request id (json text) -> queue
CANCELLED = set()       # session ids with a cancel requested for the live prompt
SESSIONS = {}           # session id -> {"model":..., "thought":...}
COUNTERS = {"new": 0, "prompts": 0, "agentRequests": 0}


def write(obj):
    with OUTPUT_LOCK:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()


def respond(req_id, result):
    write({"jsonrpc": "2.0", "id": req_id, "result": result})


def respond_error(req_id, error):
    write({"jsonrpc": "2.0", "id": req_id, "error": {"code": error.get("code", -32603),
                                                      "message": error.get("message", "error")}})


def notify(method, params):
    write({"jsonrpc": "2.0", "method": method, "params": params})


def log(entry):
    entry["pid"] = os.getpid()
    with LOG_LOCK:
        with open("fake-agy-log.jsonl", "a") as handle:
            handle.write(json.dumps(entry) + "\n")
            handle.flush()


def config():
    try:
        with open("fake-agy.json") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def config_options(session_id):
    cfg = config()
    state = SESSIONS.setdefault(session_id, {
        "model": cfg.get("defaultModel", "gemini-4-neon"),
        "thought": cfg.get("defaultThought", "high"),
    })
    return [
        {"id": "model", "name": "Model", "category": "model", "type": "select",
         "currentValue": state["model"],
         "options": [{"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
                     {"value": "gemini-4-carbon", "name": "Gemini 4 Carbon"},
                     {"value": "gemini-4-hydrogen", "name": "Gemini 4 Hydrogen"}]},
        {"id": "thought_level", "name": "Thinking Level", "category": "thought_level",
         "type": "select", "currentValue": state["thought"],
         "options": [{"value": "low", "name": "Low"}, {"value": "medium", "name": "Medium"},
                     {"value": "high", "name": "High"}, {"value": "xhigh", "name": "Extra"}]},
    ]


def update(session_id, payload):
    notify("session/update", {"sessionId": session_id, "update": payload})


def run_steps(session_id, steps):
    """Returns "cancelled" if a cancel arrived, "exit" never returns."""
    for step in steps:
        with STATE_LOCK:
            if session_id in CANCELLED:
                return "cancelled"
        if "update" in step:
            update(session_id, step["update"])
        elif "text" in step:
            update(session_id, {"sessionUpdate": "agent_message_chunk",
                                "content": {"type": "text", "text": step["text"]}})
        elif "sleepMs" in step:
            time.sleep(step["sleepMs"] / 1000.0)
        elif "exit" in step:
            sys.stdout.flush()
            os._exit(step["exit"])
        elif step.get("hang"):
            while True:
                with STATE_LOCK:
                    if session_id in CANCELLED:
                        return "cancelled"
                time.sleep(0.02)
        elif "permission" in step:
            with STATE_LOCK:
                COUNTERS["agentRequests"] += 1
                req_id = step.get("id", str(COUNTERS["agentRequests"]))
            box = queue.Queue()
            PENDING[json.dumps(req_id)] = box
            write({"jsonrpc": "2.0", "id": req_id, "method": "session/request_permission",
                   "params": {"sessionId": session_id, "toolCall": step["permission"],
                              "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                                          {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
            while True:
                try:
                    result = box.get(timeout=0.02)
                    break
                except queue.Empty:
                    with STATE_LOCK:
                        cancelled = session_id in CANCELLED
                    if cancelled:
                        # Real agy keeps waiting for the client's `cancelled` answer.
                        continue
            outcome = (result or {}).get("outcome", {})
            if outcome.get("outcome") != "selected":
                return "cancelled"
            follow = step.get("onAllow", []) if outcome.get("optionId") == "allow" else step.get("onDeny", [])
            status = run_steps(session_id, follow)
            if status == "cancelled":
                return status
    return "done"


def handle_prompt(req_id, params):
    session_id = params.get("sessionId")
    with STATE_LOCK:
        index = COUNTERS["prompts"]
        COUNTERS["prompts"] += 1
        CANCELLED.discard(session_id)
    cfg = config()
    if "promptError" in cfg:
        respond_error(req_id, cfg["promptError"])
        return
    turns = cfg.get("turns") or [cfg.get("turn", {"steps": [{"text": "ok"}]})]
    turn = turns[min(index, len(turns) - 1)]
    status = run_steps(session_id, turn.get("steps", []))
    stop = "cancelled" if status == "cancelled" else turn.get("stopReason", "end_turn")
    usage = turn.get("usage", {"inputTokens": 10, "outputTokens": 5, "cachedReadTokens": 2,
                               "cachedWriteTokens": 1, "thoughtTokens": 0, "totalTokens": 15})
    respond(req_id, {"stopReason": stop, "usage": usage})
    if status != "cancelled":
        run_steps(session_id, turn.get("after", []))


DEFAULT_AUTH_METHODS = [{"id": "oauth-personal", "name": "Log in with Google"}]


def handle_authenticate(req_id, params):
    """Sign-in stand-in. The real `authenticate` opens the browser and blocks
    until its loopback callback; this one waits `delayMs` (or forever with
    `hang`, until the client kills the process) and then answers."""
    behavior = config().get("authenticate", {})
    if behavior.get("hang"):
        while True:
            time.sleep(0.05)
    time.sleep(behavior.get("delayMs", 0) / 1000.0)
    if "error" in behavior:
        respond_error(req_id, behavior["error"])
    else:
        respond(req_id, {})


def handle_session_list(req_id, params, cfg):
    """Provider History: `session/list`, paged by `listPageSize` when set."""
    if "listError" in cfg:
        respond_error(req_id, cfg["listError"])
        return
    sessions = cfg.get("sessions", [])
    size = cfg.get("listPageSize")
    if not size:
        respond(req_id, {"sessions": sessions})
        return
    start = int(params.get("cursor") or 0)
    page = {"sessions": sessions[start:start + size]}
    if start + size < len(sessions):
        page["nextCursor"] = str(start + size)
    respond(req_id, page)


# Methods handled outside the main dispatch chain (kept separate so the chain
# stays small): method -> handler(req_id, params, cfg).
HISTORY_HANDLERS = {"session/list": handle_session_list}


def main():
    with open("fake-agy-argv.json", "w") as handle:
        json.dump({"argv": sys.argv[1:], "cwd": os.getcwd(),
                   "env": {k: os.environ.get(k) for k in
                           ("AGY_CLI_DISABLE_AUTO_UPDATE", "HOME", "PATH", "RUBIEN_LIBRARY_ROOT")}},
                  handle)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        method = msg.get("method")
        req_id = msg.get("id")
        if method is None:
            log({"kind": "response", "id": req_id, "result": msg.get("result")})
            box = PENDING.pop(json.dumps(req_id), None)
            if box is not None:
                box.put(msg.get("result"))
            continue
        params = msg.get("params", {})
        log({"kind": "request" if req_id is not None else "notification",
             "method": method, "id": req_id, "params": params})
        cfg = config()
        if req_id is None:
            if method == "session/cancel" and not cfg.get("ignoreCancel"):
                with STATE_LOCK:
                    CANCELLED.add(params.get("sessionId"))
            continue
        if method in HISTORY_HANDLERS:
            HISTORY_HANDLERS[method](req_id, params, cfg)
            continue
        if method == "initialize":
            meta = {"antigravity": {"systemPrompt": {"append": True}}} if cfg.get("systemPromptAppend", True) else {}
            respond(req_id, {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": True,
                    "promptCapabilities": {"image": True, "audio": False, "embeddedContext": True},
                    "sessionCapabilities": dict({"resume": {}, "close": {}, "load": {}},
                                                **({"list": {}} if cfg.get("listCapability", True) else {})),
                    "_meta": meta,
                },
                "agentInfo": {"name": "Antigravity ACP Server", "version": "1.5.23"},
                "authMethods": cfg.get("authMethods", DEFAULT_AUTH_METHODS),
            })
        elif method == "session/new":
            if "newError" in cfg:
                respond_error(req_id, cfg["newError"])
                continue
            COUNTERS["new"] += 1
            session_id = cfg.get("sessionId") or "sess-%d-%d" % (os.getpid(), COUNTERS["new"])
            SESSIONS.pop(session_id, None)
            respond(req_id, {"sessionId": session_id, "configOptions": config_options(session_id)})
        elif method in ("session/resume", "session/load"):
            if method == "session/resume" and cfg.get("resumeDelayMs"):
                time.sleep(cfg["resumeDelayMs"] / 1000.0)
            error = cfg.get("resumeError" if method == "session/resume" else "loadError")
            if error:
                respond_error(req_id, error)
                continue
            session_id = params.get("sessionId")
            SESSIONS.pop(session_id, None)  # reattach resets model and thinking level
            if method == "session/load":
                for payload in cfg.get("replays", {}).get(session_id, cfg.get("replay", [])):
                    update(session_id, payload)
            respond(req_id, {"configOptions": config_options(session_id)})
        elif method == "session/set_config_option":
            session_id = params.get("sessionId")
            config_id = params.get("configId")
            error = cfg.get("configError", {}).get(config_id)
            if error:
                respond_error(req_id, error)
                continue
            config_options(session_id)
            SESSIONS[session_id]["model" if config_id == "model" else "thought"] = params.get("value")
            options = config_options(session_id)
            update(session_id, {"sessionUpdate": "config_option_update", "configOptions": options})
            respond(req_id, {"configOptions": options})
        elif method == "session/close":
            respond(req_id, {})
        elif method == "session/prompt":
            threading.Thread(target=handle_prompt, args=(req_id, params), daemon=True).start()
        elif method == "authenticate":
            threading.Thread(target=handle_authenticate, args=(req_id, params), daemon=True).start()
        else:
            respond_error(req_id, {"code": -32601, "message": "Method not found"})


if __name__ == "__main__":
    main()

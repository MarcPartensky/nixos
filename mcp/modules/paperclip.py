"""Paperclip tools for mcp-host (REST API on loopback, stdlib only).

Why this module rather than Paperclip's own MCP server (`/mcp/paperclip`):
that one is real, official and OAuth 2.1, but it exposes 11 task-level tools
(read + create_task + add_comment) and its OAuth metadata/token endpoints sit
behind the Pangolin SSO door, so an MCP client cannot even reach them. This
module talks to the REST API instead, which is the COMPLETE surface (agents,
tasks, runs, logs, approvals, routines, budgets, documents, ai-connections)
and which grants the board implicitly to a loopback caller in local_trusted
mode: no token, no account, no OAuth dance.

Writes are guarded by PAPERCLIP_ALLOW_WRITES (default 1) and named after the
thing they change, so a typo cannot silently start an agent.

Env: PAPERCLIP_URL (default http://127.0.0.1:3100), PAPERCLIP_COMPANY (default
company id; otherwise the only company is used), PAPERCLIP_TIMEOUT (default
20 s), PAPERCLIP_ALLOW_WRITES (default 1).
"""

import json
import os
import urllib.error
import urllib.parse
import urllib.request

try:
    from fastmcp.tools import tool
except Exception:  # test outside mcp-host: neutral decorator

    def tool(fn=None, **_kw):
        if fn is not None:
            return fn
        return lambda f: f


BASE = os.environ.get("PAPERCLIP_URL", "http://127.0.0.1:3100").rstrip("/")
COMPANY = os.environ.get("PAPERCLIP_COMPANY", "")
TIMEOUT = float(os.environ.get("PAPERCLIP_TIMEOUT", "20"))
ALLOW_WRITES = os.environ.get("PAPERCLIP_ALLOW_WRITES", "1") not in ("0", "false", "")

ISSUE_STATUSES = ["backlog", "todo", "in_progress", "in_review", "blocked", "done"]
AGENT_ACTIONS = {
    "pause": "POST /api/agents/{id}/pause",
    "resume": "POST /api/agents/{id}/resume",
    "wakeup": "POST /api/agents/{id}/wakeup",
    "clear-error": "POST /api/agents/{id}/clear-error",
    "lifecycle-retry": "POST /api/agents/{id}/lifecycle/retry",
    "terminate": "POST /api/agents/{id}/terminate",
}
APPROVAL_DECISIONS = {
    "approve": "POST /api/approvals/{id}/approve",
    "reject": "POST /api/approvals/{id}/reject",
    "request-revision": "POST /api/approvals/{id}/request-revision",
    "cancel": "POST /api/approvals/{id}/cancel",
}

# Never route through a proxy: the API lives on loopback and http_proxy in the
# environment turns these calls into 502s.
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _call(path, payload=None, method=None, params=None):
    """Call the REST API and return the decoded JSON (empty dict when empty)."""
    url = BASE + path
    if params:
        url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(
        url, data=data, method=method or ("POST" if data is not None else "GET")
    )
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with _OPENER.open(req, timeout=TIMEOUT) as resp:
            body = resp.read()
            return json.loads(body) if body.strip() else {}
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")[:400]
        raise RuntimeError(f"Paperclip {method or 'GET'} {path} -> HTTP {exc.code} {detail}") from None
    except urllib.error.URLError as exc:
        raise RuntimeError(f"Paperclip unreachable at {BASE}: {exc.reason}") from None


def _write_guard(what):
    if not ALLOW_WRITES:
        raise RuntimeError(f"write refused (PAPERCLIP_ALLOW_WRITES=0): {what}")


def _company(company_id=None):
    """Resolve a company from an id, a name ("Partensky") or an issue prefix ("PAR").

    With nothing given: PAPERCLIP_COMPANY, else the only company when there is one.
    """
    wanted = company_id or COMPANY
    if wanted:
        companies = _call("/api/companies")
        for c in companies:
            if wanted in (c.get("id"), c.get("name"), c.get("issuePrefix")):
                return c["id"]
        for c in companies:
            if wanted.lower() in ((c.get("name") or "").lower(), (c.get("issuePrefix") or "").lower()):
                return c["id"]
        raise RuntimeError(
            f"unknown company {wanted!r}; known: "
            + ", ".join(f"{c['name']}={c['id']}" for c in companies)
        )
    companies = _call("/api/companies")
    if len(companies) == 1:
        return companies[0]["id"]
    names = ", ".join(f"{c['name']}={c['id']}" for c in companies)
    raise RuntimeError(f"several companies, pass company_id (id, name or prefix): {names}")


def _agent_view(a, full=False):
    cfg = a.get("adapterConfig") or {}
    hb = (a.get("runtimeConfig") or {}).get("heartbeat") or {}
    view = {
        "id": a.get("id"),
        "name": a.get("name"),
        "role": a.get("role"),
        "title": a.get("title"),
        "status": a.get("status"),
        "lifecycle_state": a.get("lifecycleState"),
        "lifecycle_error": a.get("lifecycleError"),
        "adapter": a.get("adapterType"),
        "model": cfg.get("model"),
        "heartbeat_enabled": hb.get("enabled"),
        "heartbeat_max_concurrent": hb.get("maxConcurrentRuns"),
        "last_heartbeat_at": a.get("lastHeartbeatAt"),
        "spent_monthly_cents": a.get("spentMonthlyCents"),
        "budget_monthly_cents": a.get("budgetMonthlyCents"),
        "pause_reason": a.get("pauseReason"),
    }
    if full:
        view["adapter_config"] = cfg
        view["runtime_config"] = a.get("runtimeConfig")
        view["permissions"] = a.get("permissions")
        view["reports_to"] = a.get("reportsTo")
        view["created_at"] = a.get("createdAt")
    return view


def _issue_view(i, full=False):
    view = {
        "id": i.get("id"),
        "identifier": i.get("identifier"),
        "title": i.get("title"),
        "status": i.get("status"),
        "priority": i.get("priority"),
        "assignee_agent_id": i.get("assigneeAgentId"),
        "assignee_user_id": i.get("assigneeUserId"),
        "project_id": i.get("projectId"),
        "parent_id": i.get("parentId"),
        "updated_at": i.get("updatedAt"),
    }
    if full:
        view["description"] = i.get("description")
        view["work_mode"] = i.get("workMode")
        view["review_policy"] = i.get("reviewPolicy")
        view["execution_run_id"] = i.get("executionRunId")
        view["created_at"] = i.get("createdAt")
    return view


def _run_view(r, full=False):
    view = {
        "id": r.get("id"),
        "status": r.get("status"),
        "agent_id": r.get("agentId"),
        "issue_id": r.get("issueId"),
        "started_at": r.get("startedAt"),
        "finished_at": r.get("finishedAt"),
        "error": r.get("error"),
        "input_tokens": r.get("inputTokens"),
        "output_tokens": r.get("outputTokens"),
        "cost_usd": r.get("costUsd"),
    }
    if full:
        view["invocation_source"] = r.get("invocationSource")
        view["exit_code"] = r.get("exitCode")
        view["signal"] = r.get("signal")
        view["stderr_excerpt"] = (r.get("stderrExcerpt") or "")[:800]
        view["log_bytes"] = r.get("logBytes")
        view["retry_of_run_id"] = r.get("retryOfRunId")
    return view


# ---------------------------------------------------------------- read


@tool
def paperclip_status() -> dict:
    """Paperclip instance: version, deployment mode, database backups, companies."""
    health = _call("/api/health")
    companies = _call("/api/companies")
    return {
        "version": health.get("version"),
        "deployment_mode": health.get("deploymentMode"),
        "exposure": health.get("deploymentExposure"),
        "auth_ready": health.get("authReady"),
        "startup_recovery": (health.get("startupRecovery") or {}).get("phase"),
        "database_backup": {
            "enabled": (health.get("databaseBackup") or {}).get("enabled"),
            "status": (health.get("databaseBackup") or {}).get("status"),
            "latest": ((health.get("databaseBackup") or {}).get("latestBackup") or {}).get("name"),
            "age_hours": ((health.get("databaseBackup") or {}).get("latestBackup") or {}).get("ageHours"),
        },
        "companies": [
            {"id": c.get("id"), "name": c.get("name"), "prefix": c.get("issuePrefix"), "status": c.get("status")}
            for c in companies
        ],
    }


@tool
def paperclip_companies() -> dict:
    """List the companies (workspaces) on this Paperclip instance."""
    return {
        "companies": [
            {
                "id": c.get("id"),
                "name": c.get("name"),
                "prefix": c.get("issuePrefix"),
                "status": c.get("status"),
                "issues_created": c.get("issueCounter"),
                "budget_monthly_cents": c.get("budgetMonthlyCents"),
                "spent_monthly_cents": c.get("spentMonthlyCents"),
            }
            for c in _call("/api/companies")
        ]
    }


@tool
def paperclip_agents(company_id: str = "") -> dict:
    """List the agents of a company with availability, adapter, model and heartbeat state."""
    co = _company(company_id)
    agents = _call(f"/api/companies/{co}/agents")
    return {"company_id": co, "count": len(agents), "agents": [_agent_view(a) for a in agents]}


@tool
def paperclip_agent(agent_id: str) -> dict:
    """Read one agent in full: adapter config, runtime config, permissions, spend."""
    return _agent_view(_call(f"/api/agents/{agent_id}"), full=True)


@tool
def paperclip_projects(company_id: str = "") -> dict:
    """List the projects of a company."""
    co = _company(company_id)
    projects = _call(f"/api/companies/{co}/projects")
    return {
        "company_id": co,
        "projects": [
            {"id": p.get("id"), "name": p.get("name"), "status": p.get("status"), "icon": p.get("icon")}
            for p in projects
        ],
    }


@tool
def paperclip_issues(
    company_id: str = "",
    status: str = "",
    assignee_agent_id: str = "",
    query: str = "",
    limit: int = 30,
) -> dict:
    """List/search tasks. status is one of backlog,todo,in_progress,in_review,blocked,done
    (comma-separated for several); query filters on title/identifier."""
    co = _company(company_id)
    issues = _call(f"/api/companies/{co}/issues")
    wanted = [s.strip() for s in status.split(",") if s.strip()]
    q = query.lower().strip()
    rows = []
    for i in issues:
        if wanted and i.get("status") not in wanted:
            continue
        if assignee_agent_id and i.get("assigneeAgentId") != assignee_agent_id:
            continue
        if q and q not in (i.get("title") or "").lower() and q not in (i.get("identifier") or "").lower():
            continue
        rows.append(_issue_view(i))
    rows.sort(key=lambda r: r.get("updated_at") or "", reverse=True)
    return {"company_id": co, "total_matching": len(rows), "returned": min(len(rows), int(limit)), "issues": rows[: int(limit)]}


@tool
def paperclip_issue(issue_id: str, comments: int = 10) -> dict:
    """Read one task: fields, recent comments (with author type) and pending questions."""
    issue = _call(f"/api/issues/{issue_id}")
    view = _issue_view(issue, full=True)
    try:
        rows = _call(f"/api/issues/{issue_id}/comments")
    except RuntimeError:
        rows = []
    view["comments"] = [
        {
            "at": c.get("createdAt"),
            "author_type": c.get("authorType"),
            "author_agent_id": c.get("derivedAuthorAgentId") or c.get("authorAgentId"),
            "run_id": c.get("createdByRunId"),
            "body": (c.get("body") or "")[:1200],
        }
        for c in rows[-int(comments):]
    ] if comments else []
    return view


@tool
def paperclip_issue_runs(issue_id: str) -> dict:
    """Every agent run attached to a task, newest first."""
    rows = _call(f"/api/issues/{issue_id}/runs")
    if isinstance(rows, dict):
        rows = rows.get("runs") or rows.get("items") or []
    return {"issue_id": issue_id, "runs": [_run_view(r) for r in rows]}


@tool
def paperclip_runs(company_id: str = "", limit: int = 10) -> dict:
    """Recent agent runs of a company (status, tokens, cost, error)."""
    co = _company(company_id)
    rows = _call(f"/api/companies/{co}/heartbeat-runs", params={"limit": int(limit)})
    return {"company_id": co, "runs": [_run_view(r) for r in rows]}


@tool
def paperclip_run(run_id: str) -> dict:
    """Read one run in full (exit code, stderr excerpt, log size, retry chain)."""
    return _run_view(_call(f"/api/heartbeat-runs/{run_id}"), full=True)


@tool
def paperclip_run_log(run_id: str, tail: int = 200) -> dict:
    """Read the NDJSON event log of a run (one event per line), last `tail` lines."""
    data = _call(f"/api/heartbeat-runs/{run_id}/log")
    content = data.get("content") if isinstance(data, dict) else ""
    lines = (content or "").splitlines()
    return {
        "run_id": run_id,
        "lines_total": len(lines),
        "lines_returned": min(len(lines), int(tail)),
        "log": lines[-int(tail):],
    }


@tool
def paperclip_approvals(company_id: str = "") -> dict:
    """Pending approvals of a company (decisions are made with paperclip_approval_decide)."""
    co = _company(company_id)
    rows = _call(f"/api/companies/{co}/approvals")
    return {"company_id": co, "count": len(rows), "approvals": rows}


@tool
def paperclip_routines(company_id: str = "") -> dict:
    """Scheduled routines of a company, with their last runs."""
    co = _company(company_id)
    rows = _call(f"/api/companies/{co}/routines")
    return {"company_id": co, "count": len(rows), "routines": rows}


@tool
def paperclip_documents(issue_id: str) -> dict:
    """List the documents (plan, report, ...) attached to a task."""
    rows = _call(f"/api/issues/{issue_id}/documents")
    if isinstance(rows, dict):
        rows = rows.get("documents") or rows.get("items") or []
    return {
        "issue_id": issue_id,
        "documents": [
            {"key": d.get("key"), "title": d.get("title"), "bytes": d.get("bytes"), "updated_at": d.get("updatedAt")}
            for d in rows
        ],
    }


@tool
def paperclip_document(issue_id: str, key: str) -> dict:
    """Read one task document by key (plan, report, ...)."""
    return _call(f"/api/issues/{issue_id}/documents/{urllib.parse.quote(key, safe='')}")


@tool
def paperclip_cost(issue_id: str) -> dict:
    """Token and dollar cost summary of a task."""
    return _call(f"/api/issues/{issue_id}/cost-summary")


@tool
def paperclip_connections(company_id: str = "") -> dict:
    """AI connections of a company: which providers/models agents can use (no secret shown)."""
    co = _company(company_id)
    data = _call(f"/api/companies/{co}/ai-connections")
    rows = data.get("connections") if isinstance(data, dict) else data
    return {
        "company_id": co,
        "can_manage": (data.get("canManageConnections") if isinstance(data, dict) else None),
        "connections": [
            {
                "id": c.get("id"),
                "provider": c.get("provider"),
                "method": c.get("method"),
                "status": c.get("status"),
                "label": c.get("label") or c.get("name"),
            }
            for c in (rows or [])
        ],
    }


# ---------------------------------------------------------------- write


@tool
def paperclip_issue_create(
    title: str,
    description: str = "",
    company_id: str = "",
    assignee_agent_id: str = "",
    project_id: str = "",
    parent_issue_id: str = "",
    priority: str = "",
) -> dict:
    """Create a task; assigning an agent wakes it up immediately."""
    _write_guard("issue create")
    co = _company(company_id)
    payload = {"title": title, "description": description}
    if assignee_agent_id:
        payload["assigneeAgentId"] = assignee_agent_id
    if project_id:
        payload["projectId"] = project_id
    if parent_issue_id:
        payload["parentId"] = parent_issue_id
    if priority:
        payload["priority"] = priority
    created = _call(f"/api/companies/{co}/issues", payload)
    return _issue_view(created, full=True)


@tool
def paperclip_issue_comment(issue_id: str, body: str) -> dict:
    """Post a comment on a task (this is how an agent is steered mid-run)."""
    _write_guard("issue comment")
    created = _call(f"/api/issues/{issue_id}/comments", {"body": body})
    return {"id": created.get("id"), "created_at": created.get("createdAt"), "issue_id": issue_id}


@tool
def paperclip_issue_status(issue_id: str, status: str) -> dict:
    """Change a task status: backlog, todo, in_progress, in_review, blocked, done."""
    _write_guard("issue status")
    if status not in ISSUE_STATUSES:
        raise RuntimeError(f"status must be one of {ISSUE_STATUSES}")
    updated = _call(f"/api/issues/{issue_id}", {"status": status}, method="PATCH")
    return _issue_view(updated, full=True)


@tool
def paperclip_issue_retry(issue_id: str, observed_run_id: str, idempotency_key: str = "") -> dict:
    """Retry a failed run of a task (needs the failed run id, as the UI does)."""
    _write_guard("issue retry")
    payload = {"observedRunId": observed_run_id}
    if idempotency_key:
        payload["idempotencyKey"] = idempotency_key
    return _call(f"/api/issues/{issue_id}/retry", payload)


@tool
def paperclip_run_cancel(run_id: str) -> dict:
    """Cancel a run. Verify with paperclip_run: a cancelled run can stay 'running' if its
    child process outlived the pod."""
    _write_guard("run cancel")
    return _call(f"/api/heartbeat-runs/{run_id}/cancel", {})


@tool
def paperclip_agent_action(agent_id: str, action: str) -> dict:
    """Agent control: pause, resume, wakeup, clear-error, lifecycle-retry, terminate."""
    _write_guard(f"agent {action}")
    if action not in AGENT_ACTIONS:
        raise RuntimeError(f"action must be one of {sorted(AGENT_ACTIONS)}")
    path = AGENT_ACTIONS[action].split(" ", 1)[1].replace("{id}", agent_id)
    _call(path, {})
    return _agent_view(_call(f"/api/agents/{agent_id}"))


@tool
def paperclip_agent_create(
    name: str,
    adapter_type: str = "opencode_local",
    adapter_config: str = "{}",
    company_id: str = "",
    role: str = "engineer",
    title: str = "",
    runtime_config: str = "",
) -> dict:
    """Create an agent. adapter_config/runtime_config are JSON strings (model, cwd, timeoutSec,
    heartbeat). Only use adapter types the image really ships: hermes_gateway, opencode_local."""
    _write_guard("agent create")
    co = _company(company_id)
    payload = {
        "name": name,
        "role": role,
        "title": title or name,
        "adapterType": adapter_type,
        "adapterConfig": json.loads(adapter_config or "{}"),
    }
    if runtime_config:
        payload["runtimeConfig"] = json.loads(runtime_config)
    created = _call(f"/api/companies/{co}/agents", payload)
    return _agent_view(created, full=True)


@tool
def paperclip_approval_decide(approval_id: str, decision: str, body: str = "") -> dict:
    """Decide an approval: approve, reject, request-revision, cancel (optional comment body)."""
    _write_guard(f"approval {decision}")
    if decision not in APPROVAL_DECISIONS:
        raise RuntimeError(f"decision must be one of {sorted(APPROVAL_DECISIONS)}")
    path = APPROVAL_DECISIONS[decision].split(" ", 1)[1].replace("{id}", approval_id)
    payload = {"body": body} if body else {}
    try:
        return _call(path, payload)
    except RuntimeError as exc:
        if "HTTP 400" in str(exc) and body:
            return _call(path, {})
        raise


@tool
def paperclip_api(method: str, path: str, body: str = "{}") -> dict:
    """Escape hatch to any REST route the tools above do not cover (e.g.
    POST /api/routines/{id}/run). path must start with /api/. body is a JSON string."""
    if not path.startswith("/api/"):
        raise RuntimeError("path must start with /api/")
    method = method.upper()
    if method not in ("GET", "POST", "PATCH", "PUT", "DELETE"):
        raise RuntimeError("method must be GET, POST, PATCH, PUT or DELETE")
    payload = None if method == "GET" else json.loads(body or "{}")
    if payload is not None:
        _write_guard(f"{method} {path}")
    return _call(path, payload, method=method)

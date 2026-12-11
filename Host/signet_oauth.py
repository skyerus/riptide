"""Host-side bridge between Riptide ACP clients and local Agent Signet control plane."""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import re
import urllib.parse

from purchase_approval import PurchaseBridgeConfig, _http_json, default_config

SIGNET_OAUTH_STATUS = "_riptide/signet/status"
SIGNET_OAUTH_START = "_riptide/signet/oauth/start"
SIGNET_OAUTH_COMPLETE = "_riptide/signet/oauth/complete"
SIGNET_OVERVIEW = "_riptide/signet/overview"
SIGNET_OAUTH_CLIENT_SAVE = "_riptide/signet/oauth/client/save"
SIGNET_CONNECT = "_riptide/signet/connect"
SIGNET_DISCONNECT = "_riptide/signet/disconnect"
SIGNET_AGENT_GRANTS = "_riptide/signet/agent/grants"
SIGNET_AGENT_CREATE = "_riptide/signet/agent/create"
SIGNET_JUDGE_UPDATE = "_riptide/signet/judge/update"
SIGNET_JUDGE_TEST = "_riptide/signet/judge/test"
SIGNET_ESCALATION_RESOLVE = "_riptide/signet/escalation/resolve"
SIGNET_REDIRECT_URI = "riptide://signet/oauth/callback"
SIGNET_OAUTH_CALLBACK_PATH = "/signet/oauth/callback"
DEFAULT_DAEMON_CONFIG_PATH = Path("/etc/riptide/acp-daemon.json")


def resolve_default_redirect_uri(daemon_config_path: Path = DEFAULT_DAEMON_CONFIG_PATH) -> str:
    """Resolve the public HTTPS OAuth callback bounce URL (preferred by Google/Slack/FreeAgent) when configured."""
    env_uri = os.environ.get("SIGNET_OAUTH_REDIRECT_URI", "").strip()
    if env_uri.startswith(("https://", "riptide://", "http://127.0.0.1", "http://localhost")):
        return env_uri
    try:
        if daemon_config_path.is_file():
            raw = json.loads(daemon_config_path.read_text(encoding="utf-8"))
            ws_url = str(raw.get("wsMuxUrl") or "").strip() if isinstance(raw, dict) else ""
            if ws_url:
                parsed = urllib.parse.urlparse(ws_url)
                if parsed.scheme == "wss" and parsed.hostname:
                    port = f":{parsed.port}" if parsed.port else ""
                    return f"https://{parsed.hostname}{port}{SIGNET_OAUTH_CALLBACK_PATH}"
    except (OSError, ValueError):
        pass
    return SIGNET_REDIRECT_URI

SIGNET_RPC_PARAMS: dict[str, set[str]] = {
    SIGNET_OAUTH_STATUS: set(),
    SIGNET_OAUTH_START: {"integrationId", "instanceId", "label", "scopes", "redirectUri", "grantAgentId", "oauthClientKey"},
    SIGNET_OAUTH_COMPLETE: {"state", "code", "grantAgentId"},
    SIGNET_OVERVIEW: set(),
    SIGNET_OAUTH_CLIENT_SAVE: {"integrationId", "clientId", "clientSecret"},
    SIGNET_CONNECT: {"integrationId", "instanceId", "label", "authType", "token", "url", "transport", "grantAgentId"},
    SIGNET_DISCONNECT: {"upstreamId", "deleteAccount"},
    SIGNET_AGENT_GRANTS: {"agentId", "grants"},
    SIGNET_AGENT_CREATE: {"id", "name", "description", "grants", "escalationMode"},
    SIGNET_JUDGE_UPDATE: {"provider", "model", "baseUrl", "timeoutSeconds"},
    SIGNET_JUDGE_TEST: set(),
    SIGNET_ESCALATION_RESOLVE: {"escalationId", "approve", "note"},
}

SAFE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
STATE_RE = re.compile(r"^[A-Za-z0-9._-]{12,256}$")


def _format_instance(inst: dict) -> dict:
    raw_scopes = inst.get("scopes")
    scopes: list[str] = []
    if isinstance(raw_scopes, list):
        scopes = [str(s).strip() for s in raw_scopes if isinstance(s, str) and s.strip()]
    elif isinstance(raw_scopes, str) and raw_scopes.strip():
        scopes = [s.strip() for s in re.split(r"[\s,]+", raw_scopes.strip()) if s.strip()]
    return {
        "upstreamId": str(inst.get("upstream_id") or ""),
        "integrationId": str(inst.get("integration_id") or ""),
        "instanceId": str(inst.get("instance_id") or "default"),
        "accountId": str(inst.get("account_id") or ""),
        "label": str(inst.get("label") or ""),
        "transport": str(inst.get("transport") or "http"),
        "url": str(inst.get("url") or ""),
        "authType": str(inst.get("auth_type") or ""),
        "scopes": scopes,
        "oauthClientKey": str(inst.get("oauth_client_key") or ""),
        "clientIdPreview": str(inst.get("client_id_preview") or ""),
    }


def _format_oauth_client(raw: dict) -> dict:
    return {
        "id": str(raw.get("id") or ""),
        "label": str(raw.get("label") or raw.get("id") or ""),
        "source": str(raw.get("source") or ""),
        "clientIdPreview": str(raw.get("client_id_preview") or ""),
        "instanceHint": str(raw.get("instance_hint") or ""),
    }


def _format_provider(raw: dict) -> dict:
    connected = [_format_instance(inst) for inst in (raw.get("connected_instances") or []) if isinstance(inst, dict)]
    clients = [_format_oauth_client(c) for c in (raw.get("available_clients") or []) if isinstance(c, dict) and c.get("id")]
    return {
        "id": str(raw.get("id") or ""),
        "name": str(raw.get("name") or ""),
        "description": str(raw.get("description") or ""),
        "defaultScopes": str(raw.get("default_scopes") or ""),
        "configured": bool(raw.get("configured", False)),
        "credentialSource": str(raw.get("credential_source") or ""),
        "availableClients": clients,
        "connectedInstances": connected,
    }


def _format_catalog_item(raw: dict) -> dict:
    connected = [_format_instance(inst) for inst in (raw.get("connected_instances") or []) if isinstance(inst, dict)]
    clients = [_format_oauth_client(c) for c in (raw.get("available_clients") or []) if isinstance(c, dict) and c.get("id")]
    return {
        "id": str(raw.get("id") or ""),
        "name": str(raw.get("name") or ""),
        "description": str(raw.get("description") or ""),
        "category": str(raw.get("category") or "integrations"),
        "supportsOAuth": bool(raw.get("supports_oauth", False)),
        "oauthConfigured": bool(raw.get("oauth_configured", False)),
        "oauthCredentialSource": str(raw.get("oauth_credential_source") or ""),
        "availableClients": clients,
        "defaultScopes": str(raw.get("default_scopes") or ""),
        "supportsToken": bool(raw.get("supports_token", False)),
        "tokenLabel": str(raw.get("token_label") or "API Key"),
        "authType": str(raw.get("auth_type") or "api_key"),
        "defaultTransport": str(raw.get("default_transport") or "http"),
        "defaultUrl": str(raw.get("default_url") or ""),
        "connectedInstances": connected,
    }


def _format_account(raw: dict) -> dict:
    return {
        "accountId": str(raw.get("account_id") or ""),
        "provider": str(raw.get("provider") or ""),
        "label": str(raw.get("label") or ""),
        "authType": str(raw.get("auth_type") or ""),
        "upstreams": [str(u) for u in (raw.get("upstreams") or []) if isinstance(u, str)],
    }


def _format_agent(raw: dict) -> dict:
    grants = []
    for g in raw.get("grants") or []:
        if not isinstance(g, dict):
            continue
        if g.get("integration"):
            grants.append({"integration": str(g.get("integration")), "instance": str(g.get("instance") or "*")})
        elif g.get("upstream"):
            up = str(g.get("upstream"))
            if "/" in up:
                integ, inst = up.split("/", 1)
                grants.append({"integration": integ, "instance": inst})
            else:
                grants.append({"integration": up, "instance": "*"})
    return {
        "id": str(raw.get("id") or ""),
        "name": str(raw.get("name") or raw.get("id") or ""),
        "description": str(raw.get("description") or ""),
        "grants": grants,
        "escalationMode": str(raw.get("escalation_mode") or "conversational_deny"),
        "enforceLease": bool(raw.get("enforce_lease", True)),
        "revoked": bool(raw.get("revoked", False)),
    }


def _format_escalation(raw: dict) -> dict:
    return {
        "id": str(raw.get("id") or ""),
        "agentId": str(raw.get("agent_id") or ""),
        "toolUri": str(raw.get("tool_uri") or ""),
        "reason": str(raw.get("reason") or raw.get("plain_english_reason") or ""),
        "status": str(raw.get("status") or "pending"),
        "createdAt": float(raw.get("created_at") or 0.0),
    }


def _format_audit(raw: dict) -> dict:
    return {
        "id": str(raw.get("id") or ""),
        "agentId": str(raw.get("agent_id") or ""),
        "action": str(raw.get("action") or raw.get("event_type") or ""),
        "target": str(raw.get("target") or raw.get("tool_uri") or ""),
        "decision": str(raw.get("decision") or ""),
        "reason": str(raw.get("reason") or ""),
        "createdAt": float(raw.get("created_at") or raw.get("timestamp") or 0.0),
    }


def read_signet_status_sync(config: PurchaseBridgeConfig) -> dict:
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "hubOnline": False, "error": "Agent Signet admin token is not configured."}
    status, body = _http_json(f"{config.base_url}/admin/api/oauth/providers", token, None)
    if status != 200 or not body.get("ok"):
        return {
            "ok": False,
            "hubOnline": status != 503,
            "error": str(body.get("error") or f"Agent Signet returned HTTP {status}."),
        }
    providers = [_format_provider(p) for p in (body.get("providers") or []) if isinstance(p, dict)]
    accounts = [_format_account(a) for a in (body.get("accounts") or []) if isinstance(a, dict)]
    return {
        "ok": True,
        "hubOnline": True,
        "redirectUri": resolve_default_redirect_uri(),
        "providers": providers,
        "accounts": accounts,
    }


def read_signet_overview_sync(config: PurchaseBridgeConfig) -> dict:
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "hubOnline": False, "error": "Agent Signet is not reachable from this connection."}
    status, body = _http_json(f"{config.base_url}/admin/api/mobile/overview", token, None)
    if status != 200 or not body.get("ok"):
        return {
            "ok": False,
            "hubOnline": status != 503,
            "error": str(body.get("error") or f"Agent Signet returned HTTP {status}."),
        }
    judge_wrap = body.get("judge") if isinstance(body.get("judge"), dict) else {}
    jcfg = judge_wrap.get("judge") if isinstance(judge_wrap.get("judge"), dict) else {}
    avail = []
    for p in judge_wrap.get("available_providers") or []:
        if isinstance(p, dict):
            avail.append({
                "id": str(p.get("id") or p.get("provider") or ""),
                "name": str(p.get("name") or p.get("label") or p.get("id") or ""),
                "available": bool(p.get("available", True)),
                "defaultModel": str(p.get("default_model") or p.get("model") or ""),
            })
        elif isinstance(p, str):
            avail.append({"id": p, "name": p, "available": True, "defaultModel": ""})
    health = body.get("health") if isinstance(body.get("health"), dict) else {}
    return {
        "ok": True,
        "hubOnline": True,
        "redirectUri": resolve_default_redirect_uri(),
        "health": {
            "status": str(health.get("status") or "ok"),
            "integrations": int(health.get("integrations") or 0),
            "accounts": int(health.get("accounts") or 0),
            "upstreams": int(health.get("upstreams") or 0),
            "agents": int(health.get("agents") or 0),
            "pendingEscalations": int(health.get("pending_escalations") or 0),
        },
        "catalog": [_format_catalog_item(c) for c in (body.get("catalog") or []) if isinstance(c, dict)],
        "providers": [_format_provider(p) for p in (body.get("providers") or []) if isinstance(p, dict)],
        "accounts": [_format_account(a) for a in (body.get("accounts") or []) if isinstance(a, dict)],
        "upstreams": [_format_instance(u) for u in (body.get("upstreams") or []) if isinstance(u, dict)],
        "agents": [_format_agent(a) for a in (body.get("agents") or []) if isinstance(a, dict)],
        "judge": {
            "provider": str(jcfg.get("provider") or ""),
            "model": str(jcfg.get("model") or ""),
            "baseUrl": str(jcfg.get("base_url") or ""),
            "timeoutSeconds": float(jcfg.get("timeout_seconds") or 15.0),
            "availableProviders": avail,
        },
        "escalations": [_format_escalation(e) for e in (body.get("escalations") or []) if isinstance(e, dict)],
        "audit": [_format_audit(a) for a in (body.get("audit") or []) if isinstance(a, dict)],
    }


def save_signet_oauth_client_sync(
    config: PurchaseBridgeConfig,
    *,
    integration_id: str,
    client_id: str,
    client_secret: str = "",
) -> dict:
    integ = str(integration_id or "").strip().lower()
    cid = str(client_id or "").strip()
    if not SAFE_ID_RE.fullmatch(integ):
        return {"ok": False, "error": "Invalid integrationId."}
    if not cid:
        return {"ok": False, "error": "OAuth Client ID is required."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    status, body = _http_json(
        f"{config.base_url}/admin/api/oauth/clients",
        token,
        {"integration_id": integ, "client_id": cid, "client_secret": str(client_secret or "").strip()},
    )
    if status != 200 or not body.get("ok"):
        return {"ok": False, "error": str(body.get("error") or f"Could not save OAuth client (HTTP {status}).")}
    client = body.get("client") if isinstance(body.get("client"), dict) else {}
    return {
        "ok": True,
        "integrationId": str(client.get("integration_id") or integ),
        "clientId": str(client.get("client_id") or cid),
        "hasClientSecret": bool(client.get("has_client_secret", False)),
    }


def connect_signet_direct_sync(
    config: PurchaseBridgeConfig,
    *,
    integration_id: str,
    instance_id: str = "personal",
    label: str = "",
    auth_type: str = "",
    token_value: str = "",
    url: str = "",
    transport: str = "",
    grant_agent_id: str = "*",
) -> dict:
    integ = str(integration_id or "").strip().lower()
    inst = str(instance_id or "personal").strip().lower()
    if not SAFE_ID_RE.fullmatch(integ):
        return {"ok": False, "error": "Invalid integrationId."}
    if not SAFE_ID_RE.fullmatch(inst):
        return {"ok": False, "error": "Invalid instanceId."}
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    payload = {
        "integration_id": integ,
        "instance_id": inst,
        "label": str(label or "").strip(),
        "auth_type": str(auth_type or "").strip(),
        "token": str(token_value or "").strip(),
        "url": str(url or "").strip(),
        "transport": str(transport or "").strip(),
        "grant_agent_id": str(grant_agent_id if grant_agent_id is not None else "*").strip(),
    }
    status, body = _http_json(f"{config.base_url}/admin/api/connections", admin_tok, payload)
    if status != 200 or not body.get("ok"):
        return {"ok": False, "error": str(body.get("error") or f"Could not connect integration (HTTP {status}).")}
    return {
        "ok": True,
        "accountId": str(body.get("account_id") or ""),
        "integrationId": str(body.get("integration_id") or integ),
        "instanceId": str(body.get("instance_id") or inst),
        "upstreamId": str(body.get("upstream_id") or f"{integ}/{inst}"),
        "label": str(body.get("label") or ""),
        "authType": str(body.get("auth_type") or ""),
        "grantedAgents": [str(a) for a in (body.get("granted_agents") or []) if isinstance(a, str)],
    }


def disconnect_signet_sync(config: PurchaseBridgeConfig, *, upstream_id: str, delete_account: bool = True) -> dict:
    uid = str(upstream_id or "").strip()
    if not uid or "/" not in uid:
        return {"ok": False, "error": "Invalid upstreamId."}
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    status, body = _http_json(
        f"{config.base_url}/admin/api/connections/disconnect",
        admin_tok,
        {"upstream_id": uid, "delete_account": bool(delete_account)},
    )
    if status != 200 or not body.get("ok"):
        return {"ok": False, "error": str(body.get("error") or f"Could not disconnect (HTTP {status}).")}
    return {
        "ok": True,
        "upstreamId": str(body.get("upstream_id") or uid),
        "deletedUpstream": bool(body.get("deleted_upstream", False)),
        "deletedAccount": bool(body.get("deleted_account", False)),
    }


def update_signet_agent_grants_sync(config: PurchaseBridgeConfig, *, agent_id: str, grants: list) -> dict:
    aid = str(agent_id or "").strip()
    if not SAFE_ID_RE.fullmatch(aid):
        return {"ok": False, "error": "Invalid agentId."}
    if not isinstance(grants, list):
        return {"ok": False, "error": "grants must be a list."}
    clean_grants = []
    for g in grants:
        if isinstance(g, dict) and g.get("integration"):
            clean_grants.append({"integration": str(g["integration"]), "instance": str(g.get("instance") or "*")})
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    encoded = urllib.parse.quote(aid, safe="")
    status, body = _http_json(f"{config.base_url}/admin/api/agents/{encoded}/grants", admin_tok, {"grants": clean_grants})
    if status != 200 or not isinstance(body.get("agent"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Could not update grants (HTTP {status}).")}
    return {"ok": True, "agent": _format_agent(body["agent"])}


def create_signet_agent_sync(
    config: PurchaseBridgeConfig,
    *,
    agent_id: str,
    name: str = "",
    description: str = "",
    grants: list | None = None,
    escalation_mode: str = "conversational_deny",
) -> dict:
    aid = str(agent_id or "").strip().lower()
    if not SAFE_ID_RE.fullmatch(aid):
        return {"ok": False, "error": "Invalid agent id."}
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    clean_grants = [
        {"integration": str(g["integration"]), "instance": str(g.get("instance") or "*")}
        for g in (grants or [])
        if isinstance(g, dict) and g.get("integration")
    ]
    status, body = _http_json(
        f"{config.base_url}/admin/api/agents",
        admin_tok,
        {
            "id": aid,
            "name": str(name or aid).strip(),
            "description": str(description or "").strip(),
            "grants": clean_grants,
            "escalation_mode": str(escalation_mode or "conversational_deny"),
        },
    )
    if status != 200 or not isinstance(body.get("agent"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Could not create agent (HTTP {status}).")}
    return {"ok": True, "agent": _format_agent(body["agent"]), "token": str(body.get("token") or "")}


def update_signet_judge_sync(
    config: PurchaseBridgeConfig,
    *,
    provider: str,
    model: str = "",
    base_url: str = "",
    timeout_seconds: float | None = None,
) -> dict:
    prov = str(provider or "").strip().lower()
    if not prov:
        return {"ok": False, "error": "Judge provider is required."}
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    payload: dict = {"provider": prov, "model": str(model or "").strip(), "base_url": str(base_url or "").strip()}
    if timeout_seconds is not None:
        payload["timeout_seconds"] = float(timeout_seconds)
    status, body = _http_json(f"{config.base_url}/admin/api/judge", admin_tok, payload)
    if status != 200 or not isinstance(body.get("judge"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Could not update judge (HTTP {status}).")}
    jcfg = body["judge"]
    return {
        "ok": True,
        "judge": {
            "provider": str(jcfg.get("provider") or prov),
            "model": str(jcfg.get("model") or ""),
            "baseUrl": str(jcfg.get("base_url") or ""),
            "timeoutSeconds": float(jcfg.get("timeout_seconds") or 15.0),
        },
    }


def test_signet_judge_sync(config: PurchaseBridgeConfig) -> dict:
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    status, body = _http_json(f"{config.base_url}/admin/api/judge/test", admin_tok, {}, timeout=30.0)
    if status != 200 or not isinstance(body.get("verdict"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Judge test failed (HTTP {status}).")}
    v = body["verdict"]
    return {
        "ok": True,
        "latencyMs": int(body.get("latency_ms") or 0),
        "decision": str(v.get("decision") or ""),
        "confidence": float(v.get("confidence") or 0.0),
        "reason": str(v.get("plain_english_reason") or ""),
        "provider": str(v.get("provider") or ""),
        "model": str(v.get("model") or ""),
    }


def resolve_signet_escalation_sync(
    config: PurchaseBridgeConfig,
    *,
    escalation_id: str,
    approve: bool,
    note: str = "",
) -> dict:
    eid = str(escalation_id or "").strip()
    if not eid or "/" in eid:
        return {"ok": False, "error": "Invalid escalationId."}
    admin_tok = config.resolve_admin_token()
    if not admin_tok:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    action = "approve" if approve else "deny"
    encoded = urllib.parse.quote(eid, safe="")
    status, body = _http_json(
        f"{config.base_url}/admin/api/escalations/{encoded}/{action}",
        admin_tok,
        {"note": str(note or "").strip()},
    )
    if status != 200 or not isinstance(body.get("escalation"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Could not resolve escalation (HTTP {status}).")}
    return {"ok": True, "escalation": _format_escalation(body["escalation"])}


def start_signet_oauth_sync(
    config: PurchaseBridgeConfig,
    *,
    integration_id: str,
    instance_id: str = "personal",
    label: str = "",
    scopes: str | None = None,
    redirect_uri: str = SIGNET_REDIRECT_URI,
    grant_agent_id: str = "*",
    oauth_client_key: str | None = None,
) -> dict:
    integ = str(integration_id or "").strip().lower()
    inst = str(instance_id or "personal").strip().lower()
    if not SAFE_ID_RE.fullmatch(integ):
        return {"ok": False, "error": "Invalid integrationId."}
    if not SAFE_ID_RE.fullmatch(inst):
        return {"ok": False, "error": "Invalid instanceId."}
    default_redir = resolve_default_redirect_uri()
    raw_redir = str(redirect_uri or "").strip()
    if not raw_redir or raw_redir == SIGNET_REDIRECT_URI:
        redir = default_redir
    else:
        redir = raw_redir
    if not redir.startswith(("riptide://", "https://", "http://127.0.0.1", "http://localhost")):
        return {"ok": False, "error": "Unsupported redirectUri scheme."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    payload: dict = {
        "integration_id": integ,
        "instance_id": inst,
        "redirect_uri": redir,
        "register_upstream": True,
        "grant_agent_id": str(grant_agent_id or "*").strip(),
    }
    if label.strip():
        payload["label"] = label.strip()
    if scopes is not None and scopes.strip():
        payload["scopes"] = scopes.strip()
    if oauth_client_key is not None and str(oauth_client_key).strip():
        payload["oauth_client_key"] = str(oauth_client_key).strip()
    status, body = _http_json(f"{config.base_url}/admin/api/oauth/start", token, payload)
    if status != 200 or not body.get("authorize_url"):
        return {"ok": False, "error": str(body.get("error") or f"Could not start OAuth flow (HTTP {status}).")}
    return {
        "ok": True,
        "authorizeUrl": str(body["authorize_url"]),
        "state": str(body.get("state") or ""),
        "redirectUri": str(body.get("redirect_uri") or redir),
        "accountId": str(body.get("account_id") or f"{integ}-{inst}"),
        "integrationId": str(body.get("integration_id") or integ),
        "instanceId": str(body.get("instance_id") or inst),
        "providerName": str(body.get("provider_name") or integ),
        "scopes": str(body.get("scopes") or ""),
    }


def complete_signet_oauth_sync(
    config: PurchaseBridgeConfig,
    *,
    state: str,
    code: str,
    grant_agent_id: str = "*",
) -> dict:
    st = str(state or "").strip()
    cd = str(code or "").strip()
    if not STATE_RE.fullmatch(st):
        return {"ok": False, "error": "Invalid OAuth state."}
    if not cd or len(cd) > 2048:
        return {"ok": False, "error": "Invalid OAuth authorization code."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet is not reachable from this connection."}
    payload = {
        "state": st,
        "code": cd,
        "grant_agent_id": str(grant_agent_id or "*").strip(),
    }
    status, body = _http_json(f"{config.base_url}/admin/api/oauth/complete", token, payload, timeout=25.0)
    if status != 200 or not body.get("ok"):
        return {"ok": False, "error": str(body.get("error") or f"Could not complete OAuth flow (HTTP {status}).")}
    return {
        "ok": True,
        "accountId": str(body.get("account_id") or ""),
        "integrationId": str(body.get("integration_id") or ""),
        "instanceId": str(body.get("instance_id") or ""),
        "upstreamId": str(body.get("upstream_id") or ""),
        "label": str(body.get("label") or ""),
        "scopes": str(body.get("scopes") or ""),
        "grantedAgents": [str(a) for a in (body.get("granted_agents") or []) if isinstance(a, str)],
    }


async def read_signet_status(config: PurchaseBridgeConfig) -> dict:
    return await asyncio.to_thread(read_signet_status_sync, config)


async def start_signet_oauth(config: PurchaseBridgeConfig, **kwargs) -> dict:
    return await asyncio.to_thread(start_signet_oauth_sync, config, **kwargs)


async def complete_signet_oauth(config: PurchaseBridgeConfig, **kwargs) -> dict:
    return await asyncio.to_thread(complete_signet_oauth_sync, config, **kwargs)


async def handle_signet_rpc(method: str, params: dict, config: PurchaseBridgeConfig) -> dict | None:
    """Unified async dispatcher for all _riptide/signet/* ACP RPC methods."""
    p = params if isinstance(params, dict) else {}
    if method == SIGNET_OAUTH_STATUS:
        return await asyncio.to_thread(read_signet_status_sync, config)
    if method == SIGNET_OVERVIEW:
        return await asyncio.to_thread(read_signet_overview_sync, config)
    if method == SIGNET_OAUTH_START:
        return await asyncio.to_thread(
            start_signet_oauth_sync,
            config,
            integration_id=p.get("integrationId", ""),
            instance_id=p.get("instanceId", "personal"),
            label=p.get("label", ""),
            scopes=p.get("scopes"),
            redirect_uri=p.get("redirectUri", SIGNET_REDIRECT_URI),
            grant_agent_id=p.get("grantAgentId", "*"),
            oauth_client_key=p.get("oauthClientKey"),
        )
    if method == SIGNET_OAUTH_COMPLETE:
        return await asyncio.to_thread(
            complete_signet_oauth_sync,
            config,
            state=p.get("state", ""),
            code=p.get("code", ""),
            grant_agent_id=p.get("grantAgentId", "*"),
        )
    if method == SIGNET_OAUTH_CLIENT_SAVE:
        return await asyncio.to_thread(
            save_signet_oauth_client_sync,
            config,
            integration_id=p.get("integrationId", ""),
            client_id=p.get("clientId", ""),
            client_secret=p.get("clientSecret", ""),
        )
    if method == SIGNET_CONNECT:
        return await asyncio.to_thread(
            connect_signet_direct_sync,
            config,
            integration_id=p.get("integrationId", ""),
            instance_id=p.get("instanceId", "personal"),
            label=p.get("label", ""),
            auth_type=p.get("authType", ""),
            token_value=p.get("token", ""),
            url=p.get("url", ""),
            transport=p.get("transport", ""),
            grant_agent_id=p.get("grantAgentId", "*"),
        )
    if method == SIGNET_DISCONNECT:
        return await asyncio.to_thread(
            disconnect_signet_sync,
            config,
            upstream_id=p.get("upstreamId", ""),
            delete_account=bool(p.get("deleteAccount", True)),
        )
    if method == SIGNET_AGENT_GRANTS:
        return await asyncio.to_thread(
            update_signet_agent_grants_sync,
            config,
            agent_id=p.get("agentId", ""),
            grants=p.get("grants") if isinstance(p.get("grants"), list) else [],
        )
    if method == SIGNET_AGENT_CREATE:
        return await asyncio.to_thread(
            create_signet_agent_sync,
            config,
            agent_id=p.get("id", ""),
            name=p.get("name", ""),
            description=p.get("description", ""),
            grants=p.get("grants") if isinstance(p.get("grants"), list) else [],
            escalation_mode=p.get("escalationMode", "conversational_deny"),
        )
    if method == SIGNET_JUDGE_UPDATE:
        return await asyncio.to_thread(
            update_signet_judge_sync,
            config,
            provider=p.get("provider", ""),
            model=p.get("model", ""),
            base_url=p.get("baseUrl", ""),
            timeout_seconds=p.get("timeoutSeconds"),
        )
    if method == SIGNET_JUDGE_TEST:
        return await asyncio.to_thread(test_signet_judge_sync, config)
    if method == SIGNET_ESCALATION_RESOLVE:
        return await asyncio.to_thread(
            resolve_signet_escalation_sync,
            config,
            escalation_id=p.get("escalationId", ""),
            approve=bool(p.get("approve", False)),
            note=p.get("note", ""),
        )
    return None

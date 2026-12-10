"""Host-side bridge between Riptide ACP clients and local Agent Signet OAuth2 PKCE onboarding."""

from __future__ import annotations

import asyncio
import re

from purchase_approval import PurchaseBridgeConfig, _http_json, default_config

SIGNET_OAUTH_STATUS = "_riptide/signet/status"
SIGNET_OAUTH_START = "_riptide/signet/oauth/start"
SIGNET_OAUTH_COMPLETE = "_riptide/signet/oauth/complete"
SIGNET_REDIRECT_URI = "riptide://signet/oauth/callback"

SAFE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
STATE_RE = re.compile(r"^[A-Za-z0-9._-]{12,256}$")


def _format_provider(raw: dict) -> dict:
    connected = []
    for inst in raw.get("connected_instances") or []:
        if not isinstance(inst, dict):
            continue
        connected.append(
            {
                "upstreamId": str(inst.get("upstream_id") or ""),
                "integrationId": str(inst.get("integration_id") or ""),
                "instanceId": str(inst.get("instance_id") or "default"),
                "accountId": str(inst.get("account_id") or ""),
                "label": str(inst.get("label") or ""),
                "transport": str(inst.get("transport") or "http"),
            }
        )
    return {
        "id": str(raw.get("id") or ""),
        "name": str(raw.get("name") or ""),
        "description": str(raw.get("description") or ""),
        "defaultScopes": str(raw.get("default_scopes") or ""),
        "configured": bool(raw.get("configured", False)),
        "credentialSource": str(raw.get("credential_source") or ""),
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


def read_signet_status_sync(config: PurchaseBridgeConfig) -> dict:
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "hubOnline": False, "error": "Agent Signet admin token is not configured on this host."}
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
        "providers": providers,
        "accounts": accounts,
    }


def start_signet_oauth_sync(
    config: PurchaseBridgeConfig,
    *,
    integration_id: str,
    instance_id: str = "personal",
    label: str = "",
    scopes: str | None = None,
    redirect_uri: str = SIGNET_REDIRECT_URI,
    grant_agent_id: str = "*",
) -> dict:
    integ = str(integration_id or "").strip().lower()
    inst = str(instance_id or "personal").strip().lower()
    if not SAFE_ID_RE.fullmatch(integ):
        return {"ok": False, "error": "Invalid integrationId."}
    if not SAFE_ID_RE.fullmatch(inst):
        return {"ok": False, "error": "Invalid instanceId."}
    redir = str(redirect_uri or SIGNET_REDIRECT_URI).strip()
    if not redir.startswith(("riptide://", "https://", "http://127.0.0.1", "http://localhost")):
        return {"ok": False, "error": "Unsupported redirectUri scheme."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet admin token is not configured on this host."}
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
        return {"ok": False, "error": "Agent Signet admin token is not configured on this host."}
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


__all__ = [
    "SIGNET_OAUTH_COMPLETE",
    "SIGNET_OAUTH_START",
    "SIGNET_OAUTH_STATUS",
    "SIGNET_REDIRECT_URI",
    "complete_signet_oauth",
    "complete_signet_oauth_sync",
    "default_config",
    "read_signet_status",
    "read_signet_status_sync",
    "start_signet_oauth",
    "start_signet_oauth_sync",
]

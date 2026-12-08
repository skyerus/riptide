"""Host-side bridge between Riptide ACP clients and local Agent Signet Purchase Cart Mandates."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import urllib.error
import urllib.parse
import urllib.request

PURCHASE_READ = "_riptide/purchase/read"
PURCHASE_DECIDE = "_riptide/purchase/decide"
PURCHASE_CHOICE_PREFIX = "Approve purchase: "
MANDATE_ID_RE = re.compile(r"^pm_[A-Za-z0-9_-]{8,64}$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
DEFAULT_SIGNET_URL = "http://127.0.0.1:8787"
DEFAULT_ADMIN_TOKEN_PATHS = (
    Path("/var/lib/agent-signet/admin.token"),
    Path.home() / ".agent-signet" / "admin.token",
)


@dataclass(frozen=True)
class PurchaseBridgeConfig:
    base_url: str
    admin_token_file: Path | None = None
    admin_token: str | None = None

    @property
    def enabled(self) -> bool:
        return bool(self.resolve_admin_token())

    def resolve_admin_token(self) -> str:
        if self.admin_token and self.admin_token.strip():
            return self.admin_token.strip()
        env_tok = os.environ.get("SIGNET_ADMIN_TOKEN", "").strip()
        if env_tok:
            return env_tok
        candidates: list[Path] = []
        if self.admin_token_file is not None:
            candidates.append(self.admin_token_file)
        env_file = os.environ.get("SIGNET_ADMIN_TOKEN_FILE", "").strip()
        if env_file:
            candidates.append(Path(env_file))
        data_dir = os.environ.get("SIGNET_DATA_DIR", "").strip()
        if data_dir:
            candidates.append(Path(data_dir) / "admin.token")
        candidates.extend(DEFAULT_ADMIN_TOKEN_PATHS)
        for path in candidates:
            try:
                if path.is_file():
                    tok = path.read_text(encoding="utf-8").strip()
                    if tok:
                        return tok
            except OSError:
                continue
        return ""


def default_config() -> PurchaseBridgeConfig:
    base_url = os.environ.get("SIGNET_URL", DEFAULT_SIGNET_URL).strip() or DEFAULT_SIGNET_URL
    return PurchaseBridgeConfig(base_url=base_url.rstrip("/"))


def _http_json(url: str, token: str, payload: dict | None = None, *, timeout: float = 10.0) -> tuple[int, dict]:
    data = json.dumps(payload, ensure_ascii=True).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method="POST" if payload is not None else "GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            return exc.code, json.loads(raw)
        except Exception:
            return exc.code, {"error": raw or f"HTTP {exc.code}"}
    except OSError as exc:
        return 503, {"error": f"Could not reach Agent Signet Hub: {exc}"}


def _format_mandate_for_client(mandate: dict) -> dict:
    items = []
    for raw in mandate.get("items") or []:
        if not isinstance(raw, dict):
            continue
        item = {
            "title": str(raw.get("title") or ""),
            "quantity": int(raw.get("quantity") or 1),
        }
        if raw.get("unit_price"):
            item["unitPrice"] = str(raw["unit_price"])
        if raw.get("variant"):
            item["variant"] = str(raw["variant"])
        items.append(item)

    result = {
        "mandateId": str(mandate.get("mandate_id") or ""),
        "mandateSha256": str(mandate.get("mandate_sha256") or ""),
        "verificationCode": str(mandate.get("verification_code") or ""),
        "status": str(mandate.get("status") or ""),
        "merchant": str(mandate.get("merchant") or ""),
        "groundedUrl": str(mandate.get("grounded_url") or ""),
        "groundedOrigin": str(mandate.get("grounded_origin") or ""),
        "items": items,
        "totalMinor": int(mandate.get("total_minor") or 0),
        "currency": str(mandate.get("currency") or ""),
        "totalDisplay": str(mandate.get("total_display") or ""),
        "shippingAddress": str(mandate.get("shipping_address") or ""),
        "paymentMethod": str(mandate.get("payment_method") or ""),
        "createdAt": float(mandate.get("created_at") or 0),
        "expiresAt": float(mandate.get("expires_at") or 0),
    }
    if mandate.get("screenshot_b64"):
        result["screenshotBase64"] = str(mandate["screenshot_b64"])
        result["screenshotMimeType"] = str(mandate.get("screenshot_mime") or "image/png")
    return result


def read_purchase_sync(config: PurchaseBridgeConfig, mandate_id: str) -> dict:
    if not isinstance(mandate_id, str) or not MANDATE_ID_RE.fullmatch(mandate_id):
        return {"ok": False, "error": "Invalid purchase mandate ID."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet admin token is not configured on this host."}
    url = (
        f"{config.base_url}/admin/api/purchases/mandates/"
        f"{urllib.parse.quote(mandate_id, safe='')}?include_screenshot=1&mark_viewed=1"
    )
    status, body = _http_json(url, token, None)
    if status != 200 or not isinstance(body.get("mandate"), dict):
        return {"ok": False, "error": str(body.get("error") or "Purchase mandate not found.")}
    return {"ok": True, "mandate": _format_mandate_for_client(body["mandate"])}


def decide_purchase_sync(
    config: PurchaseBridgeConfig,
    *,
    mandate_id: str,
    decision: str,
    mandate_sha256: str = "",
    signature_b64: str = "",
    public_key_b64: str = "",
    device_id: str = "",
    auth_method: str = "face_id_secure_enclave",
    note: str = "",
) -> dict:
    if not isinstance(mandate_id, str) or not MANDATE_ID_RE.fullmatch(mandate_id):
        return {"ok": False, "error": "Invalid purchase mandate ID."}
    if decision not in ("approve", "decline"):
        return {"ok": False, "error": "Decision must be 'approve' or 'decline'."}
    token = config.resolve_admin_token()
    if not token:
        return {"ok": False, "error": "Agent Signet admin token is not configured on this host."}
    quoted = urllib.parse.quote(mandate_id, safe="")
    if decision == "approve":
        if not isinstance(mandate_sha256, str) or not SHA256_RE.fullmatch(mandate_sha256):
            return {"ok": False, "error": "A valid 64-hex mandateSha256 is required to approve a purchase."}
        payload = {
            "mandate_sha256": mandate_sha256.lower(),
            "signature_b64": signature_b64 or "",
            "public_key_b64": public_key_b64 or "",
            "device_id": device_id or "",
            "auth_method": auth_method or "face_id_secure_enclave",
            "note": note or "",
        }
        status, body = _http_json(f"{config.base_url}/admin/api/purchases/mandates/{quoted}/approve", token, payload)
    else:
        status, body = _http_json(
            f"{config.base_url}/admin/api/purchases/mandates/{quoted}/decline",
            token,
            {"note": note or "Declined from Riptide"},
        )
    if status != 200 or not isinstance(body.get("mandate"), dict):
        return {"ok": False, "error": str(body.get("error") or f"Could not {decision} purchase mandate.")}
    mandate = body["mandate"]
    return {
        "ok": True,
        "mandateId": str(mandate.get("mandate_id") or mandate_id),
        "mandateSha256": str(mandate.get("mandate_sha256") or ""),
        "verificationCode": str(mandate.get("verification_code") or ""),
        "status": str(mandate.get("status") or ""),
    }


async def read_purchase(config: PurchaseBridgeConfig, mandate_id: str) -> dict:
    return await asyncio.to_thread(read_purchase_sync, config, mandate_id)


async def decide_purchase(config: PurchaseBridgeConfig, **kwargs) -> dict:
    return await asyncio.to_thread(decide_purchase_sync, config, **kwargs)

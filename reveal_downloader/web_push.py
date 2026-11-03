"""Bounded Web Push delivery and subscription handling for hog alerts."""
from __future__ import annotations

import json
from typing import Any, Callable, Mapping, Optional
from urllib.parse import urlparse

from pywebpush import WebPushException, webpush

from .catalog import SupabaseCatalog

MAX_PUSH_PAYLOAD_BYTES = 3072


def _valid_endpoint(value: Any) -> bool:
    if not isinstance(value, str) or not 20 <= len(value) <= 2048:
        return False
    parsed = urlparse(value)
    return parsed.scheme == "https" and bool(parsed.netloc) and not parsed.username and not parsed.password


def handle_subscription(
    environ: Mapping[str, str],
    method: str,
    payload: Any,
    user_agent: str = "",
    *,
    catalog_factory: Callable[..., Any] = SupabaseCatalog,
) -> tuple[int, dict[str, Any]]:
    url, secret = environ.get("SUPABASE_URL", ""), environ.get("SUPABASE_SECRET_KEY", "")
    if not url or not secret or not environ.get("VAPID_PUBLIC_KEY"):
        return 503, {"ok": False, "error": "push notifications are unavailable"}
    if not isinstance(payload, Mapping) or not _valid_endpoint(payload.get("endpoint")):
        return 400, {"ok": False, "error": "invalid push subscription"}
    catalog = catalog_factory(url, secret, environ.get("SUPABASE_BUCKET", "tactacam-photos"))
    try:
        if method == "DELETE":
            result = catalog.disable_web_push_subscription(payload["endpoint"])
        elif method == "POST":
            keys = payload.get("keys")
            if not isinstance(keys, Mapping):
                raise ValueError("invalid keys")
            p256dh, auth = keys.get("p256dh"), keys.get("auth")
            if not isinstance(p256dh, str) or not 40 <= len(p256dh) <= 256 or not isinstance(auth, str) or not 8 <= len(auth) <= 128:
                raise ValueError("invalid keys")
            result = catalog.upsert_web_push_subscription(payload["endpoint"], p256dh, auth, user_agent[:300] or None)
        else:
            return 405, {"ok": False, "error": "method not allowed"}
    except (OSError, RuntimeError, TypeError, ValueError):
        return 503, {"ok": False, "error": "push subscription unavailable"}
    if not isinstance(result, Mapping) or not result.get("ok"):
        return 503, {"ok": False, "error": "push subscription unavailable"}
    return 200, {"ok": True}


def run_worker(
    environ: Mapping[str, str],
    *,
    limit: int = 20,
    catalog_factory: Callable[..., Any] = SupabaseCatalog,
    sender: Callable[..., Any] = webpush,
) -> dict[str, Any]:
    required = ("SUPABASE_URL", "SUPABASE_SECRET_KEY", "VAPID_PRIVATE_KEY", "VAPID_SUBJECT")
    if any(not environ.get(name) for name in required):
        return {"ok": True, "configured": False, "sent": 0, "failed": 0, "permanent": 0}
    catalog = catalog_factory(environ["SUPABASE_URL"], environ["SUPABASE_SECRET_KEY"], environ.get("SUPABASE_BUCKET", "tactacam-photos"))
    claim = catalog.claim_hog_push_batch(max(1, min(50, int(limit))))
    if not isinstance(claim, Mapping) or not claim.get("ok"):
        raise RuntimeError("hog push claim failed")
    items, token = claim.get("items"), claim.get("claim_token")
    if not isinstance(items, list) or not isinstance(token, str):
        raise RuntimeError("hog push claim malformed")
    sent = failed = permanent = 0
    for item in items:
        try:
            delivery_id = int(item["delivery_id"])
            endpoint = item["endpoint"]
            subscription = {"endpoint": endpoint, "keys": {"p256dh": item["p256dh"], "auth": item["auth"]}}
            feeder = item.get("location_name") or item.get("camera_name") or "Unknown feeder"
            data = json.dumps({
                "title": "Hog alert",
                "body": f"Hog detected at {feeder}",
                "captured_at": item.get("captured_at"),
                "tag": f"hog-alert-{item['alert_id']}",
                "url": "/#hogs",
            }, separators=(",", ":"))
            if len(data.encode()) > MAX_PUSH_PAYLOAD_BYTES:
                raise ValueError("push payload too large")
            sender(
                subscription_info=subscription,
                data=data,
                vapid_private_key=environ["VAPID_PRIVATE_KEY"],
                vapid_claims={"sub": environ["VAPID_SUBJECT"]},
                ttl=3600,
            )
            result = catalog.complete_hog_push_delivery(token, delivery_id)
            if not isinstance(result, Mapping) or not result.get("ok"):
                raise RuntimeError("push completion failed")
            sent += 1
        except WebPushException as exc:
            status = getattr(getattr(exc, "response", None), "status_code", None)
            is_permanent = status in {404, 410}
            catalog.fail_hog_push_delivery(token, int(item["delivery_id"]), f"web_push_{status or 'failed'}", is_permanent)
            if is_permanent:
                catalog.disable_web_push_subscription(item["endpoint"])
                permanent += 1
            else:
                failed += 1
        except (KeyError, OSError, RuntimeError, TypeError, ValueError):
            catalog.fail_hog_push_delivery(token, int(item.get("delivery_id", 0)), "delivery_failed", False)
            failed += 1
    return {"ok": failed == 0, "configured": True, "sent": sent, "failed": failed, "permanent": permanent}

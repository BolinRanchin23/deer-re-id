import unittest
from unittest import mock

from reveal_downloader import web_push


class FakeCatalog:
    instance = None

    def __init__(self, *_args):
        type(self).instance = self
        self.completed = []
        self.failed = []
        self.disabled = []
        self.subscriptions = []

    def claim_hog_push_batch(self, limit):
        self.limit = limit
        return {"ok": True, "claim_token": "11111111-1111-4111-8111-111111111111", "items": [{
            "delivery_id": 7, "alert_id": 9, "endpoint": "https://push.example/subscription-token",
            "p256dh": "p" * 65, "auth": "a" * 16, "captured_at": "2026-11-03T03:00:00Z",
            "camera_name": "North Camera", "location_name": "North Feeder",
        }]}

    def complete_hog_push_delivery(self, token, delivery_id):
        self.completed.append((token, delivery_id))
        return {"ok": True}

    def fail_hog_push_delivery(self, token, delivery_id, error, permanent=False):
        self.failed.append((token, delivery_id, error, permanent))
        return {"ok": True}

    def disable_web_push_subscription(self, endpoint):
        self.disabled.append(endpoint)
        return {"ok": True}

    def upsert_web_push_subscription(self, endpoint, p256dh, auth, user_agent):
        self.subscriptions.append((endpoint, p256dh, auth, user_agent))
        return {"ok": True}


class WebPushTests(unittest.TestCase):
    env = {
        "SUPABASE_URL": "https://project.supabase.co",
        "SUPABASE_SECRET_KEY": "secret",
        "VAPID_PUBLIC_KEY": "public",
        "VAPID_PRIVATE_KEY": "private",
        "VAPID_SUBJECT": "mailto:alerts@example.com",
    }

    def test_unconfigured_worker_is_a_non_blocking_noop(self):
        self.assertEqual(web_push.run_worker({}, catalog_factory=FakeCatalog)["configured"], False)

    def test_worker_sends_bounded_tagged_hog_alert_and_completes_delivery(self):
        sent = []
        result = web_push.run_worker(self.env, catalog_factory=FakeCatalog, sender=lambda **kwargs: sent.append(kwargs))
        self.assertEqual(result, {"ok": True, "configured": True, "sent": 1, "failed": 0, "permanent": 0})
        self.assertIn('"tag":"hog-alert-9"', sent[0]["data"])
        self.assertIn("North Feeder", sent[0]["data"])
        self.assertEqual(FakeCatalog.instance.completed[0][1], 7)

    def test_expired_subscription_is_disabled_and_delivery_is_terminal(self):
        response = mock.Mock(status_code=410)
        error = web_push.WebPushException("gone", response=response)
        result = web_push.run_worker(self.env, catalog_factory=FakeCatalog, sender=mock.Mock(side_effect=error))
        self.assertEqual((result["permanent"], result["failed"]), (1, 0))
        self.assertEqual(FakeCatalog.instance.disabled, ["https://push.example/subscription-token"])
        self.assertTrue(FakeCatalog.instance.failed[0][3])

    def test_subscription_requires_https_and_bounded_keys(self):
        bad = {"endpoint": "http://push.example/token", "keys": {"p256dh": "p" * 65, "auth": "a" * 16}}
        self.assertEqual(web_push.handle_subscription(self.env, "POST", bad, catalog_factory=FakeCatalog)[0], 400)
        good = {"endpoint": "https://push.example/subscription-token", "keys": {"p256dh": "p" * 65, "auth": "a" * 16}}
        status, payload = web_push.handle_subscription(self.env, "POST", good, "Mobile Safari", catalog_factory=FakeCatalog)
        self.assertEqual((status, payload), (200, {"ok": True}))
        self.assertEqual(FakeCatalog.instance.subscriptions[0][3], "Mobile Safari")


if __name__ == "__main__":
    unittest.main()

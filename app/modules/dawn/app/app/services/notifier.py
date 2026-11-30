import json
import logging
import urllib.request
from typing import Optional

logger = logging.getLogger(__name__)


class Notifier:
    """Sends campaign events to a webhook (Discord/Slack/generic JSON)."""

    def __init__(self, webhook_url: str = ""):
        self.webhook_url = (webhook_url or "").strip()

    @property
    def enabled(self) -> bool:
        return bool(self.webhook_url)

    def send(self, title: str, message: str, extra: Optional[dict] = None) -> bool:
        if not self.enabled:
            return False
        payload = {"content": f"**{title}**\n{message}", "title": title, "text": message}
        if extra:
            payload.update(extra)
        try:
            data = json.dumps(payload).encode("utf-8")
            req = urllib.request.Request(self.webhook_url, data=data,
                                         headers={"Content-Type": "application/json"}, method="POST")
            urllib.request.urlopen(req, timeout=10)
            return True
        except Exception as e:
            logger.warning(f"Webhook notification failed: {e}")
            return False

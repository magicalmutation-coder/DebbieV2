import json
import os
from pathlib import Path
from typing import Optional


# Native first. The old defaults were Docker addresses (`host.docker.internal`),
# which do not resolve when poweragent runs the app on the desktop - the page
# then looked configured and every call failed. poweragent passes the engine and
# model it is already using as PA_LLM_* so a freshly installed app works without
# the operator retyping them; the app's own page still overrides both.
_DEFAULT_OLLAMA = (os.environ.get("PA_LLM_BASE_URL")
                   or os.environ.get("OLLAMA_URL")
                   or "http://127.0.0.1:11434")
_DEFAULT_MODEL = os.environ.get("PA_LLM_MODEL") or os.environ.get("AI_MODEL") or ""
_DEFAULT_PROVIDER = os.environ.get("PA_LLM_PROVIDER") or "ollama"


DEFAULT_SETTINGS = {
    "ai_provider": _DEFAULT_PROVIDER,
    "ai_model": _DEFAULT_MODEL,
    "scan": {
        "nmap_timeout": 480,
        "deep_scan_enabled": True,
        "deep_scan_ports": "discovered",
        "deep_scan_timeout": 600,
        "llm_timeout": 180,
        "max_exploit_iterations": 3,
        "max_playbook_attempts": 2,
        "exploit_session_timeout": 30,
        "auto_exploit": True,
        "dry_run": False,
        "use_rag": True,
        "lhost": "",
        "lport_range_start": 4444,
        "lport_range_size": 200,
        # Scope is not optional: ScopeGuard always runs.  Unrestricted removes
        # the allow boundary (deny still wins); it is one plain switch the
        # operator owns, with no expiry and no confirmation theatre.
        "scope_unrestricted": False,
        "scope_allow": "192.168.123.0/24,100.64.0.0/10",
        "scope_deny": "169.254.169.254/32,8.8.8.8/32,8.8.4.4/32,1.1.1.1/32,9.9.9.9/32",
        # Exploitation has its own master gate, separate from auto_exploit
        # (which is the per-scan "adapt and try" choice).  A fresh package is
        # off; this install turns it on from the operator's page.
        "dawn.exploit": False,
        "post_exploit": True,
        "notify_webhook": "",
        "use_web_cve": True,
        "nvd_api_key": "",
        "cve_cache_hours": 24,
    },
    "providers": {
        "lmstudio": {
            "name": "LM Studio",
            "base_url": (os.environ.get("LM_STUDIO_URL") or "http://127.0.0.1:1234/v1"),
            "api_key": "",
            "requires_api_key": False,
            "detected": False,
            "available_models": []
        },
        "ollama": {
            "name": "Ollama",
            "base_url": _DEFAULT_OLLAMA,
            "api_key": "",
            "requires_api_key": False,
            "detected": False,
            "available_models": []
        },
        "openai": {
            "name": "OpenAI",
            "base_url": "https://api.openai.com/v1",
            "api_key": "",
            "requires_api_key": True,
            "detected": False,
            "available_models": ["gpt-4o", "gpt-4o-mini", "gpt-4-turbo", "gpt-4", "gpt-3.5-turbo"]
        },
        "groq": {
            "name": "Groq",
            "base_url": "https://api.groq.com/openai/v1",
            "api_key": "",
            "requires_api_key": True,
            "detected": False,
            "available_models": ["llama-3.3-70b-versatile", "llama-3.1-8b-instant", "mixtral-8x7b-32768"]
        },
        "together": {
            "name": "Together AI",
            "base_url": "https://api.together.xyz/v1",
            "api_key": "",
            "requires_api_key": True,
            "detected": False,
            "available_models": ["meta-llama/Meta-Llama-3.1-70B-Instruct-Turbo", "mistralai/Mixtral-8x7B-Instruct-v0.1"]
        },
        "anthropic": {
            "name": "Anthropic",
            "base_url": "https://api.anthropic.com",
            "api_key": "",
            "requires_api_key": True,
            "detected": False,
            "available_models": ["claude-sonnet-4-20250514", "claude-3-5-haiku-20241022"]
        },
        "custom": {
            "name": "Custom OpenAI-Compatible",
            "base_url": "",
            "api_key": "",
            "requires_api_key": False,
            "detected": False,
            "available_models": []
        }
    }
}


class SettingsManager:
    def __init__(self, data_dir: str):
        self.settings_file = Path(data_dir) / "settings.json"
        self.settings = self._load()

    def _load(self) -> dict:
        if self.settings_file.exists():
            try:
                with open(self.settings_file, "r") as f:
                    saved = json.load(f)
                merged = json.loads(json.dumps(DEFAULT_SETTINGS))
                if "providers" in saved:
                    for provider_id, provider_data in saved["providers"].items():
                        if provider_id in merged["providers"]:
                            merged["providers"][provider_id].update(provider_data)
                    del saved["providers"]
                if "scan" in saved:
                    merged["scan"].update(saved["scan"])
                    del saved["scan"]
                merged.update(saved)
                return merged
            except Exception:
                pass
        return json.loads(json.dumps(DEFAULT_SETTINGS))

    def save(self):
        self.settings_file.parent.mkdir(parents=True, exist_ok=True)
        with open(self.settings_file, "w") as f:
            json.dump(self.settings, f, indent=2)

    def get(self) -> dict:
        return self.settings

    def update(self, data: dict) -> dict:
        for key, value in data.items():
            if key == "providers" and isinstance(value, dict):
                for provider_id, provider_data in value.items():
                    if provider_id in self.settings["providers"]:
                        for k, v in provider_data.items():
                            if k != "available_models" and k != "detected":
                                self.settings["providers"][provider_id][k] = v
            elif key == "scan" and isinstance(value, dict):
                for k, v in value.items():
                    if k in self.settings["scan"]:
                        self.settings["scan"][k] = v
            elif key in self.settings:
                self.settings[key] = value
        self.save()
        return self.settings

    def get_scan_config(self) -> dict:
        """Return scan/timeout settings merged over defaults."""
        defaults = DEFAULT_SETTINGS["scan"]
        cfg = dict(defaults)
        cfg.update(self.settings.get("scan", {}))
        return cfg

    def get_active_config(self) -> dict:
        provider_id = self.settings.get("ai_provider", "lmstudio")
        provider = self.settings.get("providers", {}).get(provider_id, {})
        return {
            "provider_id": provider_id,
            "base_url": provider.get("base_url", ""),
            "api_key": provider.get("api_key", ""),
            "model": self.settings.get("ai_model", "") or (provider.get("available_models", [""])[0] if provider.get("available_models") else ""),
        }

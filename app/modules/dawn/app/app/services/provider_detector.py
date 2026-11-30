import requests
from typing import List, Dict, Optional


def detect_lmstudio(base_url: str) -> Dict:
    try:
        resp = requests.get(f"{base_url}/models", timeout=5)
        resp.raise_for_status()
        data = resp.json()
        models = [m["id"] for m in data.get("data", [])]
        return {"detected": True, "available_models": models}
    except Exception:
        return {"detected": False, "available_models": []}


def detect_ollama(base_url: str) -> Dict:
    try:
        resp = requests.get(f"{base_url}/api/tags", timeout=5)
        resp.raise_for_status()
        data = resp.json()
        models = [m["name"] for m in data.get("models", [])]
        return {"detected": True, "available_models": models}
    except Exception:
        return {"detected": False, "available_models": []}


def detect_openai_compatible(base_url: str, api_key: str = "") -> Dict:
    try:
        headers = {"Authorization": f"Bearer {api_key}"} if api_key else {}
        resp = requests.get(f"{base_url}/models", headers=headers, timeout=5)
        resp.raise_for_status()
        data = resp.json()
        models = [m["id"] for m in data.get("data", [])]
        return {"detected": True, "available_models": models}
    except Exception:
        return {"detected": False, "available_models": []}


PROVIDER_DETECTORS = {
    "lmstudio": lambda url, key: detect_lmstudio(url),
    "ollama": lambda url, key: detect_ollama(url),
    "openai": lambda url, key: detect_openai_compatible(url, key),
    "groq": lambda url, key: detect_openai_compatible(url, key),
    "together": lambda url, key: detect_openai_compatible(url, key),
    "anthropic": lambda url, key: {"detected": False, "available_models": []},
    "custom": lambda url, key: detect_openai_compatible(url, key) if url else {"detected": False, "available_models": []},
}


def detect_provider(provider_id: str, base_url: str, api_key: str = "") -> Dict:
    detector = PROVIDER_DETECTORS.get(provider_id)
    if detector:
        return detector(base_url, api_key)
    return {"detected": False, "available_models": []}

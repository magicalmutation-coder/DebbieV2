import json
from pathlib import Path


_NON_SCAN_FILES = {"playbooks", "settings"}


class PersistenceWriter:
    def __init__(self, base_path):
        self.base_path = Path(base_path)
        self.base_path.mkdir(parents=True, exist_ok=True)

    def write(self, scan_id: str, data: dict) -> None:
        file_path = self.base_path / f"{scan_id}.json"
        temp_file = file_path.with_suffix(".tmp")
        with open(temp_file, "w") as f:
            json.dump(data, f, indent=4)
        temp_file.replace(file_path)

    def read(self, scan_id: str) -> dict | None:
        return read_report(self.base_path, scan_id)

    def get_report_path(self, scan_id: str) -> Path:
        return self.base_path / f"{scan_id}.json"

    def list_reports(self) -> list[str]:
        return sorted(p.stem for p in self.base_path.glob("*.json") if p.stem not in _NON_SCAN_FILES)


class PersistenceReader:
    def __init__(self, base_path):
        self.base_path = Path(base_path)

    def read(self, scan_id: str) -> dict | None:
        return read_report(self.base_path, scan_id)

    def get_report_path(self, scan_id: str) -> Path:
        return self.base_path / f"{scan_id}.json"

    def list_reports(self) -> list[str]:
        if not self.base_path.exists():
            return []
        return sorted(p.stem for p in self.base_path.glob("*.json") if p.stem not in _NON_SCAN_FILES)


def read_report(base_path, scan_id: str) -> dict | None:
    file_path = Path(base_path) / f"{scan_id}.json"
    if not file_path.exists():
        return None
    try:
        with open(file_path, "r") as f:
            return json.load(f)
    except Exception as e:
        print(f"Error reading report {scan_id}: {e}")
        return None

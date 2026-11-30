import math
import re
import logging
from collections import Counter
from pathlib import Path
from typing import Any, Dict, List

logger = logging.getLogger(__name__)

_TOKEN_RE = re.compile(r"[a-z0-9][a-z0-9_.\-]{1,}")

_STOPWORDS = {
    "the", "and", "for", "with", "this", "that", "from", "have", "has", "was", "were",
    "are", "you", "your", "can", "will", "not", "but", "all", "any", "use", "using",
    "then", "than", "into", "out", "get", "got", "now", "run", "running", "found",
    "find", "file", "files", "here", "there", "which", "when", "what", "who",
    "http", "https", "www", "com", "org", "png", "jpg", "gif",
}


class RagService:
    """Lightweight TF-IDF reference retriever over a local document corpus.

    No external dependencies. Used to surface relevant prior walkthrough text
    to the LLM planner and to seed the playbook store.
    """

    def __init__(self, corpus_dir, chunk_size: int = 1400):
        self.corpus_dir = Path(corpus_dir)
        self.chunk_size = chunk_size
        self._chunks: List[Dict[str, Any]] = []
        self._df: Counter = Counter()
        self._loaded = False

    # ---------- loading ----------

    def load(self) -> int:
        if not self.corpus_dir.exists():
            logger.warning(f"RAG corpus not found: {self.corpus_dir}")
            self._chunks = []
            self._loaded = True
            return 0

        chunks = []
        files = sorted(list(self.corpus_dir.glob("*.txt")) + list(self.corpus_dir.glob("*.md")))
        for path in files:
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except Exception as e:
                logger.warning(f"Skipping unreadable corpus file {path.name}: {e}")
                continue
            for i, chunk in enumerate(self._chunk(text)):
                chunks.append({
                    "source": path.name,
                    "chunk_id": i,
                    "text": chunk,
                    "tokens": self._tokenize(chunk),
                })

        self._df = Counter()
        for c in chunks:
            for tok in set(c["tokens"]):
                self._df[tok] += 1

        self._chunks = chunks
        self._loaded = True
        logger.info(f"RAG loaded {len(chunks)} chunks from {len(files)} files")
        return len(chunks)

    def _chunk(self, text: str):
        text = re.sub(r"\n{3,}", "\n\n", text)
        paras = text.split("\n\n")
        buf = ""
        for p in paras:
            if len(buf) + len(p) + 2 <= self.chunk_size:
                buf = f"{buf}\n\n{p}" if buf else p
            else:
                if buf:
                    yield buf.strip()
                if len(p) > self.chunk_size:
                    for i in range(0, len(p), self.chunk_size):
                        yield p[i:i + self.chunk_size].strip()
                    buf = ""
                else:
                    buf = p
        if buf.strip():
            yield buf.strip()

    @staticmethod
    def _tokenize(text: str) -> List[str]:
        return [t for t in _TOKEN_RE.findall(text.lower()) if t not in _STOPWORDS and len(t) > 2]

    # ---------- search ----------

    def search(self, query: str, top_k: int = 3) -> List[Dict[str, Any]]:
        if not self._loaded:
            self.load()
        if not self._chunks:
            return []

        q_tokens = set(self._tokenize(query))
        if not q_tokens:
            return []

        n = len(self._chunks)
        results = []
        for c in self._chunks:
            tf = Counter(c["tokens"])
            score = 0.0
            for tok in q_tokens:
                if tok in tf:
                    idf = math.log((1 + n) / (1 + self._df.get(tok, 0))) + 1.0
                    score += (tf[tok] / max(1, len(c["tokens"]))) * idf
            if score > 0:
                results.append({
                    "source": c["source"],
                    "chunk_id": c["chunk_id"],
                    "score": round(score, 5),
                    "text": c["text"],
                })

        results.sort(key=lambda x: x["score"], reverse=True)
        return results[:top_k]

    def is_loaded(self) -> bool:
        return self._loaded

    def status(self) -> Dict[str, Any]:
        if not self._loaded:
            self.load()
        sources = sorted({c["source"] for c in self._chunks})
        return {
            "loaded": self._loaded,
            "documents": len(sources),
            "chunks": len(self._chunks),
            "corpus_dir": str(self.corpus_dir),
            "sources": sources,
        }

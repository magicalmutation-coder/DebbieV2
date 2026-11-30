import os
import json
import requests
from typing import Optional, Dict, List
from app.services.settings_manager import SettingsManager


class AIAnalyzer:
    def __init__(self, settings_manager: SettingsManager = None, llm_timeout: int = 180, rag_service=None):
        self.settings_manager = settings_manager
        self.llm_timeout = llm_timeout
        self.rag_service = rag_service

    def _get_config(self) -> Dict:
        if self.settings_manager:
            return self.settings_manager.get_active_config()
        return {
            "provider_id": os.environ.get("PA_LLM_PROVIDER", "ollama"),
            "base_url": os.environ.get("PA_LLM_BASE_URL", "http://127.0.0.1:11434"),
            "api_key": "",
            "model": os.environ.get("PA_LLM_MODEL", os.environ.get("AI_MODEL", "")),
        }

    def plan_exploits(self, findings: list, candidates: list, target: str) -> dict:
        """Ask the LLM to plan which exploits to run based on findings and a numbered candidate list."""
        if not findings:
            return {"plan": [], "strategy": "No services to exploit"}

        config = self._get_config()
        references = self._retrieve_references(findings)
        prompt = self._build_exploit_plan_prompt(findings, candidates, target, references)
        response = self._call_llm(prompt, config, max_tokens=3000)

        if response is None:
            return {"plan": [], "strategy": "LLM unavailable, using fallback search"}

        result = self._parse_exploit_plan(response, candidates)
        result["references_used"] = [r["source"] for r in references]
        return result

    def _retrieve_references(self, findings: list, top_k: int = 3) -> list:
        """Retrieve relevant walkthrough snippets for the discovered services."""
        if not self.rag_service:
            return []
        try:
            terms = []
            for f in findings:
                for key in ("service", "product", "version"):
                    v = (f.get(key) or "").strip()
                    if v:
                        terms.append(v)
            query = " ".join(terms)
            if not query:
                return []
            return self.rag_service.search(query, top_k=top_k)
        except Exception as e:
            print(f"[penpal] RAG retrieval failed: {e}")
            return []

    def adapt_strategy(self, findings: list, exploit_results: list, target: str, iteration: int, candidates: list = None) -> dict:
        """Ask the LLM to adapt its exploitation strategy based on what worked/failed."""
        config = self._get_config()
        prompt = self._build_adapt_prompt(findings, exploit_results, target, iteration, candidates)
        response = self._call_llm(prompt, config, max_tokens=3000)

        if response is None:
            return {"continue": False, "next_actions": [], "reasoning": "LLM unavailable"}

        return self._parse_adapt_response(response, candidates)

    def analyze_exploitation(self, findings: list, exploit_results: list, sessions: list, target: str) -> dict:
        """Final analysis of the exploitation phase."""
        config = self._get_config()
        prompt = self._build_exploit_analysis_prompt(findings, exploit_results, sessions, target)
        response = self._call_llm(prompt, config, max_tokens=3000)

        if response is None:
            result = {
                "summary": "Exploitation analysis unavailable",
                "risk_level": "unknown",
                "compromised": [],
                "failed_attempts": [],
                "recommendations": [],
            }
        else:
            result = self._parse_exploit_analysis(response)
        result["compromised"] = [
            {
                "host": target,
                "session_id": session.get("session_id"),
                "session_type": session.get("session_type"),
                "module": session.get("module"),
                "port": session.get("port"),
                "state": "active",
            }
            for session in sessions
            if session.get("session_id") is not None
        ]
        result["failed_attempts"] = [
            {
                "port": attempt.get("port"),
                "module": attempt.get("module"),
                "reason": attempt.get("output", "Exploit failed"),
            }
            for attempt in exploit_results
            if attempt.get("status") != "success"
        ]
        return result

    def analyze_findings(self, findings: list, scan_mode: str, target: str) -> dict:
        if not findings:
            return {
                "summary": "No open ports or services found. Target appears to have no network-accessible services.",
                "risk_level": "low",
                "recommendations": [],
                "vulnerabilities": [],
                "details": []
            }

        config = self._get_config()
        prompt = self._build_prompt(findings, scan_mode, target)
        response = self._call_llm(prompt, config)

        if response is None:
            return {
                "summary": "AI analysis unavailable. Raw findings are provided in the report.",
                "risk_level": "unknown",
                "recommendations": ["Review findings manually."],
                "vulnerabilities": [],
                "details": [],
                "raw_ai": None
            }

        return self._parse_response(response, findings)

    def _build_prompt(self, findings: list, scan_mode: str, target: str) -> str:
        findings_text = json.dumps(findings, indent=2)

        return f"""You are a cybersecurity expert analyzing network scan results.

TARGET: {target}
SCAN MODE: {scan_mode}

NMAP FINDINGS:
{findings_text}

Analyze these findings and respond in JSON format with this exact structure:
{{
    "summary": "Brief overall assessment (1-2 sentences)",
    "risk_level": "critical|high|medium|low",
    "recommendations": ["actionable recommendation 1", "actionable recommendation 2", ...],
    "vulnerabilities": [
        {{
            "port": port_number,
            "service": "service name",
            "severity": "critical|high|medium|low",
            "description": "what the vulnerability is",
            "impact": "what could happen if exploited"
        }}
    ],
    "details": [
        {{
            "finding": "description of finding",
            "analysis": "detailed analysis"
        }}
    ]
}}

Focus on:
1. Known vulnerable versions
2. Services that shouldn't be exposed
3. Default credentials or configurations
4. Missing security controls
5. Attack vectors

Respond ONLY with valid JSON, no markdown or extra text."""

    def _call_llm(self, prompt: str, config: Dict, max_tokens: int = 2000) -> Optional[str]:
        try:
            base_url = config.get("base_url", "")
            api_key = config.get("api_key", "")
            model = config.get("model", "")
            provider_id = str(config.get("provider_id", "")).lower()

            if not base_url:
                print("[penpal] No AI provider configured")
                return None

            base = base_url.rstrip("/")
            native_ollama = (
                provider_id == "ollama"
                and not base.endswith(("/v1", "/openai/v1", "/chat/completions"))
            )
            messages = [
                {"role": "system", "content": "You are a cybersecurity exploitation expert. Always respond in valid JSON format. You have access to Metasploit Framework modules."},
                {"role": "user", "content": prompt},
            ]
            if native_ollama:
                # Avoid hidden reasoning consuming the whole token budget and
                # require JSON from local Ollama models used by Dawn.
                url = f"{base}/api/chat"
                payload = {
                    "model": model,
                    "messages": messages,
                    "stream": False,
                    "think": False,
                    "format": "json",
                    "options": {"temperature": 0.3, "num_predict": max_tokens},
                }
            else:
                # OpenAI-compatible endpoints live under /v1/chat/completions.
                if base.endswith("/chat/completions"):
                    url = base
                elif base.endswith("/v1") or base.endswith("/openai/v1"):
                    url = f"{base}/chat/completions"
                else:
                    url = f"{base}/v1/chat/completions"
                payload = {
                    "model": model,
                    "messages": messages,
                    "temperature": 0.3,
                    "max_tokens": max_tokens,
                }

            headers = {"Content-Type": "application/json"}
            if api_key:
                headers["Authorization"] = f"Bearer {api_key}"

            print(f"[penpal] Calling AI: {config.get('provider_id')} / {model}")
            response = requests.post(url, json=payload, headers=headers, timeout=self.llm_timeout)
            response.raise_for_status()
            data = response.json()

            if native_ollama:
                content = data.get("message", {}).get("content", "")
                usage = {
                    "prompt_tokens": data.get("prompt_eval_count", 0),
                    "completion_tokens": data.get("eval_count", 0),
                }
            else:
                content = data["choices"][0]["message"]["content"]
                usage = data.get("usage")
            if not content:
                raise ValueError("AI provider returned empty content")

            # Account for token usage (reported or estimated)
            try:
                from app.services.token_counter import TokenCounter
                TokenCounter.record(prompt, content, usage,
                                    provider=config.get("provider_id", ""), model=model)
            except Exception:
                pass

            return content

        except Exception as e:
            print(f"[penpal] AI error: {str(e)}")
            return None

    def _parse_response(self, response: str, findings: list) -> dict:
        try:
            cleaned = response.strip()
            if cleaned.startswith("```"):
                cleaned = cleaned.split("\n", 1)[1]
                if cleaned.endswith("```"):
                    cleaned = cleaned[:-3]

            result = json.loads(cleaned)

            required_keys = ["summary", "risk_level", "recommendations", "vulnerabilities", "details"]
            for key in required_keys:
                if key not in result:
                    result[key] = [] if key in ["recommendations", "vulnerabilities", "details"] else ""

            if result["risk_level"] not in ["critical", "high", "medium", "low"]:
                result["risk_level"] = "unknown"

            return result

        except json.JSONDecodeError:
            return {
                "summary": response[:500] if response else "AI analysis failed to parse.",
                "risk_level": "unknown",
                "recommendations": [],
                "vulnerabilities": [],
                "details": [],
                "raw_ai": response
            }

    def _build_exploit_plan_prompt(self, findings: list, candidates: list, target: str, references: list = None) -> str:
        findings_text = json.dumps(findings, indent=2)
        candidates_text = self._format_candidates(candidates)
        reference_text = ""
        if references:
            blocks = []
            for r in references:
                snippet = r["text"][:900]
                blocks.append(f"--- from {r['source']} ---\n{snippet}")
            reference_text = (
                "\nREFERENCE MATERIAL (excerpts from prior real-world walkthroughs; "
                "use as hints, do not copy verbatim):\n" + "\n\n".join(blocks) + "\n"
            )

        return f"""You are an exploitation planner. Given these scan results, create an exploitation plan.

TARGET: {target}

NMAP FINDINGS:
{findings_text}
{reference_text}
CANDIDATE EXPLOIT MODULES (choose ONLY by ID number - do NOT invent module names):
{candidates_text}

Create an ordered, adaptive exploitation sequence. Select only candidates from the numbered list.
Each candidate shows the DETECTED product for that port. Choose a module only if it targets
that product (e.g. an OpenSSH module for OpenSSH, an Apache module for Apache httpd). A module
whose name refers to a different product is guaranteed to fail - do not select it.
Prefer exact CVE-reference/service-candidate matches, then KEV-listed and higher-CVSS findings,
then Metasploit rank. Each candidate includes its exact target host: preserve that host in the
chosen action. CVE/module matches are prioritization evidence, not proof of vulnerability.
Avoid redundant modules against a host/port after a session or proof is obtained.

Respond in JSON:
{{
    "strategy": "Overall exploitation strategy description",
    "plan": [
        {{
            "candidate_id": 3,
            "target_host": "host from selected candidate",
            "target_port": port_number,
            "reasoning": "why this exploit for this service",
            "priority": 1
        }}
    ],
    "notes": "Any additional notes about the approach"
}}

Pick candidate_id values ONLY from the numbered list above. Be aggressive but realistic.
Respond ONLY with valid JSON."""

    def _format_candidates(self, candidates: list) -> str:
        """Format candidate modules as a numbered list for the LLM."""
        if not candidates:
            return "No candidate modules available."
        lines = []
        for c in candidates:
            if isinstance(c, dict):
                cid = c.get("id")
                module = c.get("module", "")
                service = c.get("service", "")
                port = c.get("port", "")
                desc = (c.get("description") or "")[:80]
                cves = ",".join(c.get("cve_ids") or []) or "no exact CVE ref"
                kev = " KEV" if c.get("kev") else ""
                cvss = c.get("cvss")
                score = f" CVSS={cvss}" if cvss is not None else ""
                product = c.get("product") or ""
                prod = f", product={product}" if product else ""
                lines.append(
                    f"[{cid}] {module} (host={c.get('host', '')}, service={service}{prod}, "
                    f"port={port}; CVEs={cves}{kev}{score}) - {desc}"
                )
            else:
                lines.append(str(c))
        return "\n".join(lines)

    def _resolve_candidate(self, candidate_id, candidates: list):
        """Resolve a candidate ID to its real module path and port. Returns (module, port)."""
        if candidate_id is None:
            return None, None
        if isinstance(candidate_id, str):
            candidate_id = candidate_id.strip().strip("[] ")
        try:
            cid = int(candidate_id)
        except (ValueError, TypeError):
            return None, None
        for c in candidates:
            if isinstance(c, dict) and c.get("id") == cid:
                return c.get("module"), c.get("port")
        return None, None

    def _candidate_by_id(self, candidate_id, candidates: list):
        if isinstance(candidate_id, str):
            candidate_id = candidate_id.strip().strip("[] ")
        try:
            cid = int(candidate_id)
        except (TypeError, ValueError):
            return {}
        return next(
            (candidate for candidate in candidates
             if isinstance(candidate, dict) and candidate.get("id") == cid),
            {},
        )

    def _parse_exploit_plan(self, response: str, candidates: list = None) -> dict:
        candidates = candidates or []
        try:
            cleaned = response.strip()
            if cleaned.startswith("```"):
                cleaned = cleaned.split("\n", 1)[1]
                if cleaned.endswith("```"):
                    cleaned = cleaned[:-3]
            result = json.loads(cleaned)
            if not isinstance(result, dict):
                return {"plan": [], "strategy": "AI response must be a JSON object"}
            raw_plan = result.get("plan", [])
            if not isinstance(raw_plan, list):
                raw_plan = []
            # Resolve candidate IDs to real module paths and ports
            plan = []
            for step in raw_plan:
                if not isinstance(step, dict):
                    continue
                module, port = self._resolve_candidate(step.get("candidate_id"), candidates)
                if module:
                    candidate = self._candidate_by_id(step.get("candidate_id"), candidates)
                    step["module"] = module
                    step["target_port"] = port
                    step["target_host"] = candidate.get("host", "")
                    step["cve_ids"] = candidate.get("cve_ids", [])
                    plan.append(step)
            result["plan"] = plan
            return result
        except json.JSONDecodeError:
            return {"plan": [], "strategy": response[:300], "parse_error": True}

    def _build_adapt_prompt(self, findings: list, exploit_results: list, target: str, iteration: int, candidates: list = None) -> str:
        findings_text = json.dumps(findings, indent=2)
        results_text = json.dumps(exploit_results, indent=2)
        candidates_text = self._format_candidates(candidates or [])

        return f"""You are an adaptive exploitation controller. This is iteration {iteration}.

ASSESSMENT TARGET(S): {target}
ORIGINAL FINDINGS:
{findings_text}

EXPLOIT RESULTS SO FAR:
{results_text}

REMAINING CANDIDATE MODULES (choose ONLY by ID number - do NOT invent module names):
{candidates_text}

Analyze the observed attempts and session evidence. Decide whether to take another step.
Choose only an unattempted candidate ID from the remaining list, preserving its exact target_host.
Continue to other hosts/services
when useful; do not repeat a module/port that already has a result, and do not claim that CVE
references prove exploitability or that one step depended on another unless evidence shows it.

Respond in JSON:
{{
    "continue": true/false,
    "reasoning": "why continuing or stopping",
    "next_actions": [
        {{
            "candidate_id": 5,
            "target_host": "host from selected candidate",
            "target_port": port,
            "reasoning": "why trying this next"
        }}
    ],
    "compromised_services": ["list of services that were successfully exploited"]
}}

Respond ONLY with valid JSON."""

    def _parse_adapt_response(self, response: str, candidates: list = None) -> dict:
        candidates = candidates or []
        try:
            cleaned = response.strip()
            if cleaned.startswith("```"):
                cleaned = cleaned.split("\n", 1)[1]
                if cleaned.endswith("```"):
                    cleaned = cleaned[:-3]
            result = json.loads(cleaned)
            if not isinstance(result, dict):
                return {"continue": False, "next_actions": [], "reasoning": "AI response must be a JSON object"}
            should_continue = result.get("continue", False)
            if isinstance(should_continue, str):
                should_continue = should_continue.strip().lower() in ("true", "yes", "1")
            result["continue"] = bool(should_continue)
            # Resolve candidate IDs to real module paths and ports
            actions = []
            raw_actions = result.get("next_actions", [])
            if isinstance(raw_actions, dict):
                raw_actions = [raw_actions]
            if not isinstance(raw_actions, list):
                raw_actions = []
            for action in raw_actions:
                if not isinstance(action, dict):
                    continue
                module, port = self._resolve_candidate(action.get("candidate_id"), candidates)
                if module:
                    candidate = self._candidate_by_id(action.get("candidate_id"), candidates)
                    options = action.get("options", {})
                    if isinstance(options, str):
                        parsed_options = {}
                        for item in options.split(","):
                            if "=" in item:
                                key, value = item.split("=", 1)
                                value = value.strip()
                                if value.lower() in ("true", "false"):
                                    value = value.lower() == "true"
                                parsed_options[key.strip()] = value
                        options = parsed_options
                    action["options"] = options if isinstance(options, dict) else {}
                    action["module"] = module
                    action["target_port"] = port
                    action["target_host"] = candidate.get("host", "")
                    action["cve_ids"] = candidate.get("cve_ids", [])
                    actions.append(action)
            result["next_actions"] = actions
            return result
        except json.JSONDecodeError:
            return {"continue": False, "next_actions": [], "reasoning": response[:300]}

    def _build_exploit_analysis_prompt(self, findings: list, exploit_results: list, sessions: list, target: str) -> str:
        findings_text = json.dumps(findings, indent=2)
        results_text = json.dumps(exploit_results, indent=2)
        sessions_text = json.dumps(sessions, indent=2)

        success_count = sum(
            1 for r in exploit_results
            if r.get("status") in ("success", "proof_obtained")
        )
        proof_only_count = sum(1 for r in exploit_results if r.get("status") == "proof_obtained")

        return f"""You are a post-exploitation analyst. Summarize the exploitation results HONESTLY.

TARGET: {target}
NUMBER OF ACTIVE SESSIONS: {len(sessions)}
NUMBER OF VERIFIED EXPLOIT/PROOF RESULTS: {success_count}
READ-ONLY PROOF RESULTS WITHOUT A SESSION: {proof_only_count}

SCAN FINDINGS:
{findings_text}

EXPLOIT ATTEMPTS:
{results_text}

ACTIVE SESSIONS:
{sessions_text}

IMPORTANT RULES:
- A service is ONLY "compromised" if there is an ACTIVE SESSION for it (session_id is not null).
- If there are 0 sessions, do NOT list anything as compromised.
- A read-only native proof may confirm code execution without creating a session; report it as proof, not as a compromised session.
- "risk_level" must be EXACTLY one word: critical, high, medium, or low.
- Base everything strictly on the data above. Do not invent CVEs.

Respond in JSON:
{{
    "summary": "Honest overall summary of exploitation results",
    "risk_level": "critical",
    "compromised": [],
    "failed_attempts": [
        {{"port": port, "module": "module tried", "reason": "why it failed"}}
    ],
    "recommendations": ["next steps or remediation"]
}}

Respond ONLY with valid JSON."""

    def _parse_exploit_analysis(self, response: str) -> dict:
        try:
            cleaned = response.strip()
            if cleaned.startswith("```"):
                cleaned = cleaned.split("\n", 1)[1]
                if cleaned.endswith("```"):
                    cleaned = cleaned[:-3]
            result = json.loads(cleaned)
            if not isinstance(result, dict):
                return {
                    "summary": "AI response must be a JSON object",
                    "risk_level": "unknown",
                    "compromised": [],
                    "failed_attempts": [],
                    "recommendations": [],
                }
            for key in ["summary", "risk_level", "compromised", "failed_attempts", "recommendations"]:
                if key not in result:
                    result[key] = [] if key in ["compromised", "failed_attempts", "recommendations"] else ""
            if not isinstance(result.get("summary"), str):
                result["summary"] = str(result["summary"])
            risk_level = result.get("risk_level")
            result["risk_level"] = risk_level.lower() if isinstance(risk_level, str) else "unknown"
            if result["risk_level"] not in ["critical", "high", "medium", "low"]:
                result["risk_level"] = "unknown"
            for key in ("compromised", "failed_attempts", "recommendations"):
                value = result.get(key)
                if isinstance(value, str) and value and key == "recommendations":
                    result[key] = [value]
                elif not isinstance(value, list):
                    result[key] = []
            return result
        except json.JSONDecodeError:
            return {
                "summary": response[:500],
                "risk_level": "unknown",
                "compromised": [],
                "failed_attempts": [],
                "recommendations": [],
                "raw_ai": response
            }

from datetime import datetime, timezone
from typing import Any, Dict

from flask import has_request_context, request


REPORT_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light">
  <title>Security Assessment - {{ scan_id|e }}</title>
  <style>
    :root{--navy:#13283d;--blue:#174f82;--teal:#11666b;--ink:#1c2b38;--muted:#394b5c;--line:#cbd5de;--paper:#fff;--bg:#edf1f5;--critical:#a42635;--high:#a94326;--medium:#79520b;--low:#245a89}
    *{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.58 Inter,"Segoe UI",Arial,sans-serif}a{color:var(--blue)}
    .toolbar{position:sticky;top:0;z-index:2;display:flex;justify-content:flex-end;gap:8px;padding:10px max(20px,calc((100vw - 1120px)/2));border-bottom:1px solid var(--line);background:#fffffff2}
    .button{display:inline-block;padding:8px 13px;border:1px solid var(--blue);border-radius:5px;background:var(--blue);color:#fff;font:inherit;font-size:12px;font-weight:600;text-decoration:none;cursor:pointer}.button.secondary{background:#fff;color:var(--blue)}
    .report{width:min(1120px,calc(100% - 40px));margin:26px auto 60px}.cover{position:relative;overflow:hidden;min-height:290px;padding:42px 48px;border-radius:10px;background:linear-gradient(125deg,#13283d,#1b4962 70%,#147b7c);color:white;box-shadow:0 12px 32px #13283d1c}
    .cover:after{position:absolute;right:-130px;bottom:-300px;width:560px;height:560px;border:1px solid #ffffff20;border-radius:50%;box-shadow:0 0 0 38px #ffffff08,0 0 0 80px #ffffff06;content:""}.eyebrow{margin:0 0 18px;color:#c1dcdf;font-size:10px;font-weight:750;letter-spacing:.16em;text-transform:uppercase}
    .cover h1{position:relative;z-index:1;max-width:760px;margin:0;font-size:clamp(32px,5vw,50px);letter-spacing:-.035em;line-height:1.08}.cover .subtitle{position:relative;z-index:1;max-width:680px;margin:16px 0 24px;color:#e0ebf1;font-size:15px}
    .cover-meta{position:relative;z-index:1;display:flex;flex-wrap:wrap;gap:10px 28px;color:#fff;font-size:11px}.cover-meta strong{display:block;color:#b9dcdb;font-size:9px;letter-spacing:.1em;text-transform:uppercase}
    .notice{display:flex;gap:12px;margin:16px 0 26px;padding:13px 16px;border:1px solid #c7dfdc;border-left:4px solid var(--teal);border-radius:5px;background:#eaf5f3;color:#25484a;font-size:11px}
    .layout{display:grid;grid-template-columns:190px minmax(0,1fr);gap:22px;align-items:start}.toc{position:sticky;top:64px;padding:15px;border:1px solid var(--line);border-radius:7px;background:var(--paper)}.toc h2{margin:0 0 8px;color:var(--muted);font-size:9px;letter-spacing:.12em;text-transform:uppercase}.toc a{display:block;padding:5px 0;color:var(--navy);font-size:11px;text-decoration:none}.toc a:hover{color:var(--teal)}
    main{min-width:0}.section{margin:0 0 18px;padding:23px 25px;border:1px solid var(--line);border-radius:7px;background:var(--paper);box-shadow:0 2px 9px #13283d08}.section h2{margin:0 0 4px;color:var(--navy);font-size:20px;letter-spacing:-.02em}.intro{margin:0 0 15px;color:var(--muted);font-size:11px}h3{margin:18px 0 7px;color:#24455e;font-size:13px}p{margin:7px 0 11px}.summary{font-size:13px;line-height:1.75}.risk-line{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:12px 0 16px}
    .pill{display:inline-flex;padding:2px 8px;border:1px solid var(--line);border-radius:999px;background:#f6f8fa;color:var(--navy);font-size:9px;font-weight:750;letter-spacing:.04em;text-transform:uppercase;overflow-wrap:anywhere}.pill.critical{border-color:#efc9cf;background:#fff0f2;color:var(--critical)}.pill.high{border-color:#f0d2c8;background:#fff3ee;color:var(--high)}.pill.medium{border-color:#eadbb8;background:#fff8e8;color:var(--medium)}.pill.low{border-color:#c9dcef;background:#eef6ff;color:var(--low)}
    .kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin:14px 0 4px}.kpi{min-height:78px;padding:13px;border:1px solid var(--line);border-top:3px solid var(--blue);border-radius:5px;background:#fbfcfd}.kpi.critical{border-top-color:var(--critical)}.kpi.high{border-top-color:var(--high)}.kpi.medium{border-top-color:var(--medium)}.number{display:block;color:var(--navy);font-size:24px;font-weight:750;line-height:1.1}.label{display:block;margin-top:5px;color:var(--muted);font-size:9px;font-weight:700;letter-spacing:.07em;text-transform:uppercase}
    .facts{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px 20px;margin:12px 0 2px}.fact{padding:8px 0;border-bottom:1px solid #edf1f4;overflow-wrap:anywhere}.fact-label{display:block;color:var(--muted);font-size:9px;font-weight:700;letter-spacing:.07em;text-transform:uppercase}.fact-value{color:var(--navy);font-weight:600}.small{font-size:10px}.muted{color:var(--muted)}
    .table-wrap{width:100%;overflow-x:auto}table{width:100%;margin:9px 0 3px;border-collapse:collapse;text-align:left;font-size:10px}thead{display:table-header-group}th{padding:8px;border-bottom:2px solid #9eafbe;background:#e2e8ee;color:#172f45;font-size:8px;font-weight:750;letter-spacing:.06em;text-transform:uppercase;vertical-align:top}td{padding:8px;border-bottom:1px solid #d6dfe7;vertical-align:top;overflow-wrap:anywhere}tbody tr{break-inside:avoid}
    .card{margin:11px 0;padding:13px;border:1px solid var(--line);border-radius:5px;break-inside:avoid}.card h3{margin:0 0 9px}.mono,code,pre{font-family:"Cascadia Code",Consolas,"Courier New",monospace}code{padding:1px 4px;border-radius:3px;background:#f0f3f6;color:#24435c;font-size:9px;overflow-wrap:anywhere}pre{max-width:100%;margin:8px 0 0;padding:11px;border:1px solid #e2e8ed;border-radius:4px;background:#f7f9fb;color:#263b4d;font-size:9px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere}
    .module-list{margin:0;padding-left:15px}.module-list li{margin:3px 0}.empty{padding:12px;border:1px dashed #cbd6df;border-radius:5px;background:#fafcfd;color:var(--muted);font-size:11px}.remediation-list{padding-left:19px}.remediation-list li{margin:7px 0}
    table.chat td{vertical-align:top}table.chat td.mono{white-space:nowrap;color:var(--muted)}
    .pill.chat-attack{background:#fdecea;color:var(--critical)}.pill.chat-success{background:#e6f4ea;color:#1e6b3a}.pill.chat-failure{background:#fbeae5;color:var(--high)}.pill.chat-alert{background:#fdf3e0;color:var(--medium)}.pill.chat-plan{background:#e8f1f8;color:var(--blue)}.pill.chat-intel{background:#e4f1f1;color:var(--teal)}.pill.chat-kudos{background:#f3ecf8;color:#5b3a86}
    .footer{padding:16px 5px;color:var(--muted);font-size:9px;text-align:center}.page-break{break-before:page}
    @media(max-width:760px){.layout{grid-template-columns:1fr}.toc{position:static}.toc nav{columns:2}.kpis{grid-template-columns:repeat(2,minmax(0,1fr))}.cover{padding:32px 26px}.section{padding:19px 16px}}
    @media(max-width:480px){.report{width:calc(100% - 20px);margin-top:10px}.toolbar{padding:8px}.button{padding:7px 9px;font-size:10px}.facts{grid-template-columns:1fr}.cover{padding:28px 20px}}
    @page{size:A4;margin:15mm 13mm 17mm}
    @media print{body{background:#fff!important;color:#172532;font-size:9pt;-webkit-print-color-adjust:exact;print-color-adjust:exact}.toolbar,.toc{display:none!important}.report{width:100%;margin:0}.layout{display:block}.cover{min-height:0;padding:30mm 16mm 22mm;border-radius:0;box-shadow:none;break-after:page}.section{margin:0 0 7mm;padding:6mm;border-color:#ccd5dd;border-radius:0;box-shadow:none}.section h2,h3{break-after:avoid}.card,.kpi,.notice{break-inside:avoid}.table-wrap{overflow:visible}table{font-size:8pt}th{background:#edf2f5!important}tr{break-inside:avoid}a{color:inherit;text-decoration:none}.footer{border-top:1px solid #d9e1e8}}
  </style>
</head>
<body>
  <div class="toolbar">
    <button class="button" type="button" onclick="window.print()">Print / Save PDF</button>
    <a class="button secondary" href="{{ download_json_url|e }}">Download JSON</a>
    <a class="button secondary" href="{{ download_html_url|e }}">Download HTML</a>
  </div>
  <div class="report">
    <header class="cover">
      <p class="eyebrow">Dawn | Authorized Security Assessment</p>
      <h1>Security Assessment Report</h1>
      <p class="subtitle">Observed exposure, vulnerability intelligence, and execution evidence for the authorized target.</p>
      <div class="cover-meta">
        <div><strong>Assessment ID</strong>{{ scan_id|e }}</div>
        <div><strong>Target</strong>{{ report.target|default('Not recorded', true)|e }}</div>
        <div><strong>Mode</strong>{{ report.mode|default('Not recorded', true)|replace('_',' ')|title|e }}</div>
        <div><strong>Assessment period</strong>{{ start_time|e }}{% if end_time %} &mdash; {{ end_time|e }}{% endif %}</div>
        <div><strong>Generated</strong>{{ generated_at|e }}</div>
      </div>
    </header>
    <div class="notice"><strong>CONFIDENTIAL</strong><span>Prepared for authorized security review. Distribute only to approved recipients. Testing must remain within the written scope and authorization for the target.</span></div>
    <div class="layout">
      <aside class="toc"><h2>Contents</h2><nav>
        <a href="#summary">Executive summary</a><a href="#comms">Swarm comms</a><a href="#scope">Scope &amp; method</a><a href="#findings">Findings &amp; CVEs</a><a href="#matches">CVE / module evidence</a><a href="#sessions">Session evidence</a><a href="#local-escalation">Local escalation candidates</a><a href="#sequence">Adaptive sequence</a><a href="#remediation">Remediation</a><a href="#limitations">Limitations</a><a href="#appendix">Appendix</a>
      </nav></aside>
      <main>
        <section class="section" id="summary">
          <h2>Executive summary</h2><p class="intro">Assessment outcome and prioritized evidence.</p>
          <p class="summary">{{ executive_summary|e }}</p>
          <div class="risk-line"><span class="muted small">Overall risk</span><span class="pill {{ risk_class|e }}">{{ risk_level|e }}</span><span class="pill">{{ report.status|default('status not recorded', true)|replace('_',' ')|e }}</span></div>
          <div class="kpis">
            <div class="kpi critical"><span class="number">{{ severity_counts.critical }}</span><span class="label">Critical findings</span></div>
            <div class="kpi high"><span class="number">{{ severity_counts.high }}</span><span class="label">High findings</span></div>
            <div class="kpi medium"><span class="number">{{ severity_counts.medium }}</span><span class="label">Medium findings</span></div>
            <div class="kpi"><span class="number">{{ findings|length }}</span><span class="label">Total service findings</span></div>
          </div>
          <div class="facts">
            <div class="fact"><span class="fact-label">Open ports</span><span class="fact-value">{{ open_ports }}</span></div>
            <div class="fact"><span class="fact-label">Hosts represented</span><span class="fact-value">{{ unique_hosts }}</span></div>
            <div class="fact"><span class="fact-label">CVE records</span><span class="fact-value">{{ cve_count }}</span></div>
            <div class="fact"><span class="fact-label">Sessions observed during scan</span><span class="fact-value">{{ sessions_observed }}</span></div>
            <div class="fact"><span class="fact-label">Read-only proof results</span><span class="fact-value">{{ proofs_observed }}</span></div>
            <div class="fact"><span class="fact-label">Duration</span><span class="fact-value">{{ duration|e }}</span></div>
            <div class="fact"><span class="fact-label">Scope guard</span><span class="fact-value">{{ 'Enabled' if report.scope_guard_enabled else 'Not recorded as enabled' }}</span></div>
          </div>
        </section>

        <section class="section page-break" id="comms">
          <h2>Swarm comms transcript</h2><p class="intro">Bot coordination chatter recorded while the swarm worked this target.</p>
          {% if comms_messages %}
          <div class="facts">
            <div class="fact"><span class="fact-label">Campaign</span><span class="fact-value"><code>{{ comms_campaign_id|e }}</code></span></div>
            <div class="fact"><span class="fact-label">Messages</span><span class="fact-value">{{ comms_messages|length }}</span></div>
          </div>
          <div class="table-wrap"><table class="chat"><thead><tr><th>Time</th><th>Bot</th><th>Kind</th><th>Message</th></tr></thead><tbody>
            {% for msg in comms_messages %}<tr>
              <td class="mono">{{ msg.time|e }}</td>
              <td>{{ msg.bot_id|e }}</td>
              <td><span class="pill chat-{{ msg.kind|e }}">{{ msg.kind|e }}</span></td>
              <td>{{ msg.text|e }}</td>
            </tr>{% endfor %}
          </tbody></table></div>
          {% if comms_truncated %}<p class="muted small">Showing the most recent messages only; earlier entries remain in the campaign board.</p>{% endif %}
          <p class="muted small">Persona dialogue is illustrative. Technical claims elsewhere in this report come from measured findings, not from bot conversation.</p>
          {% else %}
          <p class="empty">No swarm campaign was run for this scan, so there is no comms transcript to show. Campaigns are started explicitly from a completed scan.</p>
          {% endif %}
        </section>

        <section class="section" id="scope">
          <h2>Scope &amp; methodology</h2><p class="intro">The scan and execution phases ran against the authorized target recorded below.</p>
          <div class="facts">
            <div class="fact"><span class="fact-label">Target</span><span class="fact-value">{{ report.target|default('Not recorded', true)|e }}</span></div>
            <div class="fact"><span class="fact-label">Resolved target</span><span class="fact-value">{{ report.resolved_target|default(report.target|default('Not recorded', true), true)|e }}</span></div>
            <div class="fact"><span class="fact-label">Start</span><span class="fact-value">{{ start_time|e }}</span></div>
            <div class="fact"><span class="fact-label">Finish</span><span class="fact-value">{{ end_time|e }}</span></div>
          </div>
          {% if report.follow_on_origin %}
            <h3>Follow-on assessment origin</h3>
            <p>This assessment was operator-triggered from source session <code>{{ report.follow_on_origin.session_id|e }}</code> on {{ report.follow_on_origin.source_host|e }}. The target was tested directly from Dawn's network; a network pivot was <strong>not</strong> established.</p>
          {% endif %}
          {% if report.nuclear_mode %}<p><span class="pill high">Operator-authorized nuclear mode</span> Bounded multi-host exploit and local escalation budgets were enabled by an explicit authorization phrase. Review the audit record and every step before presenting this report.</p>{% endif %}
          {% if report.ctf_mode %}<p><span class="pill high">CTF protocol engaged</span> An operator-authorized capture-the-flag run used expanded attempt budgets with the same phrase gate, per-host caps, and scope checks as nuclear mode. Flag captures recorded below are operator evidence, not vulnerability findings.</p>{% endif %}
          <p>Methodology: {{ methodology|e }} Service/version observations are enriched with NVD and CISA KEV data when available, followed by constrained candidate lookup and sequential execution through configured providers.</p>
          <p class="muted small">A version/CVE association, KEV flag, CVSS score, or module reference is a prioritization signal. It is not, by itself, proof of target applicability or exploitability.</p>
        </section>

        <section class="section" id="findings">
          <h2>Findings &amp; CVE evidence</h2><p class="intro">Service observations and associated vulnerability intelligence.</p>
          {% if findings %}
            {% for finding in findings %}
              <article class="card">
                <h3>Finding {{ loop.index }} &mdash; {{ finding.service|default('Service not identified', true)|e }} on {{ finding.host|default(report.target, true)|e }}:{{ finding.port|default('?', true)|e }}</h3>
                <div class="facts">
                  <div class="fact"><span class="fact-label">Protocol / state</span><span class="fact-value">{{ finding.protocol|default('tcp', true)|e }} / {{ finding.state|default('unknown', true)|e }}</span></div>
                  <div class="fact"><span class="fact-label">Product / version</span><span class="fact-value">{{ finding.product|default('Not identified', true)|e }} {{ finding.version|default('', true)|e }}</span></div>
                </div>
                {% if finding.live_cves %}
                  <div class="table-wrap"><table><thead><tr><th>CVE</th><th>CVSS</th><th>Severity</th><th>CISA KEV</th><th>Description</th></tr></thead><tbody>
                    {% for cve in finding.live_cves %}<tr><td><code>{{ cve.id|default('Unknown', true)|e }}</code></td><td>{{ cve.score|default('N/A', true)|e }}</td><td>{{ cve.severity|default('Unknown', true)|e }}</td><td>{{ 'Yes' if cve.kev else 'No / unknown' }}</td><td>{{ cve.description|default('No description recorded', true)|e }}</td></tr>{% endfor %}
                  </tbody></table></div>
                {% else %}<p class="empty">No CVE enrichment was recorded for this finding.</p>{% endif %}
              </article>
            {% endfor %}
          {% else %}<p class="empty">No service findings were recorded.</p>{% endif %}
        </section>

        <section class="section" id="matches">
          <h2>CVE-to-module evidence</h2><p class="intro">Exact Metasploit CVE-reference results are intersected with modules found for the observed service. Discovery evidence is distinct from execution evidence.</p>
          {% if cve_module_matches %}<div class="table-wrap"><table><thead><tr><th>Finding / CVE</th><th>Exact CVE-reference modules</th><th>Service candidates with same CVE reference</th><th>Evidence status</th></tr></thead><tbody>
            {% for match in cve_module_matches %}<tr>
              <td><strong>{{ match.cve_id|e }}</strong><div class="muted">{{ match.finding.service|default('service', true)|e }} {{ match.finding.product|default('', true)|e }} {{ match.finding.version|default('', true)|e }} &mdash; port {{ match.finding.port|default('?', true)|e }}</div><div class="muted">CVSS {{ match.cvss|default('N/A', true)|e }}{% if match.kev %}; CISA KEV{% endif %}</div></td>
              <td>{% if match.reference_modules %}{% for module in match.reference_modules %}<div><code>{{ module|e }}</code></div>{% endfor %}{% else %}<span class="muted">No indexed module reference</span>{% endif %}</td>
              <td>{% if match.matched_modules %}{% for module in match.matched_modules %}<div><code>{{ module|e }}</code></div>{% endfor %}{% else %}<span class="muted">No intersection found</span>{% endif %}</td>
              <td>{{ match.status|replace('_',' ')|e }}</td>
            </tr>{% endfor %}
          </tbody></table></div>{% else %}<p class="empty">CVE-to-module lookup was unavailable or no CVEs were enriched; no match should be inferred.</p>{% endif %}
          <p class="muted small">A module reference is metadata evidence, not proof of a vulnerable build. A service-candidate intersection improves relevance but still requires a validated check or proof step.</p>
        </section>

        <section class="section" id="sessions">
          <h2>Session evidence &amp; resume</h2><p class="intro">Recorded session IDs are historical evidence. Attach or verify only sessions Metasploit currently reports as live.</p>
          {% if report_sessions %}<div class="table-wrap"><table><thead><tr><th>Session</th><th>Host / module</th><th>Type</th><th>Current state</th><th>Operator action</th></tr></thead><tbody>
            {% for session in report_sessions %}<tr>
              <td><code>{{ session.session_id|e }}</code></td>
              <td>{{ session.host|default(report.target, true)|e }}{% if session.port %}:{{ session.port|e }}{% endif %}<div class="muted">{{ session.module|default('module not recorded', true)|e }}</div></td>
              <td>{{ session.session_type|default('shell', true)|e }}</td>
              <td>{% if session.active %}<span class="pill low">Live</span>{% elif session_liveness_checked %}<span class="pill">Not live</span>{% else %}<span class="pill">Observed during scan</span>{% endif %}{% if session.identity_verified %}<div class="muted small">Identity output recorded</div>{% endif %}</td>
              <td>
                {% if interactive and session.active %}<a class="button secondary" href="/dawnui/?session={{ session.session_id|urlencode }}">Open session console</a>
                  <button class="button secondary" data-session-id="{{ session.session_id|e }}" onclick="verifyReportSession(this)">Verify access</button>
                {% elif interactive and reopen_enabled and session.reopen_attempt is not none %}<button class="button" data-scan-id="{{ scan_id|e }}" data-attempt-index="{{ session.reopen_attempt }}" onclick="reopenReportSession(this)">Re-establish session</button>
                {% else %}<span class="muted small">No live shell; historical record only</span>{% endif %}
                {% if session.post_exploit_facts and session.post_exploit_facts.status == 'collected' %}<div class="muted small">{{ session.post_exploit_facts.identity|default('identity not captured', true)|e }}; {{ session.post_exploit_facts.os_name|default('OS unknown', true)|e }}; kernel {{ session.post_exploit_facts.kernel_release|default('unknown', true)|e }}</div>{% endif %}
                <div class="session-action-result small" aria-live="polite"></div>
              </td>
            </tr>{% endfor %}
          </tbody></table></div>{% else %}<p class="empty">No session IDs were recorded for this assessment.</p>{% endif %}
        </section>

        <section class="section" id="flags">
          <h2>Captured flags</h2><p class="intro">Flags swept from live sessions during a CTF run. Content is reproduced exactly as read from the target and is bounded per file.</p>
          {% if ctf_flags %}<div class="table-wrap"><table><thead><tr><th>Host</th><th>Path</th><th>Content</th></tr></thead><tbody>
            {% for flag in ctf_flags %}<tr><td>{{ flag.host|default('Unknown', true)|e }}</td><td><code>{{ flag.path|default('Unknown', true)|e }}</code></td><td><pre class="flag-content">{{ flag.content|default('', true)|e }}</pre></td></tr>{% endfor %}
          </tbody></table></div>{% else %}<p class="empty">No flags were captured during this run.</p>{% endif %}
        </section>

        <section class="section" id="local-escalation">
          <h2>Local privilege-escalation candidates</h2><p class="intro">Candidates are derived from read-only session facts and exact Metasploit CVE references. They are not run automatically.</p>
          {% if local_escalation_candidates %}<div class="table-wrap"><table><thead><tr><th>Session / host</th><th>Observed OS / kernel</th><th>CVE evidence</th><th>Local module</th><th>Disposition / action</th></tr></thead><tbody>
            {% for candidate in local_escalation_candidates %}<tr>
              <td><code>{{ candidate.session_id|e }}</code><div class="muted">{{ candidate.host|default('Unknown', true)|e }} ({{ candidate.session_type|default('session', true)|e }})</div></td>
              <td>{{ candidate.os_name|default('OS not identified', true)|e }}<div class="muted">{{ candidate.kernel_release|default('Kernel not identified', true)|e }}</div></td>
              <td><code>{{ candidate.cve_id|e }}</code><div class="muted">CVSS {{ candidate.cvss|default('N/A', true)|e }}{% if candidate.kev %} &middot; CISA KEV{% endif %}</div></td>
              <td><code>{{ candidate.module|e }}</code></td>
              <td><span class="pill medium">{{ candidate.status|replace('_',' ')|e }}</span><div class="muted">Manual approval required. {{ candidate.evidence_basis|default('', true)|e }}</div>
                {% if interactive and candidate.execution_ready and candidate.session_id|string in live_session_ids %}<button class="button" data-scan-id="{{ scan_id|e }}" data-candidate-index="{{ loop.index0 }}" onclick="runLocalEscalation(this)">Approve local escalation</button>
                {% elif not candidate.execution_ready %}<div class="muted small">{{ candidate.execution_reason|default('Module/session compatibility not confirmed.', true)|e }}</div>
                {% else %}<div class="muted small">Source session is not currently live.</div>{% endif %}
                <div class="local-action-result small" aria-live="polite"></div>
              </td>
            </tr>{% endfor %}
          </tbody></table></div>
          <p class="muted small">OS/kernel keyword matches can be false positives. Verify the vendor build and module preconditions in a safe maintenance window before running any local escalation module.</p>
          {% elif post_exploit_assessment %}<div class="table-wrap"><table><thead><tr><th>Session</th><th>Enumeration status</th><th>Details</th></tr></thead><tbody>
            {% for item in post_exploit_assessment %}<tr><td><code>{{ item.session_id|default('N/A', true)|e }}</code></td><td>{{ item.status|replace('_',' ')|e }}</td><td>{{ item.reason|default(item.note|default(item.kernel_release|default('', true), true), true)|e }}</td></tr>{% endfor %}
          </tbody></table></div>
          {% else %}<p class="empty">No local escalation candidates were generated. This is not evidence that the host is not vulnerable to local privilege escalation.</p>{% endif %}
        </section>

        <section class="section" id="sequence">
          <h2>Adaptive exploitation sequence</h2><p class="intro">Steps are shown in execution order. Outcomes and session identifiers come from provider results, not model-generated claims.</p>
          {% if exploit_chain %}<div class="table-wrap"><table><thead><tr><th>#</th><th>Phase / provider</th><th>Target</th><th>Module / method</th><th>CVE links</th><th>Outcome</th><th>Sessions</th><th>Evidence / next-step context</th></tr></thead><tbody>
            {% for step in exploit_chain %}<tr>
              <td>{{ step.sequence|default(loop.index, true) }}</td><td>{{ step.phase|default('Not recorded', true)|replace('_',' ')|e }}</td>
              <td>{{ step.host|default('Unknown', true)|e }}:{{ step.port|default('?', true)|e }}</td><td><code>{{ step.module|default(step.provider|default('Unknown', true), true)|e }}</code></td>
              <td>{% if step.cve_ids %}{% for cve in step.cve_ids %}<code>{{ cve|e }}</code>{% if not loop.last %}<br>{% endif %}{% endfor %}{% else %}<span class="muted">No exact reference recorded</span>{% endif %}</td>
              <td><span class="pill {{ step.status_class|default('low', true)|e }}">{{ step.status|default('unknown', true)|replace('_',' ')|e }}</span></td>
              <td>{% if step.session_ids %}{% for sid in step.session_ids %}<code>{{ sid|e }}</code>{% if not loop.last %}<br>{% endif %}{% endfor %}{% else %}<span class="muted">None</span>{% endif %}</td>
              <td>{% if step.reasoning %}<div>{{ step.reasoning|e }}</div>{% endif %}{% if step.evidence %}<div class="muted">{{ step.evidence|e }}</div>{% endif %}{% if step.post_exploit_observations %}{% for obs in step.post_exploit_observations %}<div class="muted">Session facts: {{ obs.identity|default('identity not captured', true)|e }}; {{ obs.os_name|default('OS unknown', true)|e }}; kernel {{ obs.kernel_release|default('unknown', true)|e }}</div>{% endfor %}{% endif %}{% if step.preceded_by_sessions %}<div class="muted">Prior session context: {{ step.preceded_by_sessions|join(', ')|e }}</div>{% endif %}</td>
            </tr>{% endfor %}
          </tbody></table></div>{% else %}<p class="empty">No exploit execution steps were recorded.</p>{% endif %}
          <p class="muted small">Steps are called a sequence unless a verified state dependency is recorded. This report does not imply privilege escalation, lateral movement, or post-exploitation activity when those steps are absent.</p>
        </section>

        <section class="section" id="remediation">
          <h2>Remediation priorities</h2><p class="intro">Recommendations are tied to observed evidence and should be validated by the asset owner.</p>
          {% if recommendations %}<ol class="remediation">{% for recommendation in recommendations %}<li>{{ recommendation|e }}</li>{% endfor %}</ol>{% else %}<p class="empty">No remediation recommendations were recorded. Review each finding with the responsible service owner.</p>{% endif %}
        </section>

        <section class="section" id="limitations">
          <h2>Limitations &amp; interpretation</h2>
          <ul class="remediation">
            <li>NVD keyword enrichment and banner/version detection can produce false positives; confirm the exact vendor build and configuration.</li>
            <li>Metasploit CVE references and candidate searches are discovery evidence. They do not establish that a specific target is vulnerable.</li>
            <li>A session is reported only when the scan recorded one. A proof result without a session is identified separately.</li>
            <li>Only attempted and recorded checks appear here. Unattempted CVEs and missing output are not negative findings.</li>
            <li>Local escalation entries are unverified candidates unless an explicit, approved execution appears in the sequence. No lateral movement is implied unless it is explicitly evidenced.</li>
          </ul>
        </section>

        <section class="section page-break" id="appendix">
          <h2>Appendix</h2><p class="intro">Run metadata for reproducibility and follow-up.</p>
          <div class="facts"><div class="fact"><span class="fact-label">Assessment ID</span><span class="fact-value mono">{{ scan_id|e }}</span></div><div class="fact"><span class="fact-label">Scan mode</span><span class="fact-value">{{ report.mode|default('unknown', true)|e }}</span></div><div class="fact"><span class="fact-label">Start / finish</span><span class="fact-value">{{ start_time|e }} / {{ end_time|e }}</span></div><div class="fact"><span class="fact-label">Generated</span><span class="fact-value">{{ generated_at|e }}</span></div></div>
          <h3>Scanner command</h3><pre>{{ command_str|default('Not recorded', true)|e }}</pre>
        </section>
      </main>
    </div>
    <footer class="footer">Confidential security assessment &middot; {{ scan_id|e }} &middot; Generated {{ generated_at|e }}</footer>
  </div>
  {% if interactive %}<script>
    async function verifyReportSession(button) {
      var out = button.parentElement.querySelector('.session-action-result');
      button.disabled = true;
      out.textContent = 'Checking live session...';
      try {
        var url = '{{ app_prefix|e }}/api/exploit/session/' + encodeURIComponent(button.dataset.sessionId) + '/verify';
        var response = await fetch(url, {method: 'POST'});
        var data = await response.json();
        out.textContent = data.verified ? (data.output || 'Identity confirmed') : (data.status || data.error || 'Session unavailable');
      } catch (error) { out.textContent = 'Session check failed: ' + error.message; }
      finally { button.disabled = false; }
    }
    async function reopenReportSession(button) {
      if (!window.confirm('Re-run the previously successful exploit against this report target? Dawn will check scope first.')) return;
      var out = button.parentElement.querySelector('.session-action-result');
      button.disabled = true;
      out.textContent = 'Checking authorization and re-establishing the recorded session...';
      try {
        var url = '{{ app_prefix|e }}/api/report/' + encodeURIComponent(button.dataset.scanId) + '/reopen-session';
        var response = await fetch(url, {
          method: 'POST', headers: {'Content-Type': 'application/json'},
          body: JSON.stringify({confirm: true, attempt_index: Number(button.dataset.attemptIndex)})
        });
        var data = await response.json();
        if (data.status === 'already_active') out.textContent = 'The recorded session is already active. Refresh this report to attach.';
        else if (data.status === 'success') {
          out.textContent = 'New session opened: ' + (data.sessions || []).join(', ') + '. Refreshing to show live controls.';
          setTimeout(function () { window.location.reload(); }, 1200);
        }
        else out.textContent = data.error || 'No new session was established.';
      } catch (error) { out.textContent = 'Session re-open failed: ' + error.message; }
      finally { button.disabled = false; }
    }
    async function runLocalEscalation(button) {
      if (!window.confirm('Run this local privilege-escalation module through the live session? It may change the target or interrupt service. Verify client approval, scope, and maintenance-window rules first.')) return;
      var out = button.parentElement.querySelector('.local-action-result');
      button.disabled = true;
      out.textContent = 'Revalidating scope, session, CVE reference, and module check...';
      try {
        var url = '{{ app_prefix|e }}/api/report/' + encodeURIComponent(button.dataset.scanId) + '/local-escalation';
        var response = await fetch(url, {
          method: 'POST', headers: {'Content-Type': 'application/json'},
          body: JSON.stringify({confirm: true, candidate_index: Number(button.dataset.candidateIndex)})
        });
        var data = await response.json();
        if (data.result && data.result.privilege_escalated) {
          out.textContent = 'Privilege escalation verified: ' + (data.result.evidence || data.result.output || 'root session obtained');
          setTimeout(function () { window.location.reload(); }, 1500);
        } else {
          out.textContent = data.error || (data.result && data.result.output) || 'No privilege escalation was verified.';
        }
      } catch (error) { out.textContent = 'Local escalation failed: ' + error.message; }
      finally { button.disabled = false; }
    }
  </script>{% endif %}
</body>
</html>"""


def load_comms_transcript(scan_id: str, report: Dict[str, Any], data_dir: str,
                          limit: int = 400) -> Dict[str, Any]:
    """Resolve the swarm campaign behind a scan and read its chat transcript.

    Returns {"campaign_id", "messages", "truncated"}. The transcript is a
    presentation artefact, so it is capped and never allowed to fail the report.
    """
    campaign_id = str(report.get("campaign_id") or "").strip()
    if not campaign_id and str(scan_id).startswith("swarm-disc-"):
        campaign_id = str(scan_id)[len("swarm-disc-"):]
    if not campaign_id or not data_dir:
        return {"campaign_id": "", "messages": [], "truncated": False}

    try:
        from app.services.chat_board import ChatBoard
        board = ChatBoard(data_dir, campaign_id)
        if not board.exists():
            return {"campaign_id": campaign_id, "messages": [], "truncated": False}
        messages = board.all()
    except Exception:
        return {"campaign_id": campaign_id, "messages": [], "truncated": False}

    truncated = len(messages) > limit
    rows = []
    for msg in messages[-limit:]:
        stamp = msg.get("ts")
        try:
            when = datetime.fromtimestamp(float(stamp), timezone.utc).strftime("%H:%M:%S")
        except (TypeError, ValueError, OSError):
            when = "--:--:--"
        rows.append({
            "id": msg.get("id"),
            "time": when,
            "bot_id": str(msg.get("bot_id") or "unknown"),
            "kind": str(msg.get("kind") or "info"),
            "text": str(msg.get("text") or ""),
        })
    return {"campaign_id": campaign_id, "messages": rows, "truncated": truncated}


def build_report_context(scan_id: str, report: Dict[str, Any], live_sessions=None,
                         interactive: bool = False, session_liveness_checked: bool = False,
                         data_dir: str = "", comms_limit: int = 400) -> Dict[str, Any]:
    findings = [dict(f) for f in report.get("findings", []) if isinstance(f, dict) and "parse_error" not in f]
    ai = report.get("ai_analysis") or {}
    exploitation = report.get("exploit_analysis") or {}
    if not isinstance(ai, dict):
        ai = {"summary": str(ai)}
    if not isinstance(exploitation, dict):
        exploitation = {}
    results = report.get("exploit_results") or []
    sessions = report.get("exploit_sessions") or []
    proofs = [r for r in results if isinstance(r, dict) and r.get("status") == "proof_obtained"]

    def severity_for(finding):
        severity_order = {"unknown": 0, "low": 1, "medium": 2, "high": 3, "critical": 4}
        levels = [str(finding.get("severity", "unknown")).lower()]
        for cve in finding.get("live_cves", []) or []:
            if not isinstance(cve, dict):
                continue
            level = str(cve.get("severity", "unknown")).lower()
            try:
                score = float(cve.get("score"))
                level = "critical" if score >= 9 else "high" if score >= 7 else "medium" if score >= 4 else "low"
            except (TypeError, ValueError):
                pass
            levels.append(level)
        return max(levels, key=lambda level: severity_order.get(level, 0), default="unknown")

    for finding in findings:
        finding["severity"] = severity_for(finding)

    if isinstance(report.get("command"), list):
        command_str = " ".join(str(part) for part in report["command"])
    else:
        command_str = str(report.get("command") or "")

    severity_order = {"unknown": 0, "low": 1, "medium": 2, "high": 3, "critical": 4}
    risks = []
    for finding in findings:
        risks.append(str(finding.get("severity", "unknown")).lower())
        for cve in finding.get("live_cves", []) or []:
            score = cve.get("score") if isinstance(cve, dict) else None
            try:
                score = float(score)
            except (TypeError, ValueError):
                continue
            risks.append("critical" if score >= 9 else "high" if score >= 7 else "medium" if score >= 4 else "low")
    if any(result.get("status") in ("success", "proof_obtained") for result in results if isinstance(result, dict)):
        risks.append("critical")
    risks.append(str(exploitation.get("risk_level") or ai.get("risk_level") or "unknown").lower())
    risk_level = max(risks, key=lambda risk: severity_order.get(risk, 0), default="unknown")

    start = report.get("started_at") or 0
    finish = report.get("finished_at") or 0

    def format_time(value):
        try:
            if isinstance(value, str):
                value = float(value)
            return datetime.fromtimestamp(float(value), timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
        except (TypeError, ValueError, OSError, OverflowError):
            return "Not recorded"

    try:
        seconds = max(0, int(float(finish) - float(start))) if start and finish else None
    except (TypeError, ValueError):
        seconds = None
    duration = f"{seconds // 60}m {seconds % 60}s" if seconds is not None else "Not recorded"

    cve_count = sum(len(f.get("live_cves", []) or []) for f in findings)
    session_ids = {
        str(s.get("session_id") or s.get("id"))
        for s in sessions if isinstance(s, dict) and (s.get("session_id") or s.get("id")) is not None
    }
    for result in results:
        if not isinstance(result, dict):
            continue
        for sid in result.get("session_ids", []) or ([result.get("session_id")] if result.get("session_id") else []):
            if sid is not None:
                session_ids.add(str(sid))

    live_session_ids = {
        str(session.get("id") or session.get("session_id"))
        for session in (live_sessions or [])
        if isinstance(session, dict) and (session.get("id") or session.get("session_id")) is not None
    }
    attempt_by_session = {}
    for index, attempt in enumerate(results):
        if not isinstance(attempt, dict) or attempt.get("status") != "success":
            continue
        ids = attempt.get("session_ids", []) or ([attempt.get("session_id")] if attempt.get("session_id") else [])
        for sid in ids:
            if sid is not None:
                attempt_by_session.setdefault(str(sid), index)
    session_rows = []
    stored_sessions = list(sessions)
    if not stored_sessions:
        for attempt in results:
            if isinstance(attempt, dict):
                ids = attempt.get("session_ids", []) or ([attempt.get("session_id")] if attempt.get("session_id") else [])
                for sid in ids:
                    if sid is not None:
                        stored_sessions.append({
                            "session_id": sid,
                            "session_type": attempt.get("session_type", "shell"),
                            "module": attempt.get("module", ""),
                            "port": attempt.get("port", ""),
                            "host": attempt.get("target", report.get("target", "")),
                        })
    seen_session_rows = set()
    seen_reopen_attempts = set()
    for session in stored_sessions:
        if not isinstance(session, dict):
            continue
        sid = session.get("session_id") or session.get("id")
        if sid is None or str(sid) in seen_session_rows:
            continue
        sid = str(sid)
        seen_session_rows.add(sid)
        reopen_attempt = attempt_by_session.get(sid)
        if reopen_attempt in seen_reopen_attempts:
            reopen_attempt = None
        elif reopen_attempt is not None:
            seen_reopen_attempts.add(reopen_attempt)
        session_rows.append({
            "session_id": sid,
            "host": session.get("host") or session.get("target_host") or report.get("target", ""),
            "port": session.get("port", ""),
            "module": session.get("module") or session.get("via_exploit") or "",
            "session_type": session.get("session_type") or session.get("type") or "shell",
            "active": sid in live_session_ids,
            "identity_verified": bool(session.get("identity_verified")),
            "identity_evidence": session.get("identity_evidence", ""),
            "post_exploit_facts": session.get("post_exploit_facts", {}),
            "reopen_attempt": reopen_attempt,
        })

    recommendation_values = ai.get("recommendations") or exploitation.get("recommendations") or []
    if isinstance(recommendation_values, str):
        recommendation_values = [recommendation_values]

    risk_class = risk_level if risk_level in severity_order and risk_level != "unknown" else "low"
    if proofs and not sessions:
        proof_cves = sorted({cve for proof in proofs for cve in proof.get("cve_ids", [])})
        cve_text = ", ".join(proof_cves) if proof_cves else "the reported vulnerability"
        summary = (
            f"A bounded native proof confirmed code execution associated with {cve_text}. "
            "The proof ran a read-only identity command and did not create a persistent session."
        )
    elif sessions:
        summary = ai.get("summary") or exploitation.get("summary") or (
            f"The assessment recorded {len(session_ids)} session(s) during execution."
        )
    else:
        summary = ai.get("summary") or exploitation.get("summary") or (
            "This report summarizes observed service findings and recorded exploitation outcomes."
        )

    report_view = dict(report)
    report_view["executive_summary"] = summary
    report_view["scope_guard_enabled"] = report.get("scope_guard_enabled")

    comms = load_comms_transcript(scan_id, report, data_dir or "", limit=comms_limit)

    return {
        "scan_id": str(scan_id),
        "comms_messages": comms["messages"],
        "comms_campaign_id": comms["campaign_id"],
        "comms_truncated": comms["truncated"],
        "report": report_view,
        "findings": findings,
        "open_ports": sum(1 for finding in findings if finding.get("state") == "open"),
        "unique_hosts": len({finding.get("host") for finding in findings if finding.get("host")}),
        "unique_services": len({finding.get("service") for finding in findings if finding.get("service")}),
        "cve_count": cve_count,
        "sessions_observed": len(session_ids),
        "proofs_observed": len(proofs),
        "report_sessions": session_rows,
        "live_session_ids": sorted(live_session_ids),
        "interactive": bool(interactive),
        "session_liveness_checked": bool(session_liveness_checked),
        "reopen_enabled": bool(
            interactive and session_liveness_checked and report.get("scope_guard_enabled")
            and report.get("mode") == "full_infiltration" and attempt_by_session
        ),
        "severity_counts": {
            severity: sum(1 for finding in findings if str(finding.get("severity", "")).lower() == severity)
            for severity in ("critical", "high", "medium")
        },
        "risk_level": risk_level.title() if risk_level != "unknown" else "Not assessed",
        "risk_class": risk_class,
        "executive_summary": summary,
        "recommendations": recommendation_values,
        "ai_analysis": summary,
        "exploit_results": json_dumps(results),
        "exploit_plan": json_dumps(report.get("exploit_plan")) if report.get("exploit_plan") else "",
        "exploit_analysis": json_dumps(exploitation) if exploitation else "",
        "cve_module_matches": report.get("cve_module_matches") or [],
        "exploit_chain": report.get("exploit_chain") or [],
        "local_escalation_candidates": report.get("local_escalation_candidates") or [],
        "post_exploit_assessment": report.get("post_exploit_assessment") or [],
        "ctf_flags": report.get("ctf_flags") or [],
        "start_time": format_time(start),
        "end_time": format_time(finish),
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC"),
        "duration": duration,
        "command_str": command_str,
        # The report opens under /api/py/dawn/ in the dashboard, so its own
        # links and its three action fetches must carry the mount prefix.
        "app_prefix": (request.script_root if has_request_context() else ""),
        "download_json_url": f"{(request.script_root if has_request_context() else '')}/api/report/download/{scan_id}",
        "download_html_url": f"{(request.script_root if has_request_context() else '')}/api/report/html/{scan_id}/download",
        "methodology": (
            f"{str(report.get('mode', 'unknown')).replace('_', ' ').title()}; "
            "Nmap service discovery; NVD/CISA KEV enrichment when available; "
            "exact CVE-reference matching; adaptive provider sequence."
        ),
    }


def json_dumps(value: Any) -> str:
    import json
    return json.dumps(value, indent=2, sort_keys=True, default=str)

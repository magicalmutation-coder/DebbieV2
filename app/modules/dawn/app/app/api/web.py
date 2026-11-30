from flask import Blueprint, current_app, jsonify, request, render_template_string, send_file, send_from_directory
from io import BytesIO
import json
import os
from pathlib import Path

from app.storage import PersistenceReader, PersistenceWriter
from app.services.audit_log import AuditLog
from app.services.metasploit_service import MetasploitService
from app.services.report_renderer import REPORT_HTML as PROFESSIONAL_REPORT_HTML, build_report_context
from app.api.scan import SecurityScanOrchestrator, ScanMode

web_bp = Blueprint("web", __name__)

INDEX_HTML = """
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Dawn - Swarm Penetration Platform</title>
    <link rel="icon" type="image/x-icon" href="{{ url_for('static', filename='favicon.ico') }}">
    <link rel="icon" type="image/png" href="{{ url_for('static', filename='favicon.png') }}">
    <link rel="apple-touch-icon" href="{{ url_for('static', filename='favicon.png') }}">
    <link rel="stylesheet" href="{{ url_for('static', filename='matrix.css') }}">
</head>
<body>
    <div class="container">
        <h1>Dawn</h1>
        <p class="subtitle">Autonomous Swarm Penetration Platform</p>

        <div class="hud">
            <div class="hud-item"><span class="hud-label">MODEL</span><span class="hud-value" id="hudModel">--</span></div>
            <div class="hud-item"><span class="hud-label">TOKENS</span><span class="hud-value" id="hudTokens">--</span></div>
            <div class="hud-item"><span class="hud-label">TARGET</span><span class="hud-value" id="hudTarget">--</span></div>
            <div class="hud-item"><span class="hud-label">SUCCESS</span><span class="hud-value ok" id="hudSuccess">0</span></div>
            <div class="hud-item"><span class="hud-label">FAILURES</span><span class="hud-value bad" id="hudFailures">0</span></div>
            <div class="hud-item"><span class="hud-label">KUDOS</span><span class="hud-value gold" id="hudKudos">0</span></div>
            <div class="hud-item"><span class="hud-label">NODES</span><span class="hud-value" id="hudNodes">0</span></div>
        </div>

        <div class="tabs">
            <div class="tab active" onclick="switchTab('swarm')">Command Deck</div>
            <div class="tab" onclick="switchTab('ctf')">CTF</div>
            <div class="tab" onclick="switchTab('operatives')">Operatives</div>
            <div class="tab" onclick="switchTab('comms')">Comms</div>
            <div class="tab" onclick="switchTab('kudos')">Kudos</div>
            <div class="tab" onclick="switchTab('sessions')">Sessions</div>
            <div class="tab" onclick="switchTab('chat')">Dawn</div>
            <div class="tab" onclick="switchTab('playbooks')">Playbooks</div>
            <div class="tab" onclick="switchTab('cve')">CVE Intel</div>
            <div class="tab" onclick="switchTab('reports')">Reports (<span id="reportCount">0</span>)</div>
            <div class="tab" onclick="switchTab('agents')">Agents</div>
            <div class="tab" onclick="switchTab('settings')">Settings</div>
        </div>

        <div id="swarmTab" class="tab-content active">
            <div class="card">
                <h2>Launch Swarm</h2>
                <p class="muted" style="margin-bottom:16px;">Targets are discovered, then a specialist bot is dispatched per service. Bots attack in parallel and coordinate through the shared comms board.</p>

                <label for="swarmTarget">Target</label>
                <input type="text" id="swarmTarget" placeholder="IP address, hostname, or CIDR (e.g. 192.168.123.3)">

                <label for="swarmMode">Discovery depth</label>
                <select id="swarmMode">
                    <option value="intrusive">Intrusive - port scan + service detection</option>
                    <option value="full_infiltration">Full Infiltration - deep scan + vuln scripts</option>
                    <option value="passive">Passive - host discovery only</option>
                </select>

                <label for="swarmScanId">Or reuse findings from a previous scan (optional)</label>
                <select id="swarmScanId">
                    <option value="">-- discover fresh --</option>
                </select>

                <label for="swarmMaxBots">Max bots (parallel attackers)</label>
                <input type="number" id="swarmMaxBots" min="1" max="12" value="4">

                <label for="swarmMaxAttempts">Max attempts per bot</label>
                <input type="number" id="swarmMaxAttempts" min="1" max="10" value="3">

                <label style="display:inline-block; width:auto; margin-right:20px;">
                    <input type="checkbox" id="swarmCommander" checked style="width:auto; margin-right:6px;"> Enable Dawn as commander
                </label>

                <div style="display:flex; gap:12px; margin-top:16px;">
                    <button class="btn" onclick="startSwarm()" id="swarmStartBtn">Launch Swarm</button>
                    <button class="btn btn-danger" onclick="stopSwarm()" id="swarmStopBtn" disabled>Stop Swarm</button>
                </div>
            </div>

            <div class="card post-exploit-card">
                <h2>Post-exploitation operations</h2>
                <p class="muted" style="margin-bottom:14px;">Choose a live source session. These actions are operator-triggered, re-check the scope guard, and are recorded in the assessment report. Follow-on targets are scanned directly from Dawn's network, not through a pivot tunnel.</p>
                <div class="post-exploit-grid">
                    <div>
                        <label for="postExploitSession">Source session</label>
                        <select id="postExploitSession"><option value="">No live session selected</option></select>
                    </div>
                    <div>
                        <label for="postExploitTarget">Explicitly authorized target</label>
                        <input type="text" id="postExploitTarget" placeholder="Host IP or hostname; nuclear mode accepts up to 10 hosts">
                    </div>
                </div>
                <label class="nuclear-toggle"><input type="checkbox" id="nuclearMode" style="width:auto;margin:0 7px 0 0;"> Nuclear CTF mode (operator-authorized, bounded, high impact)</label>
                <div class="post-exploit-actions">
                    <button class="btn btn-secondary" onclick="loadPostExploitPanel()">Refresh sessions / candidates</button>
                    <button class="btn btn-danger" id="lateralAssessBtn" onclick="startScopedFollowOnAssessment()">Run scoped follow-on assessment</button>
                </div>
                <p class="muted post-exploit-note">Normal mode accepts one host. Nuclear mode accepts up to 10 comma-separated hosts, caps remote module attempts at 8 per host and local escalation at 2 exact-CVE candidates per session. Every host is checked against current scope. Scanning is direct from Dawn's network, not pivoted through the source shell.</p>
                <div id="postExploitStatus" class="muted" aria-live="polite"></div>
                <h3>Local privilege-escalation candidates</h3>
                <p class="muted post-exploit-note">Candidates are evidence-led suggestions. Each execution requires a separate confirmation, current scope approval, a live session, and Metasploit's module check.</p>
                <div id="postExploitCandidates"><p class="empty">Refresh to load candidates linked to live sessions.</p></div>
            </div>

            <div class="card">
                <h2>Live Console <span class="muted" style="font-size:0.7em;font-weight:normal;">all scans, Nmap output &amp; swarm activity</span>
                    <span id="deckPhase" class="badge" style="margin-left:10px; display:none;"></span>
                </h2>
                <div id="deckConsole" class="term scroll" style="height:380px;">
                    <div class="term-line"><span class="term-prompt">dawn@localhost:~$</span>
                        <span class="term-dim">idle. give me a target and launch the swarm.</span></div>
                </div>
                <div style="display:flex; gap:10px; margin-top:10px; align-items:center;">
                    <span id="deckCounter" class="muted" style="font-size:0.8em;"></span>
                    <span style="flex:1;"></span>
                    <label style="display:inline-block; width:auto; margin:0;">
                        <input type="checkbox" id="deckAutoscroll" checked style="width:auto; margin-right:6px;"> autoscroll
                    </label>
                    <button class="btn btn-secondary btn-sm" onclick="clearDeckConsole()">Clear</button>
                </div>
            </div>
        </div>

        <div id="ctfTab" class="tab-content">
            <div class="card ctf-shell">
                <pre class="ctf-banner"> ██████╗   █████╗  ██╗    ██╗
██╔══██╗██╔══██╗██║    ██║
██║  ██║███████║██║ █╗ ██║
██║  ██║██╔══██║██║███╗██║
██████╔╝██║  ██║ ╚███╔███╔╝
╚═════╝ ╚═╝  ╚═╝  ╚══╝╚══╝ </pre>
                <div class="ctf-tagline">C T F &nbsp; P R O T O C O L &nbsp;//&nbsp; ESTABLISH A FOOTHOLD &nbsp;·&nbsp; BREACH &nbsp;·&nbsp; LOOT THE FLAGS &nbsp;·&nbsp; KEEP GOING</div>

                <div class="ctf-grid">
                    <div class="ctf-left">
                        <label for="ctfTarget">Target box &mdash; up to 10 explicit hosts, no CIDR</label>
                        <input type="text" id="ctfTarget" placeholder="172.19.0.3 &nbsp;or&nbsp; host1,host2,host3">
                        <div class="ctf-actions">
                            <button class="btn btn-danger ctf-launch" id="ctfLaunchBtn" onclick="startCtfRun()">&#187; ENGAGE &#171;</button>
                            <button class="btn btn-secondary" onclick="ctfHuntFlags()">Hunt flags</button>
                            <button class="btn btn-secondary" onclick="ctfOpenDossier()">Open dossier</button>
                        </div>
                        <div id="ctfStatus" class="muted" aria-live="polite"></div>
                        <div id="ctfTerminal" class="ctf-terminal term scroll">
                            <div class="term-line term-dim">// CTF terminal online. Enter a target list, then ENGAGE.</div>
                            <div class="term-line term-dim">// The orchestrator keeps trying: remote modules, learned playbooks, local LPE, then the flag hunt.</div>
                        </div>
                    </div>
                    <div class="ctf-right">
                        <div class="ctf-scoreboard">
                            <div class="ctf-stat"><span class="ctf-num" id="ctfScoreFlags">0</span><span class="ctf-label">FLAGS</span></div>
                            <div class="ctf-stat"><span class="ctf-num" id="ctfScoreShells">0</span><span class="ctf-label">SHELLS</span></div>
                            <div class="ctf-stat"><span class="ctf-num" id="ctfScoreRoot">0</span><span class="ctf-label">ROOT</span></div>
                            <div class="ctf-stat"><span class="ctf-num" id="ctfScoreCves">0</span><span class="ctf-label">CVES</span></div>
                        </div>
                        <div id="ctfGranted" class="ctf-granted" style="display:none;">ACCESS GRANTED</div>
                        <div id="ctfFlags" class="ctf-flags">
                            <p class="empty">No flags yet. The vault is still laughing at us.</p>
                        </div>
                    </div>
                </div>
                <p class="muted ctf-note">Authorized targets only. Every host is checked against the current scope guard before anything runs; the nuclear_authorized flag, per-host attempt caps, and audit records apply exactly as in nuclear mode. Scanning happens directly from Dawn's network.</p>
            </div>
        </div>

        <div id="operativesTab" class="tab-content">
            <div class="card">
                <h2>Bot Roster <span id="swarmCompromised" style="color:var(--matrix-green); font-weight:normal;"></span></h2>
                <p class="muted" style="margin-bottom:12px;">The specialists Dawn dispatched. Hover a bot in the rail for its personality and current target.</p>
                <div id="swarmBots"><p class="empty">No active swarm.</p></div>
            </div>
            <div class="card">
                <h2>Team Rail</h2>
                <div id="botRail" class="bot-rail">
                    <p class="empty">No bots deployed.</p>
                </div>
            </div>
        </div>

        <div id="commsTab" class="tab-content">
            <div class="card">
                <h2>Comms Board <span id="swarmMsgCount" class="muted" style="font-size:0.7em;font-weight:normal;"></span></h2>
                <p class="muted" style="margin-bottom:12px;">Live chatter between the swarm and Dawn. This view persists across sessions.</p>
                <div style="display:flex; gap:10px; margin-bottom:12px;">
                    <select id="commsCampaign" onchange="switchCampaign()" style="margin-bottom:0;"></select>
                    <button class="btn btn-secondary btn-sm" onclick="refreshComms()">Refresh</button>
                </div>
                <div id="chatBoard" class="term scroll" style="height:560px;">
                    <div class="term-line"><span class="term-dim">no messages yet.</span></div>
                </div>
            </div>
        </div>

        <div id="kudosTab" class="tab-content">
            <div class="card">
                <h2>Kudos Board</h2>
                <p class="muted" style="margin-bottom:12px;">Awards Dawn hands out for standout work during a campaign.</p>
                <div id="kudosBoard"><p class="empty">No kudos awarded yet.</p></div>
            </div>
        </div>

        <div id="sessionsTab" class="tab-content">
            <div class="card">
                <h2>Session Console <span class="muted" style="font-size:0.7em;font-weight:normal;">drive compromised hosts</span></h2>
                <p class="muted" style="margin-bottom:12px;">Active Metasploit sessions. Attach to one and run commands.</p>
                <div style="display:flex; gap:12px; margin-bottom:12px;">
                    <button class="btn btn-secondary" onclick="loadSessions()">Refresh Sessions</button>
                </div>
                <div id="sessionsList"><p class="empty">No active sessions.</p></div>
                <div id="sessionConsole" style="display:none; margin-top:12px;">
                    <div class="muted" style="margin-bottom:6px;">Target session: <strong id="sessionTarget"></strong></div>
                    <div id="sessionOutput" class="term scroll" style="height:300px; white-space:pre-wrap; margin-bottom:8px;"></div>
                    <div style="display:flex; gap:8px;">
                        <input type="text" id="sessionCmd" placeholder="id" style="flex:1; font-family:var(--matrix-mono);"
                               onkeydown="if(event.key==='Enter'){runSessionCmd();}">
                        <button class="btn" onclick="runSessionCmd()">Run</button>
                        <button class="btn btn-secondary" onclick="closeSession()">Close Session</button>
                    </div>
                </div>
            </div>
        </div>

        <div id="chatTab" class="tab-content">
            <div class="card">
                <h2>Dawn <span class="muted" style="font-size:0.7em;font-weight:normal;">Swarm Commander</span></h2>
                <p class="muted" style="margin-bottom:12px;">Talk to Dawn directly. She can answer questions and act on your behalf ("scan 192.168.123.3", "status", "playbooks", "check php2shell CVEs").</p>
                <div id="dawnChat" class="term scroll" style="height:440px; margin-bottom:12px;">
                    <div class="term-line"><span class="term-prompt">dawn@localhost:~$</span> <span class="term-caret"></span></div>
                </div>
                <div style="display:flex; gap:8px; align-items:flex-start;">
                    <span class="term-prompt" style="padding-top:12px;">dawn&gt;</span>
                    <textarea id="dawnInput" rows="3" placeholder="type a command..."
                              style="min-height:76px; margin-bottom:0; flex:1;"></textarea>
                </div>
                <div style="display:flex; gap:8px; margin-top:10px;">
                    <button class="btn" onclick="sendDawn()" id="dawnSendBtn">Send</button>
                    <button class="btn btn-secondary" onclick="resetDawn()">Reset</button>
                    <span class="muted" style="align-self:center; font-size:0.8em;">Enter sends &middot; Shift+Enter newline</span>
                </div>
                <div id="dawnStatus" class="muted" style="margin-top:10px;"></div>
            </div>
        </div>

        <div id="playbooksTab" class="tab-content">
            <div class="card">
                <h2>Learned Exploit Playbooks</h2>
                <p class="muted" style="margin-bottom:12px;">Techniques the swarm has learned. High-scoring playbooks are tried first on matching fingerprints before consulting the LLM.</p>
                <div id="playbookStats" class="muted" style="margin-bottom:12px;"></div>
                <div style="display:flex; gap:10px; align-items:center; margin-bottom:12px;">
                    <input type="text" id="pbSearch" placeholder="filter by module / service / product..."
                           style="margin-bottom:0;" oninput="pbPage=0; renderPlaybooks();">
                    <select id="pbFilter" onchange="pbPage=0; renderPlaybooks();" style="margin-bottom:0; width:auto;">
                        <option value="">all origins</option>
                        <option value="learned">learned only</option>
                        <option value="seed">seeds only</option>
                    </select>
                </div>
                <div id="playbooksContent"><p class="empty">Loading...</p></div>
            </div>
        </div>

        <div id="cveTab" class="tab-content">
            <div class="card">
                <h2>CVE Intelligence</h2>
                <p class="muted" style="margin-bottom:12px;">Search NVD + CISA KEV by product, version, port description or keyword. Exploited-in-the-wild CVEs are flagged.</p>
                <div style="display:flex; gap:10px;">
                    <input type="text" id="cveQuery" placeholder="e.g. Apache 2.4.49, OpenSSH 8.2, Samba"
                           style="margin-bottom:0;" onkeydown="if(event.key==='Enter'){searchCve();}">
                    <button class="btn" onclick="searchCve()" id="cveBtn">Search</button>
                </div>
                <div style="display:flex; gap:8px; margin:12px 0; flex-wrap:wrap;">
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('apache')">apache</button>
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('openssh')">openssh</button>
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('samba')">samba</button>
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('proftpd')">proftpd</button>
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('redis')">redis</button>
                    <button class="btn btn-secondary btn-sm" onclick="quickCve('log4j')">log4j</button>
                    <button class="btn btn-secondary btn-sm" onclick="recentCve()">recent (7d)</button>
                </div>
                <div id="cveStatus" class="muted" style="margin-bottom:12px;"></div>
                <div id="cveResults"><p class="empty">Search for a product to see its CVEs.</p></div>
            </div>
        </div>

        <div id="reportsTab" class="tab-content">
            <div class="card">
                <h2>Saved Reports</h2>
                <p class="muted" style="margin-bottom:12px;">Every scan and swarm discovery is archived here, with AI analysis, exploitation results and changes since the last run.</p>
                <div id="reportsContent">
                    <p class="empty">Loading...</p>
                </div>
            </div>
        </div>

        <div id="agentsTab" class="tab-content">
            <div class="card">
                <h2>Connect a Windows PC agent</h2>
                <p class="muted">The agent connects outbound to Dawn over HTTPS and accepts jobs only while registered. Sally scans from the Windows PC's network; no inbound port or router port-forward is required for the agent.</p>
                <p class="muted">For tailnet-only access, open <a href="https://your-host.tailnet.ts.net:8443/dawnui">Dawn over Tailscale HTTPS</a> (available only to your tailnet). Generate a pairing code, download Sally.ps1, then run the script directly in Windows PowerShell 5.1. It prompts for the code and defaults to this private HTTPS URL; the full command below is optional. Do not use the HTTP sidecar port (:5000) or a raw IP whose TLS certificate does not match.</p>
                <p class="muted">Sally is a foreground Windows PowerShell 5.1 script. It asks before downloading the official signed Nmap installer if Nmap is missing; review the installer and any Npcap/admin prompts. Sally installs no service or startup persistence. Use it only on networks and systems you own or are explicitly authorized to test.</p>

                <div style="display:flex; gap:12px; margin:16px 0; flex-wrap:wrap;">
                    <a class="btn btn-secondary" href="/api/agent/download/sally" download="Sally.ps1">Download Sally.ps1</a>
                    <button class="btn" onclick="generateAgentPairing()" id="agentPairBtn">Generate 5-minute pairing code</button>
                    <button class="btn btn-secondary" onclick="loadRemoteAgents()">Refresh agents</button>
                </div>
                <div id="agentPairingStatus" class="muted" aria-live="polite"></div>
                <div id="agentInstallPanel" style="display:none; margin-top:16px;">
                    <label for="agentPairingCode">One-time pairing code</label>
                    <input type="text" id="agentPairingCode" readonly>
                    <label for="agentInstallCommand">Optional full PowerShell command</label>
                    <textarea id="agentInstallCommand" rows="7" readonly style="width:100%;font-family:monospace;"></textarea>
                    <button class="btn btn-secondary" onclick="copyAgentInstallCommand()">Copy command</button>
                </div>
            </div>
            <div class="card">
                <h2>Run a scan through a PC agent</h2>
                <p class="muted">Discovery and Nmap run from the selected PC. Passive scans need no extra confirmation; intrusive/full-infiltration scans require an explicit confirmation. Dawn's Metasploit stage remains on the server network; this is not a network pivot.</p>
                <label for="agentScanAgent">Online PC agent</label>
                <select id="agentScanAgent"><option value="">Select an online agent</option></select>
                <label for="agentScanTarget">Target (IP, hostname, or CIDR)</label>
                <input type="text" id="agentScanTarget" placeholder="Enter an authorized target">
                <label for="agentScanMode">Assessment mode</label>
                <select id="agentScanMode">
                    <option value="passive">Passive — host discovery only</option>
                    <option value="intrusive">Intrusive — service detection</option>
                    <option value="full_infiltration">Full infiltration — deep scan and configured server-side checks</option>
                </select>
                <button class="btn btn-danger" id="agentScanBtn" onclick="startAgentScan()">Run agent scan</button>
                <div id="agentScanStatus" class="muted" aria-live="polite" style="margin-top:12px;"></div>
            </div>
            <div class="card">
                <h2>Recent agent activity</h2>
                <div id="agentActivityList"><p class="empty">Loading recent jobs...</p></div>
            </div>
            <div class="card">
                <h2>Registered agents</h2>
                <div id="remoteAgentsList"><p class="empty">Use Refresh agents to load registered devices.</p></div>
            </div>
        </div>

        <div id="settingsTab" class="tab-content">
            <div class="card">
                <h2>AI Provider Settings</h2>
                <p style="color: #666; margin-bottom: 20px;">Configure the AI service used for security analysis of scan results.</p>

                <label for="provider">AI Provider</label>
                <select id="provider" onchange="onProviderChange()">
                    <option value="lmstudio">LM Studio (Local)</option>
                    <option value="ollama">Ollama (Local)</option>
                    <option value="openai">OpenAI</option>
                    <option value="groq">Groq</option>
                    <option value="together">Together AI</option>
                    <option value="anthropic">Anthropic</option>
                    <option value="custom">Custom OpenAI-Compatible</option>
                </select>

                <div id="apiKeyGroup" style="display:none">
                    <label for="apiKey">API Key</label>
                    <input type="password" id="apiKey" placeholder="Enter API key">
                </div>

                <div id="baseUrlGroup">
                    <label for="baseUrl">Base URL</label>
                    <input type="text" id="baseUrl" placeholder="http://localhost:1234/v1">
                </div>

                <div id="customUrlGroup" style="display:none">
                    <label for="customUrl">Custom Base URL</label>
                    <input type="text" id="customUrl" placeholder="https://your-api.com/v1">
                </div>

                <div style="display: flex; gap: 12px; margin-bottom: 20px;">
                    <button class="btn btn-secondary" onclick="detectModels()" id="detectBtn">Detect Models</button>
                    <button class="btn" onclick="saveSettings()">Save Settings</button>
                </div>

                <div id="detectStatus" style="display:none"></div>

                <label for="model">Model</label>
                <select id="model">
                    <option value="">-- Select or detect models first --</option>
                </select>
                <div id="modelHint" class="muted" style="margin-top:-8px; margin-bottom:16px; font-size:0.8em;"></div>

                <div id="settingsStatus" style="margin-top: 16px;"></div>
            </div>

            <div class="card">
                <h2>Scan &amp; Timeout Settings</h2>
                <p style="color:#666; margin-bottom:20px;">Control how long each phase may run and whether the agent exploits automatically.</p>

                <label for="nmapTimeout">Discovery timeout (seconds)</label>
                <input type="number" id="nmapTimeout" min="30" max="7200" placeholder="900">

                <label for="deepScanTimeout">Deep scan timeout (seconds)</label>
                <input type="number" id="deepScanTimeout" min="30" max="7200" placeholder="600">

                <label for="llmTimeout">LLM timeout (seconds)</label>
                <input type="number" id="llmTimeout" min="10" max="1200" placeholder="180">

                <label for="exploitSessionTimeout">Exploit session wait (seconds)</label>
                <input type="number" id="exploitSessionTimeout" min="5" max="600" placeholder="30">

                <label for="maxExploitIterations">Max LLM adaptation rounds</label>
                <input type="number" id="maxExploitIterations" min="0" max="10" placeholder="3">

                <label for="maxPlaybookAttempts">Max playbook attempts per service</label>
                <input type="number" id="maxPlaybookAttempts" min="0" max="10" placeholder="2">

                <div style="margin:16px 0;">
                    <label style="display:inline-block; width:auto; margin-right:20px;">
                        <input type="checkbox" id="deepScanEnabled" style="width:auto; margin-right:6px;"> Enable deep scan
                    </label>
                    <label style="display:inline-block; width:auto; margin-right:20px;">
                        <input type="checkbox" id="autoExploit" style="width:auto; margin-right:6px;"> Auto-exploit (adapt and retry; needs exploitation enabled)
                    </label>
                    <label style="display:inline-block; width:auto; margin-right:20px;">
                        <input type="checkbox" id="useRag" style="width:auto; margin-right:6px;"> Use walkthrough references
                    </label>
                    <label style="display:inline-block; width:auto;">
                        <input type="checkbox" id="dryRun" style="width:auto; margin-right:6px;"> Dry run (scan only, no exploit)
                    </label>
                    <label style="display:inline-block; width:auto;">
                        <input type="checkbox" id="postExploit" style="width:auto; margin-right:6px;"> Post-exploitation checks
                    </label>
                </div>

                <label for="lhost">Callback address (LHOST) — blank = auto-detect</label>
                <input type="text" id="lhost" placeholder="e.g. 192.168.123.10 (your Docker host LAN IP)">
                <div id="lhostAutoHint" class="muted" style="font-size:0.85em;">Detecting callback address...</div>

                <label for="lportStart">Reverse shell port range start</label>
                <input type="number" id="lportStart" min="1024" max="65000" placeholder="4444">

                <label for="lportSize">Reverse shell port range size</label>
                <input type="number" id="lportSize" min="10" max="5000" placeholder="200">

                <label for="notifyWebhook">Notification webhook URL (optional)</label>
                <input type="text" id="notifyWebhook" placeholder="https://discord.com/api/webhooks/...">

                <div style="margin:16px 0; padding:12px; border:1px solid #2a2a2a; border-radius:6px;">
                    <label style="display:inline-block; width:auto; margin-right:20px;">
                        <input type="checkbox" id="useWebCve" style="width:auto; margin-right:6px;"> Live CVE intelligence
                    </label>
                    <div style="color:#666; font-size:0.85em; margin-bottom:10px;">Queries NVD + CISA KEV for the discovered product/version and feeds results to the planner.</div>
                    <label for="nvdApiKey">NVD API key (optional — raises rate limit)</label>
                    <input type="text" id="nvdApiKey" placeholder="leave blank to use the shared rate limit">
                    <label for="cveCacheHours">CVE cache hours</label>
                    <input type="number" id="cveCacheHours" min="1" max="720" placeholder="24">
                </div>

                <div style="margin:16px 0; padding:12px; border:1px solid #2a2a2a; border-radius:6px;">
                    <h3 style="margin-top:0;">Scope policy</h3>
                    <div style="color:#666; font-size:0.85em; margin-bottom:10px;">Always on. Every scan and every exploit is checked before it runs. Deny always wins; Unrestricted removes the allow boundary but never the deny list. A run cannot change these and cannot enable exploitation.</div>
                    <label for="scopeAllow">Allow list (comma-separated CIDRs or hostnames)</label>
                    <input type="text" id="scopeAllow" placeholder="192.168.123.0/24, 100.64.0.0/10">
                    <label for="scopeDeny">Deny list (always wins)</label>
                    <input type="text" id="scopeDeny" placeholder="169.254.169.254/32, 8.8.8.8/32">
                    <div style="margin:14px 0;">
                        <label style="display:inline-block; width:auto; margin-right:20px;">
                            <input type="checkbox" id="scopeUnrestricted" style="width:auto; margin-right:6px;"> Unrestricted (no allow boundary)
                        </label>
                        <label style="display:inline-block; width:auto;">
                            <input type="checkbox" id="exploitEnabled" style="width:auto; margin-right:6px;"> Enable exploitation (Metasploit)
                        </label>
                    </div>
                    <div id="policyStatus" class="muted" style="font-size:0.85em;">Loading the effective policy...</div>
                </div>

                <div style="display:flex; gap:12px;">
                    <button class="btn" onclick="saveScanSettings()">Save Scan Settings</button>
                </div>
                <div id="scanSettingsStatus" style="margin-top:16px;"></div>
            </div>

            <div class="card">
                <h2>Walkthrough Reference Corpus</h2>
                <p style="color:#666; margin-bottom:16px;">Prior CTF walkthroughs used as (a) reference hints for the LLM planner and (b) seed playbooks.</p>
                <div id="ragStatus" style="color:#aaa; margin-bottom:16px;">Loading...</div>
                <div style="display:flex; gap:12px;">
                    <button class="btn btn-secondary" onclick="reloadRag()">Reload Corpus</button>
                    <button class="btn" onclick="importPlaybooks()">Import Walkthroughs &rarr; Playbooks</button>
                </div>
                <div id="importStatus" style="margin-top:16px;"></div>
            </div>

            <div class="card">
                <h2>Exploit-DB Corpus</h2>
                <p style="color:#666; margin-bottom:16px;">Exploit-DB metadata cross-referenced with Metasploit. Each module's EDB-ID/CVE references are matched to Exploit-DB records to build validated seed playbooks.</p>
                <div id="edbStatus" style="color:#aaa; margin-bottom:16px;">Loading...</div>
                <div style="display:flex; gap:12px;">
                    <button class="btn btn-secondary" onclick="analyzeExploitDB()">Analyze</button>
                    <button class="btn" onclick="importExploitDB()">Import Exploit-DB &rarr; Playbooks</button>
                </div>
                <div id="edbImportStatus" style="margin-top:16px;"></div>
            </div>
        </div>
    </div>

    <div id="confirmDialog" style="display:none"></div>

    <script>
    // poweragent mounts this app at /api/py/dawn/, but Dawn's own page was
    // written for a site root: fetch('/api/...'), window.open('/api/...') and
    // anchors in generated HTML all assume it. One shim keeps the app unchanged
    // and still puts every call back under the mount, so the session cookie and
    // the Tailscale certificate keep applying. It is a no-op when served bare.
    (function () {
        var parts = window.location.pathname.split('/');
        var base = (parts[1] === 'api' && parts[2] === 'py' && parts[3]) ? '/api/py/' + parts[3] : '';
        if (!base) { window.PA_APP_BASE = ''; return; }
        window.PA_APP_BASE = base;
        function under(p) {
            return typeof p === 'string' && p.charAt(0) === '/' &&
                   p.indexOf(base + '/') !== 0 && p.indexOf('//') !== 0;
        }
        var rawFetch = window.fetch;
        window.fetch = function (input, init) {
            if (under(input)) { input = base + input; }
            return rawFetch.call(this, input, init);
        };
        var rawOpen = window.open;
        window.open = function (url) {
            var args = Array.prototype.slice.call(arguments);
            if (under(url)) { args[0] = base + url; }
            return rawOpen.apply(window, args);
        };
        document.addEventListener('click', function (e) {
            var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
            if (!a) { return; }
            var href = a.getAttribute('href') || '';
            if (!under(href)) { return; }
            e.preventDefault();
            if ((a.getAttribute('target') || '') === '_blank') { window.open(href); }
            else { window.location.href = base + href; }
        }, true);
    })();
    </script>
    <script src="{{ url_for('static', filename='app.js') }}"></script>
</body>
</html>
"""

REPORT_HTML = """
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Dawn Report - {{ scan_id }}</title>
    <link rel="icon" type="image/x-icon" href="/static/favicon.ico">
    <link rel="icon" type="image/png" href="/static/favicon.png">
    <link rel="stylesheet" href="/static/matrix.css">
</head>
<body>
    <div class="container">
        <a class="back" href="/">&larr; Back to Scanner</a>
        <h1>Scan Report</h1>

        <div class="actions-bar">
            <a href="/api/report/download/{{ scan_id }}" class="btn btn-download">Download JSON</a>
            <button class="btn btn-delete" onclick="if(confirm('Delete this report?')) fetch('/api/report/delete/{{ scan_id }}',{method:'DELETE'}).then(()=>window.location='/')">Delete Report</button>
        </div>

        <div class="card">
            <div class="meta">
                <div class="meta-item">
                    <div class="meta-label">Scan ID</div>
                    <div class="meta-value">{{ scan_id }}</div>
                </div>
                <div class="meta-item">
                    <div class="meta-label">Target</div>
                    <div class="meta-value">{{ report.get('target', 'N/A') }}</div>
                </div>
                <div class="meta-item">
                    <div class="meta-label">Mode</div>
                    <div class="meta-value">{{ report.get('mode', 'N/A') }}</div>
                </div>
                <div class="meta-item">
                    <div class="meta-label">Status</div>
                    <div class="meta-value">{{ report.get('status', 'N/A') }}</div>
                </div>
                <div class="meta-item">
                    <div class="meta-label">Started</div>
                    <div class="meta-value">{{ start_time }}</div>
                </div>
                <div class="meta-item">
                    <div class="meta-label">Finished</div>
                    <div class="meta-value">{{ end_time }}</div>
                </div>
            </div>
        </div>

        <div class="card">
            <h2>Command Executed</h2>
            <div class="command-box">{{ command_str }}</div>
        </div>

        <div class="card">
            <h2>Summary</h2>
            <div class="summary-grid">
                <div class="summary-box">
                    <div class="summary-num">{{ findings|length }}</div>
                    <div class="summary-label">Total Findings</div>
                </div>
                <div class="summary-box">
                    <div class="summary-num">{{ open_ports }}</div>
                    <div class="summary-label">Open Ports</div>
                </div>
                <div class="summary-box">
                    <div class="summary-num">{{ unique_hosts }}</div>
                    <div class="summary-label">Hosts Found</div>
                </div>
                <div class="summary-box">
                    <div class="summary-num">{{ unique_services }}</div>
                    <div class="summary-label">Services</div>
                </div>
            </div>
        </div>

        {% if ai_analysis and ai_analysis.get('summary') %}
        <div class="card ai-card">
            <h2>AI Security Analysis</h2>
            <div class="ai-summary">
                <strong>Risk Level:</strong> <span class="risk-{{ ai_analysis.get('risk_level', 'unknown') }}">{{ ai_analysis.get('risk_level', 'unknown')|upper }}</span>
                <br><br>
                {{ ai_analysis.get('summary', 'No summary available.') }}
            </div>

            {% if ai_analysis.get('vulnerabilities') %}
            <div class="ai-section">
                <h3>Vulnerabilities Identified</h3>
                {% for vuln in ai_analysis.vulnerabilities %}
                <div class="vuln-item severity-{{ vuln.get('severity', 'medium') }}">
                    <strong>Port {{ vuln.get('port', '?') }} ({{ vuln.get('service', 'unknown') }})</strong>
                    <span style="color: #666;"> - {{ vuln.get('severity', 'unknown')|upper }}</span>
                    <p style="margin-top: 8px; color: #aaa;">{{ vuln.get('description', '') }}</p>
                    <p style="margin-top: 4px; color: #ffaa00; font-size: 0.9em;"><strong>Impact:</strong> {{ vuln.get('impact', '') }}</p>
                </div>
                {% endfor %}
            </div>
            {% endif %}

            {% if ai_analysis.get('recommendations') %}
            <div class="ai-section">
                <h3>Recommendations</h3>
                {% for rec in ai_analysis.recommendations %}
                <div class="rec-item">{{ rec }}</div>
                {% endfor %}
            </div>
            {% endif %}

            {% if ai_analysis.get('details') %}
            <div class="ai-section">
                <h3>Detailed Analysis</h3>
                {% for detail in ai_analysis.details %}
                <div class="detail-item">
                    <strong>{{ detail.get('finding', '') }}</strong>
                    <p style="margin-top: 4px; color: #aaa;">{{ detail.get('analysis', '') }}</p>
                </div>
                {% endfor %}
            </div>
            {% endif %}

            {% if ai_analysis.get('raw_ai') %}
            <div class="ai-section">
                <h3>Raw AI Output</h3>
                <div class="command-box" style="color: #aaa; white-space: pre-wrap;">{{ ai_analysis.raw_ai }}</div>
            </div>
            {% endif %}
        </div>
        {% endif %}

        {% if exploit_results is defined and exploit_results %}
        <div class="card ai-card">
            <h2>Exploitation Results</h2>
            <div class="summary-grid">
                <div class="summary-box">
                    <div class="summary-num">{{ exploit_results|length }}</div>
                    <div class="summary-label">Exploits Tried</div>
                </div>
                <div class="summary-box">
                    <div class="summary-num">{{ exploit_results|selectattr('status', 'equalto', 'success')|list|length }}</div>
                    <div class="summary-label">Sessions Opened</div>
                </div>
            </div>
            {% for result in exploit_results %}
            <div class="vuln-item severity-{{ 'critical' if result.status == 'success' else ('high' if result.status == 'error' else 'medium') }}">
                <strong>{{ result.module }}</strong>
                <span style="color: {% if result.status == 'success' %}#44ff44{% elif result.status == 'error' %}#ff4444{% else %}#ffaa00{% endif %};"> [{{ result.status|upper }}]</span>
                <p style="margin-top: 4px; color: #aaa;">Target: {{ result.target }}:{{ result.port }} | Payload: {{ result.payload|default('none') }}</p>
                {% if result.output %}
                <p style="margin-top: 4px; color: #888; font-size: 0.9em;">{{ result.output }}</p>
                {% endif %}
                {% if result.session_id %}
                <p style="margin-top: 4px; color: #44ff44; font-weight: bold;">Session {{ result.session_id }} ({{ result.session_type }}) - Use /api/exploit/session/{{ result.session_id }}/exec to interact</p>
                {% endif %}
            </div>
            {% endfor %}
        </div>
        {% endif %}

        {% if exploit_plan is defined and exploit_plan and exploit_plan.get('strategy') %}
        <div class="card ai-card">
            <h2>LLM Exploitation Strategy</h2>
            <div class="ai-summary">{{ exploit_plan.get('strategy') }}</div>
            {% if exploit_plan.get('plan') %}
            <div class="ai-section">
                <h3>Planned Actions</h3>
                {% for step in exploit_plan.plan %}
                <div class="vuln-item severity-medium">
                    <strong>{{ step.module }}</strong>
                    <span style="color:#666;"> - port {{ step.target_port }}</span>
                    {% if step.reasoning %}<p style="margin-top:4px;color:#aaa;">{{ step.reasoning }}</p>{% endif %}
                </div>
                {% endfor %}
            </div>
            {% endif %}
        </div>
        {% endif %}

        {% if exploit_analysis is defined and exploit_analysis %}
        <div class="card ai-card">
            <h2>Exploitation Analysis</h2>
            <div class="ai-summary">
                <strong>Risk Level:</strong> <span class="risk-{{ exploit_analysis.get('risk_level', 'unknown') }}">{{ exploit_analysis.get('risk_level', 'unknown')|upper }}</span>
                <br><br>
                {{ exploit_analysis.get('summary', '') }}
            </div>
            {% if exploit_analysis.get('compromised') %}
            <div class="ai-section">
                <h3>Compromised Services</h3>
                {% for c in exploit_analysis.compromised %}
                <div class="vuln-item severity-critical">
                    <strong>Port {{ c.get('port') }} ({{ c.get('service', '?') }})</strong>
                    <span style="color:#666;"> via {{ c.get('module_used', c.get('module', '?')) }}</span>
                    <p style="margin-top:4px;color:#aaa;">{{ c.get('details', '') }}</p>
                </div>
                {% endfor %}
            </div>
            {% endif %}
            {% if exploit_analysis.get('recommendations') %}
            <div class="ai-section">
                <h3>Recommendations</h3>
                {% for rec in exploit_analysis.recommendations %}
                <div class="rec-item">{{ rec }}</div>
                {% endfor %}
            </div>
            {% endif %}
        </div>
        {% endif %}

        {% if diff and diff.has_changes %}
        <div class="card">
            <h2>Changes Since Last Scan{% if baseline_date %} <span style="color:#666;font-size:0.7em;font-weight:normal;">(baseline {{ baseline_date }})</span>{% endif %}</h2>
            {% if diff.added %}
            <div class="ai-section">
                <h3>New Ports</h3>
                {% for p in diff.added %}
                <div class="vuln-item severity-high">Port {{ p.port }} — {{ p.service }} {{ p.product }} {{ p.version }}</div>
                {% endfor %}
            </div>
            {% endif %}
            {% if diff.removed %}
            <div class="ai-section">
                <h3>Closed / Removed Ports</h3>
                {% for p in diff.removed %}
                <div class="vuln-item severity-low">Port {{ p.port }} — {{ p.service }} (was open)</div>
                {% endfor %}
            </div>
            {% endif %}
            {% if diff.changed %}
            <div class="ai-section">
                <h3>Changed Services</h3>
                {% for c in diff.changed %}
                <div class="vuln-item severity-medium">
                    Port {{ c.port }}: {{ c.before.product }} {{ c.before.version }}
                    &rarr; <strong>{{ c.after.product }} {{ c.after.version }}</strong>
                </div>
                {% endfor %}
            </div>
            {% endif %}
        </div>
        {% endif %}

        <div class="card">
            <h2>Findings</h2>
            {% if findings %}
            <table>
                <thead>
                    <tr>
                        <th>Host</th>
                        <th>State</th>
                        <th>Port</th>
                        <th>Protocol</th>
                        <th>Service</th>
                        <th>Product</th>
                        <th>Version</th>
                    </tr>
                </thead>
                <tbody>
                    {% for f in findings %}
                    <tr>
                        <td>{{ f.get('host', '-') }}</td>
                        <td class="state-{{ f.get('state', '') }}">{{ f.get('host_state', '-') }}</td>
                        <td>{{ f.get('port', '-') }}</td>
                        <td>{{ f.get('protocol', '-') }}</td>
                        <td>{{ f.get('service', '-') }}</td>
                        <td>{{ f.get('product', '-') }}</td>
                        <td>{{ f.get('version', '-') }}</td>
                    </tr>
                    {% endfor %}
                </tbody>
            </table>
            {% else %}
            <div class="no-findings">No port/service findings (host discovery only or no open ports found)</div>
            {% endif %}
        </div>

        {% if stderr %}
        <div class="card">
            <h2>Warnings / Errors</h2>
            <div class="command-box" style="color:#ffaa00">{{ stderr }}</div>
        </div>
        {% endif %}
    </div>
</body>
</html>
"""


@web_bp.route("/", methods=["GET"])
def index():
    return render_template_string(INDEX_HTML)


@web_bp.route("/favicon.ico", methods=["GET"])
def favicon():
    """Serve the Dawn icon at the conventional root path too."""
    return send_from_directory(
        current_app.static_folder, "favicon.ico", mimetype="image/x-icon"
    )


@web_bp.route("/api/health", methods=["GET"])
def health():
    """The probe poweragent uses before it calls the app up.  No auth, no work."""
    return jsonify({"ok": True, "app": "dawn"})


@web_bp.route("/api/report/html/<scan_id>", methods=["GET"])
def report_html(scan_id):
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)

    if report is None:
        return render_template_string("<h1 style='color:#ff4444;padding:40px'>Report not found</h1>"), 404

    live_sessions = []
    session_liveness_checked = False
    try:
        msf = MetasploitService()
        if msf.is_available():
            live_sessions = msf.get_sessions()
            session_liveness_checked = True
    except Exception:
        pass
    context = build_report_context(
        scan_id, report, live_sessions=live_sessions,
        interactive=True, session_liveness_checked=session_liveness_checked,
        data_dir=current_app.config["DATA_DIR"],
    )
    return render_template_string(PROFESSIONAL_REPORT_HTML, **context)


@web_bp.route("/api/report/html/<scan_id>/download", methods=["GET"])
def download_report_html(scan_id):
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)
    if report is None:
        return jsonify({"error": "Report not found"}), 404

    context = build_report_context(scan_id, report, data_dir=current_app.config["DATA_DIR"])
    rendered = render_template_string(PROFESSIONAL_REPORT_HTML, **context)
    return send_file(
        BytesIO(rendered.encode("utf-8")),
        mimetype="text/html",
        as_attachment=True,
        download_name=f"dawn-assessment-{scan_id}.html",
    )


@web_bp.route("/api/report/download/<scan_id>", methods=["GET"])
def download_report(scan_id):
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)

    if report is None:
        return jsonify({"error": "Report not found"}), 404

    data_dir = Path(current_app.config["DATA_DIR"])
    file_path = data_dir / f"{scan_id}.json"

    return send_file(
        str(file_path),
        mimetype="application/json",
        as_attachment=True,
        download_name=f"dawn-report-{scan_id}.json"
    )


@web_bp.route("/api/report/delete/<scan_id>", methods=["DELETE"])
def delete_report(scan_id):
    data_dir = Path(current_app.config["DATA_DIR"])
    file_path = data_dir / f"{scan_id}.json"

    if not file_path.exists():
        return jsonify({"error": "Report not found"}), 404

    try:
        file_path.unlink()
        return jsonify({"status": "deleted", "scan_id": scan_id}), 200
    except Exception as e:
        return jsonify({"error": str(e)}), 500


@web_bp.route("/api/reports/bulk-delete", methods=["POST"])
def bulk_delete_reports():
    """Delete many reports at once.

    Body: {"scan_ids": [...]} to delete specific reports, or a filter:
      {"mode": "passive"}          -- only this mode
      {"target": "192.168.123.3"}  -- only this target
      {"keep_latest": 5}           -- keep the N newest overall
      {"all": true}                -- everything (explicit opt-in)

    Filters combine. Without `scan_ids`, `all`, or `keep_latest`, nothing is
    deleted, so a malformed request can never wipe the archive.
    """
    data = request.get_json(silent=True) or {}
    data_dir = Path(current_app.config["DATA_DIR"])
    reader = PersistenceReader(data_dir)

    scan_ids = data.get("scan_ids")
    if isinstance(scan_ids, list) and scan_ids:
        targets = [str(s) for s in scan_ids]
    else:
        # Build from the archive, newest first
        reports = []
        for sid in reader.list_reports():
            rep = reader.read(sid) or {}
            reports.append({
                "scan_id": sid,
                "target": rep.get("target", ""),
                "mode": rep.get("mode", ""),
                "started_at": rep.get("started_at", 0),
            })
        reports.sort(key=lambda r: r.get("started_at", 0), reverse=True)

        if data.get("all"):
            picked = reports
        else:
            picked = reports
            if data.get("target"):
                picked = [r for r in picked if r["target"] == data["target"]]
            if data.get("mode"):
                picked = [r for r in picked if r["mode"] == data["mode"]]
            keep_latest = int(data.get("keep_latest", 0) or 0)
            if keep_latest > 0:
                # Applies to the filtered set: keep the newest N of those
                picked = picked[keep_latest:]
            elif not data.get("target") and not data.get("mode"):
                return jsonify({"error": "Refusing to delete everything: pass scan_ids, "
                                         "all=true, or a filter"}), 400
        targets = [r["scan_id"] for r in picked]

    deleted, missing = [], []
    for sid in targets:
        path = data_dir / f"{sid}.json"
        if not path.exists():
            missing.append(sid)
            continue
        try:
            path.unlink()
            deleted.append(sid)
        except Exception as e:
            missing.append(sid)

    AuditLog(data_dir).record("operator", "reports_bulk_delete",
                              count=len(deleted), filters={k: v for k, v in data.items()
                                                           if k != "scan_ids"})
    return jsonify({"deleted": deleted, "count": len(deleted), "missing": missing,
                    "remaining": len(reader.list_reports())})

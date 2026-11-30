let currentReports = [];

var TAB_INDEX = { swarm: 0, ctf: 1, operatives: 2, comms: 3, kudos: 4, sessions: 5,
                  chat: 6, playbooks: 7, cve: 8, reports: 9, agents: 10, settings: 11 };
        var agentActivityTimer = null;
        var agentSwarmPending = new Set();
        var agentSwarmStarted = new Set();

        function switchTab(tab, resumeSessionId) {
            if (agentActivityTimer && tab !== 'agents') {
                clearInterval(agentActivityTimer);
                agentActivityTimer = null;
            }
            document.querySelectorAll('.tab').forEach(t => t.classList.remove('active'));
            document.querySelectorAll('.tab-content').forEach(t => t.classList.remove('active'));
            var idx = TAB_INDEX[tab];
            var tabs = document.querySelectorAll('.tab');
            if (idx != null && tabs[idx]) tabs[idx].classList.add('active');
            var panel = document.getElementById(tab + 'Tab');
            if (panel) panel.classList.add('active');

            if (tab === 'swarm') { populateSwarmScans(); }
            else if (tab === 'ctf') { initCtfTab(); }
            else if (tab === 'operatives') { if (currentCampaignId) pollSwarm(); }
            else if (tab === 'comms') { populateCommsCampaigns(); if (currentCampaignId) pollSwarm(); }
            else if (tab === 'kudos') { if (currentCampaignId) pollSwarm(); }
            else if (tab === 'sessions') { loadSessions(resumeSessionId); }
            else if (tab === 'chat') { loadDawnHistory(); }
            else if (tab === 'playbooks') { loadPlaybooks(); }
            else if (tab === 'cve') { loadCveStatus(); }
            else if (tab === 'reports') { loadReports(); }
            else if (tab === 'agents') {
                loadRemoteAgents();
                loadAgentActivity();
                if (!agentActivityTimer) agentActivityTimer = setInterval(loadAgentActivity, 3000);
            }
        }

        async function loadRemoteAgents() {
            var root = document.getElementById('remoteAgentsList');
            if (!root) return;
            root.textContent = 'Loading registered agents...';
            try {
                var response = await fetch('/api/agent/list');
                var data = await response.json();
                if (!response.ok) throw new Error(data.error || ('HTTP ' + response.status));
                var agents = data.agents || [];
                var select = document.getElementById('agentScanAgent');
                if (select) {
                    select.innerHTML = '<option value="">Select an online agent</option>';
                    agents.forEach(function(agent) {
                        var option = document.createElement('option');
                        option.value = agent.agent_id;
                        option.textContent = (agent.online ? 'ONLINE | ' : 'OFFLINE | ') +
                            (agent.name || agent.agent_id) + ' | ' + (agent.hostname || 'unknown host');
                        option.disabled = !agent.online;
                        select.appendChild(option);
                    });
                }
                if (!agents.length) {
                    root.textContent = 'No agents registered.';
                    return;
                }
                root.replaceChildren();
                agents.forEach(function(agent) {
                    var row = document.createElement('div');
                    row.className = 'term-line';
                    row.textContent = (agent.online ? 'ONLINE' : 'OFFLINE') + ' | ' +
                        (agent.name || agent.agent_id) + ' | ' + (agent.hostname || 'unknown host') +
                        ' | ' + (agent.os || 'unknown OS') + ' | last seen ' +
                        (agent.secs_since_seen == null ? 'unknown' : agent.secs_since_seen + 's ago');
                    root.appendChild(row);
                });
                loadAgentActivity();
            } catch (error) {
                root.textContent = 'Could not load agents: ' + (error.message || String(error));
            }
        }

        async function loadAgentActivity() {
            var root = document.getElementById('agentActivityList');
            if (!root) return;
            try {
                var response = await fetch('/api/agent/jobs');
                var data = await response.json();
                if (!response.ok) throw new Error(data.error || ('HTTP ' + response.status));
                var jobs = data.jobs || [];
                root.replaceChildren();
                if (!jobs.length) {
                    root.textContent = 'No recent agent jobs.';
                    return;
                }
                jobs.forEach(function(job) {
                    var row = document.createElement('div');
                    row.className = 'term-line';
                    var state = job.status === 'assigned' ? 'running on agent' : job.status;
                    row.textContent = (job.target || 'unknown target') + ' | ' + (job.mode || 'passive') +
                        ' | ' + state + ' | ' + (job.finding_count || 0) + ' finding(s)';
                    if (job.scan_status === 'running' && job.status === 'completed') {
                        row.textContent += ' | Dawn is processing results';
                    }
                    if (job.progress && job.progress.length) {
                        row.textContent += ' | ' + job.progress[job.progress.length - 1];
                    }
                    if (job.error) row.textContent += ' | ' + job.error;
                    root.appendChild(row);

                    if (job.scan_id && (job.scan_status === 'completed' || job.scan_status === 'failed')) {
                        var report = document.createElement('a');
                        report.href = '/api/report/html/' + encodeURIComponent(job.scan_id);
                        report.textContent = 'Open report';
                        report.style.marginLeft = '8px';
                        row.appendChild(report);
                    }
                    if (job.scan_status === 'completed' && job.open_finding_count > 0 &&
                        !agentSwarmPending.has(job.scan_id) && !agentSwarmStarted.has(job.scan_id)) {
                        var swarmButton = document.createElement('button');
                        swarmButton.className = 'btn btn-secondary btn-sm';
                        swarmButton.textContent = 'Send findings to swarm';
                        swarmButton.style.marginLeft = '8px';
                        swarmButton.addEventListener('click', function() {
                            startAgentScanSwarm(job.scan_id, job.target, swarmButton);
                        });
                        root.appendChild(swarmButton);
                    }
                });
            } catch (error) {
                root.textContent = 'Could not load agent activity: ' + (error.message || String(error));
            }
        }

        async function startAgentScanSwarm(scanId, target, button) {
            if (!window.confirm('Send the findings for ' + target + ' to Dawn and the swarm? This starts an active campaign and may attempt exploitation.')) return;
            agentSwarmPending.add(scanId);
            button.disabled = true;
            button.textContent = 'Starting swarm...';
            try {
                var response = await fetch('/api/swarm/start', {
                    method: 'POST',
                    headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({scan_id: scanId})
                });
                var data = await response.json();
                if (!response.ok || data.error) throw new Error(data.error || ('HTTP ' + response.status));
                agentSwarmStarted.add(scanId);
                agentSwarmPending.delete(scanId);
                currentCampaignId = data.campaign_id;
                currentCommsCampaign = data.campaign_id;
                lastMessageId = 0;
                switchTab('comms');
                if (swarmTimer) clearInterval(swarmTimer);
                swarmTimer = setInterval(pollSwarm, 2000);
            } catch (error) {
                agentSwarmPending.delete(scanId);
                button.disabled = false;
                button.textContent = 'Send findings to swarm';
                window.alert('Could not start the swarm: ' + (error.message || String(error)));
            }
        }

        async function startAgentScan() {
            var status = document.getElementById('agentScanStatus');
            var button = document.getElementById('agentScanBtn');
            var agentId = document.getElementById('agentScanAgent').value;
            var target = document.getElementById('agentScanTarget').value.trim();
            var mode = document.getElementById('agentScanMode').value;
            if (!agentId) { status.textContent = 'Select an online PC agent.'; return; }
            if (!target) { status.textContent = 'Enter an authorized target.'; return; }
            if (mode !== 'passive') {
                var warning = mode === 'full_infiltration'
                    ? 'Run a full-infiltration scan of ' + target + '? Deep scripts and configured Dawn server-side checks may run.'
                    : 'Run intrusive service detection against ' + target + '?';
                if (!window.confirm(warning)) return;
            }

            button.disabled = true;
            status.textContent = 'Submitting scan to the PC agent...';
            try {
                var response = await fetch('/api/scan', {
                    method: 'POST',
                    headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({
                        target: target,
                        mode: mode,
                        via_agent: agentId,
                        operator_confirmed_agent_scan: mode !== 'passive'
                    })
                });
                var data = await response.json();
                if (!response.ok) throw new Error(data.error || ('HTTP ' + response.status));
                var scanId = data.scan_id;
                status.textContent = 'Scan ' + scanId + ' accepted. Waiting for the agent...';
                var deadline = Date.now() + 30 * 60 * 1000;
                var finished = false;
                while (Date.now() < deadline) {
                    await new Promise(function(resolve){ setTimeout(resolve, 3000); });
                    var progressResponse = await fetch('/api/scan/progress/' + encodeURIComponent(scanId));
                    if (!progressResponse.ok) continue;
                    var progress = await progressResponse.json();
                    var lines = progress.progress || [];
                    status.textContent = 'Scan ' + (progress.status || 'running') + ': ' +
                        (lines[lines.length - 1] || 'Waiting for agent result...');
                    if (progress.status === 'completed' || progress.status === 'failed') {
                        finished = true;
                        var report = document.createElement('a');
                        report.href = '/api/report/html/' + encodeURIComponent(scanId);
                        report.textContent = 'Open report';
                        report.style.marginLeft = '8px';
                        status.appendChild(report);
                        break;
                    }
                }
                if (!finished) status.textContent = 'Timed out waiting for the agent. Scan id: ' + scanId;
                loadAgentActivity();
            } catch (error) {
                status.textContent = 'Agent scan failed: ' + (error.message || String(error));
            } finally {
                button.disabled = false;
                loadRemoteAgents();
            }
        }

        async function generateAgentPairing() {
            var status = document.getElementById('agentPairingStatus');
            var panel = document.getElementById('agentInstallPanel');
            var button = document.getElementById('agentPairBtn');
            if (window.location.protocol !== 'https:') {
                status.textContent = 'Open Dawn through its private HTTPS address before pairing Sally. The HTTP sidecar port (:5000) cannot be used by the remote agent.';
                return;
            }
            button.disabled = true;
            status.textContent = 'Generating a single-use pairing code...';
            try {
                var response = await fetch('/api/agent/pairing', {
                    method: 'POST', headers: {'Content-Type':'application/json'}, body: '{}'
                });
                var data = await response.json();
                if (!response.ok) throw new Error(data.error || ('HTTP ' + response.status));

                var code = data.pairing_code;
                var baseUrl = window.location.origin + '/dawnui';
                document.getElementById('agentPairingCode').value = code;
                document.getElementById('agentInstallCommand').value = [
                    '$env:DAWN_URL = "' + baseUrl + '"',
                    '$env:DAWN_PAIRING_CODE = "' + code + '"',
                    '$SallyScript = Join-Path $HOME "Downloads\\Sally.ps1"',
                    'Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force',
                    'Unblock-File -LiteralPath $SallyScript',
                    '& $SallyScript -Name "Sally" -DebugLog'
                ].join('\r\n');
                panel.style.display = 'block';
                status.textContent = 'Pairing code expires in ' + data.expires_in + ' seconds and can be used once. Easiest setup: download Sally.ps1 and run it directly in Windows PowerShell 5.1; it prompts for the code and pre-fills the usual HTTPS URL. The full command below is optional.';
            } catch (error) {
                status.textContent = 'Pairing failed: ' + (error.message || String(error));
            } finally {
                button.disabled = false;
            }
        }

        async function copyAgentInstallCommand() {
            var command = document.getElementById('agentInstallCommand');
            try {
                await navigator.clipboard.writeText(command.value);
                document.getElementById('agentPairingStatus').textContent = 'PowerShell command copied.';
            } catch (error) {
                command.focus();
                command.select();
                document.execCommand('copy');
                document.getElementById('agentPairingStatus').textContent = 'Select and copy the highlighted command if clipboard access is unavailable.';
            }
        }

        // Boot once the document is parsed so every element exists
        document.addEventListener('DOMContentLoaded', function() {
            var resumeSessionId = new URLSearchParams(window.location.search).get('session');
            try { switchTab(resumeSessionId ? 'sessions' : 'swarm', resumeSessionId); } catch(e) { console.error(e); }
            loadReports();
            loadSettings();
            populateSwarmScans();
            populateCommsCampaigns();
            loadPostExploitPanel();
            startHud();
            startScanActivityFeed();
            resumeLiveSwarmActivity();
        });

        function addProgress(msg, type) {
            const log = document.getElementById('progressLog');
            const line = document.createElement('div');
            line.className = 'progress-line ' + (type || '');
            line.textContent = '[' + new Date().toLocaleTimeString() + '] ' + msg;
            log.appendChild(line);
            document.getElementById('progressBox').scrollTop = document.getElementById('progressBox').scrollHeight;
        }

        function clearProgress() {
            document.getElementById('progressLog').innerHTML = '';
        }

        async function loadPostExploitPanel() {
            var sessionSelect = document.getElementById('postExploitSession');
            var candidatesEl = document.getElementById('postExploitCandidates');
            if (!sessionSelect || !candidatesEl) return;
            try {
                var responses = await Promise.all([
                    fetch('/api/exploit/sessions'),
                    fetch('/api/post-exploit/candidates')
                ]);
                var sessionData = responses[0].ok ? await responses[0].json() : {sessions: []};
                var candidateData = responses[1].ok ? await responses[1].json() : {candidates: []};
                var sessions = sessionData.sessions || [];
                var selected = sessionSelect.value;
                sessionSelect.innerHTML = '<option value="">Select a live source session</option>';
                sessions.forEach(function(session) {
                    var option = document.createElement('option');
                    option.value = session.id;
                    option.textContent = '#' + session.id + ' | ' + (session.target_host || 'unknown host') + ' | ' + (session.type || 'session');
                    sessionSelect.appendChild(option);
                });
                if (sessions.some(function(session){ return String(session.id) === String(selected); })) sessionSelect.value = selected;

                var candidates = candidateData.candidates || [];
                if (!candidates.length) {
                    candidatesEl.innerHTML = '<p class="empty">No executable local escalation candidates are linked to live sessions. This does not prove the host is not vulnerable.</p>';
                    return;
                }
                var html = '<div class="table-wrap"><table class="reports-table"><thead><tr><th>Host / session</th><th>OS / kernel</th><th>CVE / module</th><th>Readiness</th><th>Action</th></tr></thead><tbody>';
                candidates.forEach(function(candidate) {
                    html += '<tr><td>' + escapeHtml(candidate.host || '') + ' / #' + escapeHtml(candidate.session_id || '') + '</td>';
                    html += '<td>' + escapeHtml(candidate.os_name || 'OS unknown') + '<br>' + escapeHtml(candidate.kernel_release || 'kernel unknown') + '</td>';
                    html += '<td>' + escapeHtml(candidate.cve_id || '') + '<br><code>' + escapeHtml(candidate.module || '') + '</code></td>';
                    html += '<td>' + escapeHtml(candidate.execution_reason || candidate.status || '') + '</td>';
                    html += '<td>' + (candidate.execution_ready
                        ? '<button class="btn btn-danger btn-sm" data-scan="' + escapeHtml(candidate.scan_id) + '" data-index="' + candidate.candidate_index + '" onclick="approveLocalEscalation(this)">Review / approve</button>'
                        : '<span class="muted">Not executable</span>') + '</td></tr>';
                });
                candidatesEl.innerHTML = html + '</tbody></table></div>';
            } catch(error) {
                candidatesEl.innerHTML = '<p class="empty">Post-exploitation panel could not refresh: ' + escapeHtml(error.message || String(error)) + '</p>';
            }
        }

        async function startScopedFollowOnAssessment() {
            var sessionId = document.getElementById('postExploitSession').value;
            var targetInput = document.getElementById('postExploitTarget').value.trim();
            var nuclear = document.getElementById('nuclearMode').checked;
            var targets = targetInput.split(',').map(function(value){ return value.trim(); }).filter(Boolean);
            var status = document.getElementById('postExploitStatus');
            if (!sessionId) { status.textContent = 'Select a live source session first.'; return; }
            if (!targets.length || targets.some(function(target){ return /[;/\s]/.test(target); })) {
                status.textContent = 'Enter host IPs or hostnames only. CIDR/range syntax is not accepted here.';
                return;
            }
            if (!nuclear && targets.length !== 1) { status.textContent = 'Normal mode accepts one host. Enable Nuclear CTF mode for an explicit host list.'; return; }
            if (nuclear && (targets.length > 10 || new Set(targets.map(function(t){ return t.toLowerCase(); })).size !== targets.length)) {
                status.textContent = 'Nuclear mode accepts at most 10 unique hosts.';
                return;
            }
            if (!window.confirm('Run full-infiltration against ' + targets.join(', ') + '? This is direct from Dawn, not routed through session #' + sessionId + '. Current scope is rechecked.')) return;
            var button = document.getElementById('lateralAssessBtn');
            button.disabled = true;
            status.textContent = 'Submitting scope-checked follow-on assessment...';
            try {
                var response = await fetch('/api/scan', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({
                        target:targets.join(','), mode:'full_infiltration', from_session_id:sessionId,
                        operator_confirmed_follow_on:true, nuclear_mode:nuclear,
                        nuclear_authorized:nuclear
                    })
                });
                var data = await response.json();
                if (!response.ok) { status.textContent = data.error || ('HTTP ' + response.status); return; }
                var scanId = data.scan_id;
                status.innerHTML = 'Assessment started: <a href="/api/report/html/' + encodeURIComponent(scanId) + '">open report</a> | <code>' + escapeHtml(scanId) + '</code>';
                var deadline = Date.now() + 15 * 60 * 1000;
                while (Date.now() < deadline) {
                    await new Promise(function(resolve){ setTimeout(resolve, 5000); });
                    var progressResponse = await fetch('/api/scan/progress/' + encodeURIComponent(scanId));
                    if (!progressResponse.ok) continue;
                    var progress = await progressResponse.json();
                    var lines = progress.progress || [];
                    status.textContent = 'Follow-on assessment ' + progress.status + ': ' + (lines[lines.length - 1] || 'working...');
                    if (progress.status === 'completed' || progress.status === 'failed') {
                        status.innerHTML = 'Assessment ' + escapeHtml(progress.status) + ': <a href="/api/report/html/' + encodeURIComponent(scanId) + '">open report</a>';
                        await loadPostExploitPanel();
                        break;
                    }
                }
            } catch(error) { status.textContent = 'Follow-on assessment failed: ' + (error.message || String(error)); }
            finally { button.disabled = false; }
        }

        // ---------------- CTF TAB ----------------
        var ctfScanId = null;
        var ctfSeenLines = 0;

        function ctfLine(text, cls) {
            var term = document.getElementById('ctfTerminal');
            if (!term) return;
            var line = document.createElement('div');
            line.className = 'term-line ' + (cls || '');
            line.textContent = '[ ' + new Date().toLocaleTimeString() + ' ] ' + text;
            term.appendChild(line);
            while (term.children.length > 400) term.removeChild(term.firstChild);
            term.scrollTop = term.scrollHeight;
        }

        function ctfFlavor(text) { ctfLine(text, 'term-dim'); }

        function initCtfTab() {
            try {
                var saved = window.localStorage.getItem('dawn_ctf_scan');
                if (saved && !ctfScanId) { ctfScanId = saved; loadCtfScore(saved); }
            } catch (e) {}
        }

        function ctfSetScore(id, value) {
            var el = document.getElementById(id);
            if (!el) return;
            el.textContent = String(value);
            el.classList.remove('ctf-bump');
            void el.offsetWidth;
            el.classList.add('ctf-bump');
        }

        async function startCtfRun() {
            var targetInput = document.getElementById('ctfTarget');
            var status = document.getElementById('ctfStatus');
            var button = document.getElementById('ctfLaunchBtn');
            var targets = (targetInput.value || '').split(',').map(function(v){ return v.trim(); }).filter(Boolean);

            if (!targets.length) { status.textContent = 'Target box is empty.'; return; }
            if (targets.some(function(t){ return /[;/\s]/.test(t); })) {
                status.textContent = 'Explicit hosts only — CIDR and ranges are rejected.';
                ctfFlavor('PERIMETER CHECK: CIDR/range syntax rejected. Give me hosts.');
                return;
            }
            if (targets.length > 10 || new Set(targets.map(function(t){ return t.toLowerCase(); })).size !== targets.length) {
                status.textContent = 'CTF mode accepts at most 10 unique hosts.';
                return;
            }

            button.disabled = true;
            status.textContent = 'Establishing...';
            ctfLine('CTF RUN INITIATED — targets: ' + targets.join(', '), 'term-ok');
            ctfFlavor('Establishing foothold...');
            var boot = [
                'Enumerating attack surface...',
                'Matching services against Metasploit + ExploitDB...',
                'Cross-referencing live CVE intelligence...',
                'Weapons free: trying everything credible, in order of impact...'
            ];
            var bootIndex = 0;
            var bootTimer = setInterval(function() {
                if (bootIndex < boot.length) { ctfFlavor(boot[bootIndex++]); }
                else clearInterval(bootTimer);
            }, 2500);

            try {
                var response = await fetch('/api/scan', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({
                        target: targets.join(','), mode: 'full_infiltration',
                        ctf_mode: true, nuclear_authorized: true
                    })
                });
                var data = await response.json();
                clearInterval(bootTimer);
                if (!response.ok) {
                    ctfLine('MISSION REJECTED // ' + (data.error || ('HTTP ' + response.status)), 'term-err');
                    status.textContent = data.error || ('HTTP ' + response.status);
                    button.disabled = false;
                    return;
                }
                ctfScanId = data.scan_id;
                try { window.localStorage.setItem('dawn_ctf_scan', ctfScanId); } catch (e) {}
                ctfSeenLines = 0;
                status.innerHTML = 'Run <code>' + escapeHtml(ctfScanId) + '</code> in progress...';
                await pollCtfRun(ctfScanId);
            } catch (error) {
                clearInterval(bootTimer);
                ctfLine('UPLINK LOST // ' + (error.message || String(error)), 'term-err');
                status.textContent = 'CTF run failed to start: ' + (error.message || String(error));
            } finally {
                button.disabled = false;
            }
        }

        async function pollCtfRun(scanId) {
            var status = document.getElementById('ctfStatus');
            var deadline = Date.now() + 20 * 60 * 1000;
            var lastStatus = '';
            while (Date.now() < deadline) {
                await new Promise(function(resolve){ setTimeout(resolve, 4000); });
                var response;
                try { response = await fetch('/api/scan/progress/' + encodeURIComponent(scanId)); }
                catch (e) { continue; }
                if (!response.ok) continue;
                var progress = await response.json();
                var lines = progress.progress || [];
                for (var i = ctfSeenLines; i < lines.length; i++) {
                    var text = lines[i];
                    var cls = '';
                    if (/SUCCESS|session \d|FLAG HUNT: \d|flag\(s\) secured|root/i.test(text)) cls = 'term-ok';
                    else if (/ERROR|failed|WARNING|rejected|cap \(/i.test(text)) cls = 'term-err';
                    ctfLine(text, cls);
                }
                ctfSeenLines = lines.length;
                if (progress.status !== lastStatus) {
                    lastStatus = progress.status;
                    if (progress.status === 'running') ctfFlavor('Still in. Watching the meters...');
                }
                if (progress.status === 'completed' || progress.status === 'failed') {
                    if (progress.status === 'completed') {
                        ctfLine('RUN COMPLETE // scoring the heist...', 'term-ok');
                        ctfFlavor('Looting: flag sweep on every live shell...');
                    } else {
                        ctfLine('RUN FAILED // check the report for the autopsy.', 'term-err');
                    }
                    status.innerHTML = 'CTF run ' + escapeHtml(progress.status) + ': <a href="/api/report/html/' + encodeURIComponent(scanId) + '" target="_blank">open dossier</a>';
                    await loadCtfScore(scanId);
                    return;
                }
            }
            ctfLine('Still grinding after 20 minutes — open the dossier for the full trace.', 'term-dim');
        }

        async function loadCtfScore(scanId) {
            if (!scanId) return;
            try {
                var response = await fetch('/api/report/' + encodeURIComponent(scanId));
                if (!response.ok) return;
                var report = await response.json();
                var sessions = report.exploit_sessions || [];
                var flags = report.ctf_flags || [];
                var rootCount = sessions.filter(function(session) {
                    if (session.post_exploit_facts && session.post_exploit_facts.is_root) return true;
                    return session.identity_verified && /uid=0/.test(session.identity_evidence || '');
                }).length;
                var cveSet = {};
                (report.confirmed_vulnerabilities || []).forEach(function(vuln) {
                    (vuln.cve_ids || []).forEach(function(id){ if (id) cveSet[id] = true; });
                });
                (report.cve_module_matches || []).forEach(function(match) {
                    (match.cve_ids || []).forEach(function(id){ if (id) cveSet[id] = true; });
                });
                var cveCount = Object.keys(cveSet).length;

                ctfSetScore('ctfScoreFlags', flags.length);
                ctfSetScore('ctfScoreShells', sessions.length);
                ctfSetScore('ctfScoreRoot', rootCount);
                ctfSetScore('ctfScoreCves', cveCount);

                var flagBox = document.getElementById('ctfFlags');
                if (flagBox) {
                    if (!flags.length) {
                        flagBox.innerHTML = '<p class="empty">No flags on the board yet. Hunt flags from a live shell, or keep pushing.</p>';
                    } else {
                        var html = '';
                        flags.forEach(function(flag) {
                            html += '<div class="ctf-flag"><div class="ctf-flag-path">' + escapeHtml(flag.host || '') + ':' + escapeHtml(flag.path || '') + '</div>' +
                                    '<pre class="ctf-flag-body">' + escapeHtml(flag.content || '(empty)') + '</pre></div>';
                        });
                        flagBox.innerHTML = html;
                    }
                }

                var granted = document.getElementById('ctfGranted');
                if (granted) {
                    if (rootCount > 0) {
                        granted.style.display = 'block';
                        ctfLine('ACCESS GRANTED // root on ' + rootCount + ' host(s).', 'term-ok');
                    } else {
                        granted.style.display = 'none';
                    }
                }
                if (flags.length) ctfLine(flags.length + ' flag(s) on the board.', 'term-ok');
            } catch (error) {
                ctfFlavor('Score reload failed: ' + (error.message || String(error)));
            }
        }

        async function ctfHuntFlags() {
            var status = document.getElementById('ctfStatus');
            if (!ctfScanId) { status.textContent = 'No CTF run selected yet.'; return; }
            status.textContent = 'Hunting flags in live shells...';
            ctfFlavor('Flag hunt dispatched to every live shell.');
            try {
                var response = await fetch('/api/ctf/hunt-flags', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({ scan_id: ctfScanId })
                });
                var data = await response.json();
                if (!response.ok) {
                    status.textContent = data.error || ('HTTP ' + response.status);
                    ctfLine('FLAG HUNT REJECTED // ' + (data.error || response.status), 'term-err');
                    return;
                }
                status.textContent = data.captured + ' new flag(s) from ' + data.sessions_checked + ' live session(s).';
                ctfLine('FLAG HUNT: +' + data.captured + ' new flag(s) across ' + data.sessions_checked + ' session(s).', 'term-ok');
                await loadCtfScore(ctfScanId);
            } catch (error) {
                status.textContent = 'Flag hunt failed: ' + (error.message || String(error));
            }
        }

        function ctfOpenDossier() {
            if (!ctfScanId) { document.getElementById('ctfStatus').textContent = 'No CTF run selected yet.'; return; }
            window.open('/api/report/html/' + encodeURIComponent(ctfScanId), '_blank');
        }

        async function approveLocalEscalation(button) {
            var scanId = button.dataset.scan;
            var candidateIndex = Number(button.dataset.index);
            if (!window.confirm('Run this local privilege-escalation module through the live session? It may alter the target. Verify client approval and maintenance window first. Dawn revalidates scope, session, exact CVE reference and Metasploit AutoCheck.')) return;
            button.disabled = true;
            var original = button.textContent;
            button.textContent = 'Checking / running...';
            try {
                var response = await fetch('/api/report/' + encodeURIComponent(scanId) + '/local-escalation', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({confirm:true, candidate_index:candidateIndex})
                });
                var data = await response.json();
                if (data.result && data.result.privilege_escalated) {
                    button.textContent = 'Root verified';
                    await loadPostExploitPanel();
                } else {
                    button.disabled = false;
                    button.textContent = original;
                    window.alert(data.error || (data.result && data.result.output) || 'Privilege escalation was not verified.');
                }
            } catch(error) {
                button.disabled = false;
                button.textContent = original;
                window.alert('Local escalation request failed: ' + (error.message || String(error)));
            }
        }

        async function loadReports() {
            try {
                const resp = await fetch('/api/reports');
                const data = await resp.json();
                currentReports = data.reports || [];
                document.getElementById('reportCount').textContent = currentReports.length;
                renderReports();
                populateSwarmScans();
            } catch(e) {
                document.getElementById('reportsContent').innerHTML = '<p class="empty" style="color:#ff4444">Failed to load reports</p>';
            }
            loadPlaybooks();
        }

        var allPlaybooks = [];
        var pbPage = 0;
        var PB_PER_PAGE = 50;

        async function loadPlaybooks() {
            const statsEl = document.getElementById('playbookStats');
            const content = document.getElementById('playbooksContent');
            try {
                const resp = await fetch('/api/playbooks');
                const data = await resp.json();
                const stats = data.stats || {};
                statsEl.innerHTML = 'Memory: <strong>' + (stats.playbooks || 0) + '</strong> playbooks ' +
                    '(<strong>' + (stats.seeds || 0) + '</strong> seeds, <strong>' + (stats.learned || 0) + '</strong> learned) &nbsp;|&nbsp; ' +
                    '<strong>' + (stats.total_runs || 0) + '</strong> attempts &nbsp;|&nbsp; ' +
                    '<strong>' + (stats.total_successes || 0) + '</strong> wins &nbsp;|&nbsp; success rate ' +
                    '<strong>' + Math.round((stats.overall_success_rate || 0) * 100) + '%</strong>';
                allPlaybooks = data.playbooks || [];
                pbPage = 0;
                renderPlaybooks();
            } catch(e) {
                content.innerHTML = '<p class="empty" style="color:var(--matrix-danger)">Failed to load playbooks</p>';
            }
        }

        function renderPlaybooks() {
            const content = document.getElementById('playbooksContent');
            const term = (document.getElementById('pbSearch').value || '').toLowerCase();
            const filter = document.getElementById('pbFilter').value;

            let rows = allPlaybooks.filter(function(pb) {
                const fp = pb.fingerprint || {};
                const origin = String(pb.origin || '');
                if (filter === 'learned' && origin.indexOf('exploitdb') === 0) return false;
                if (filter === 'seed' && origin.indexOf('exploitdb') !== 0 && origin.indexOf('walkthrough') !== 0) return false;
                if (!term) return true;
                const hay = (pb.module + ' ' + origin + ' ' + (fp.service||'') + ' ' + (fp.product||'')).toLowerCase();
                return hay.indexOf(term) !== -1;
            });

            if (rows.length === 0) {
                content.innerHTML = '<p class="empty">No matching playbooks.</p>';
                return;
            }

            const totalPages = Math.ceil(rows.length / PB_PER_PAGE);
            if (pbPage >= totalPages) pbPage = totalPages - 1;
            if (pbPage < 0) pbPage = 0;
            const slice = rows.slice(pbPage * PB_PER_PAGE, (pbPage + 1) * PB_PER_PAGE);

            let html = '<div class="pager">' +
                '<button class="btn btn-secondary btn-sm" onclick="pbPage--;renderPlaybooks();"' + (pbPage <= 0 ? ' disabled' : '') + '>&laquo; prev</button>' +
                '<span>page ' + (pbPage + 1) + ' / ' + totalPages + ' &middot; ' + rows.length + ' playbook(s)</span>' +
                '<button class="btn btn-secondary btn-sm" onclick="pbPage++;renderPlaybooks();"' + (pbPage >= totalPages - 1 ? ' disabled' : '') + '>next &raquo;</button>' +
                '</div>';

            html += '<table class="reports-table"><thead><tr><th>Score</th><th>Service</th><th>Product / Version</th><th>Module</th><th>W / N</th><th>Origin</th><th></th></tr></thead><tbody>';
            slice.forEach(function(pb) {
                const fp = pb.fingerprint || {};
                const s = pb.stats || {};
                const origin = String(pb.origin || '');
                const tag = origin.indexOf('exploitdb') === 0 ? 'seed' : (origin.indexOf('walkthrough') === 0 ? 'walk' : 'learned');
                html += '<tr>';
                html += '<td>' + (pb.score || 0) + '</td>';
                html += '<td>' + escapeHtml(fp.service || '?') + '</td>';
                html += '<td>' + escapeHtml(fp.product || '?') + ' / ' + escapeHtml(fp.version_bucket || '?') + '</td>';
                html += '<td class="id">' + escapeHtml(pb.module || '') + '</td>';
                html += '<td>' + (s.successes || 0) + ' / ' + (s.runs || 0) + '</td>';
                html += '<td><span class="badge">' + tag + '</span></td>';
                html += '<td class="actions"><button class="btn btn-sm btn-danger" data-pbid="' + escapeHtml(pb.id) + '" onclick="deletePlaybook(this.dataset.pbid)">Forget</button></td>';
                html += '</tr>';
            });
            html += '</tbody></table>';
            content.innerHTML = html;
        }

        async function deletePlaybook(id) {
            try {
                await fetch('/api/playbooks/' + id, {method: 'DELETE'});
                loadPlaybooks();
            } catch(e) {}
        }

        var selectedReports = {};

        function toggleReport(scanId, checked) {
            if (checked) selectedReports[scanId] = true;
            else delete selectedReports[scanId];
            updateReportSelectionUi();
        }

        function selectedReportIds() {
            return Object.keys(selectedReports);
        }

        function toggleAllReports(checked) {
            selectedReports = {};
            if (checked) {
                currentReports.forEach(function(r) { selectedReports[r.scan_id] = true; });
            }
            // Reflect on the row checkboxes
            document.querySelectorAll('.report-check').forEach(function(cb) { cb.checked = checked; });
            updateReportSelectionUi();
        }

        function updateReportSelectionUi() {
            var ids = selectedReportIds();
            var bar = document.getElementById('reportsSelectionBar');
            var label = document.getElementById('reportsSelectedCount');
            var master = document.getElementById('reportsSelectAll');
            if (label) label.textContent = ids.length + ' selected';
            if (bar) bar.style.display = ids.length ? 'flex' : 'none';
            if (master) {
                master.checked = currentReports.length > 0 && ids.length === currentReports.length;
                master.indeterminate = ids.length > 0 && ids.length < currentReports.length;
            }
        }

        function renderReports() {
            const content = document.getElementById('reportsContent');
            if (currentReports.length === 0) {
                content.innerHTML = '<p class="empty">No reports yet. Run a scan to get started.</p>';
                updateReportSelectionUi();
                return;
            }

            // Drop selections for reports that no longer exist
            var live = {};
            currentReports.forEach(function(r) { if (selectedReports[r.scan_id]) live[r.scan_id] = true; });
            selectedReports = live;

            var html = '';
            html += '<div id="reportsSelectionBar" class="selection-bar" style="display:none;">';
            html += '<span id="reportsSelectedCount" class="muted">0 selected</span>';
            html += '<button class="btn btn-sm btn-danger" onclick="bulkDeleteSelected()">Delete selected</button>';
            html += '<button class="btn btn-sm btn-secondary" onclick="toggleAllReports(false)">Clear selection</button>';
            html += '<span style="flex:1;"></span>';
            html += '<button class="btn btn-sm btn-secondary" onclick="prunePassive()">Prune passive scans</button>';
            html += '<button class="btn btn-sm btn-secondary" onclick="pruneKeepLatest(5)">Keep latest 5</button>';
            html += '<button class="btn btn-sm btn-danger" onclick="pruneAll()">Delete all</button>';
            html += '</div>';

            html += '<table class="reports-table"><thead><tr>';
            html += '<th style="width:36px;"><input type="checkbox" id="reportsSelectAll" class="report-check" style="width:auto;" onchange="toggleAllReports(this.checked)"></th>';
            html += '<th>Date</th><th>Target</th><th>Mode</th><th>Status</th><th>Actions</th></tr></thead><tbody>';
            currentReports.forEach(function(r) {
                var modeLabel = r.mode || 'unknown';
                html += '<tr>';
                html += '<td><input type="checkbox" class="report-check" style="width:auto;" data-scanid="' + escapeHtml(r.scan_id) + '"' +
                        (selectedReports[r.scan_id] ? ' checked' : '') +
                        ' onchange="toggleReport(this.dataset.scanid, this.checked)"></td>';
                html += '<td>' + escapeHtml(r.date || 'unknown') + '</td>';
                html += '<td class="target">' + escapeHtml(r.target || 'unknown') + '</td>';
                html += '<td><span class="badge badge-' + escapeHtml(modeLabel) + '">' + escapeHtml(modeLabel) + '</span></td>';
                html += '<td>' + escapeHtml(r.status || 'unknown') + '</td>';
                html += '<td class="actions">';
                html += '<a href="/api/report/html/' + escapeHtml(r.scan_id) + '" class="btn btn-sm btn-secondary" target="_blank">View HTML</a>';
                html += '<a href="/api/report/download/' + escapeHtml(r.scan_id) + '" class="btn btn-sm btn-secondary">Download JSON</a>';
                html += '<button class="btn btn-sm btn-danger" data-scanid="' + escapeHtml(r.scan_id) + '" onclick="confirmDelete(this.dataset.scanid)">Delete</button>';
                html += '</td></tr>';
            });
            html += '</tbody></table>';
            content.innerHTML = html;
            updateReportSelectionUi();
        }

        async function bulkDeleteSelected() {
            var ids = selectedReportIds();
            if (!ids.length) return;
            if (!confirm('Permanently delete ' + ids.length + ' report(s)?')) return;
            try {
                var resp = await fetch('/api/reports/bulk-delete', {
                    method: 'POST', headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({scan_ids: ids})
                });
                var d = await resp.json();
                selectedReports = {};
                loadReports();
                if (d.count != null) console.log('deleted', d.count, 'remaining', d.remaining);
            } catch(e) {
                alert('Bulk delete failed: ' + e.message);
            }
        }

        async function pruneReports(body, promptText) {
            if (!confirm(promptText)) return;
            try {
                var resp = await fetch('/api/reports/bulk-delete', {
                    method: 'POST', headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(body)
                });
                var d = await resp.json();
                if (d.error) { alert(d.error); return; }
                selectedReports = {};
                loadReports();
            } catch(e) {
                alert('Prune failed: ' + e.message);
            }
        }

        function prunePassive() {
            pruneReports({mode: 'passive'}, 'Delete all passive-mode reports?');
        }

        function pruneKeepLatest(n) {
            pruneReports({keep_latest: n}, 'Delete every report except the newest ' + n + '?');
        }

        function pruneAll() {
            pruneReports({all: true}, 'Delete ALL reports? This cannot be undone.');
        }

        function confirmDelete(scanId) {
            var dialog = document.getElementById('confirmDialog');
            var shortId = scanId.substring(0, 8);
            dialog.innerHTML = '<div class="confirm-overlay" onclick="closeConfirm()"><div class="confirm-box" onclick="event.stopPropagation()"><h3>Delete Report?</h3><p>This will permanently delete scan ' + shortId + '...</p><div class="confirm-actions"><button class="btn btn-sm btn-secondary" onclick="closeConfirm()">Cancel</button><button class="btn btn-sm btn-danger" data-scanid="' + scanId + '" onclick="deleteReport(this.dataset.scanid)">Delete</button></div></div></div>';
            dialog.style.display = 'block';
        }

        function closeConfirm() {
            document.getElementById('confirmDialog').style.display = 'none';
        }

        async function deleteReport(scanId) {
            closeConfirm();
            try {
                const resp = await fetch('/api/report/delete/' + scanId, { method: 'DELETE' });
                if (resp.ok) {
                    loadReports();
                } else {
                    alert('Failed to delete report');
                }
            } catch(e) {
                alert('Error: ' + e.message);
            }
        }


        const providerDefaults = {
            lmstudio: { baseUrl: 'http://host.docker.internal:1234/v1', apiKey: false },
            ollama: { baseUrl: 'http://host.docker.internal:11434', apiKey: false },
            openai: { baseUrl: 'https://api.openai.com/v1', apiKey: true },
            groq: { baseUrl: 'https://api.groq.com/openai/v1', apiKey: true },
            together: { baseUrl: 'https://api.together.xyz/v1', apiKey: true },
            anthropic: { baseUrl: 'https://api.anthropic.com', apiKey: true },
            custom: { baseUrl: '', apiKey: false }
        };

        function onProviderChange() {
            var p = document.getElementById('provider').value;
            var def = providerDefaults[p] || {};
            document.getElementById('baseUrl').value = def.baseUrl || '';
            document.getElementById('apiKeyGroup').style.display = def.apiKey ? 'block' : 'none';
            document.getElementById('baseUrlGroup').style.display = (p === 'custom') ? 'none' : 'block';
            document.getElementById('customUrlGroup').style.display = (p === 'custom') ? 'block' : 'none';
            document.getElementById('modelHint').textContent = '';
        }

        async function loadSettings() {
            try {
                var resp = await fetch('/api/settings');
                var data = await resp.json();
                var provider = data.ai_provider || 'lmstudio';
                var model = data.ai_model || '';

                document.getElementById('provider').value = provider;
                onProviderChange();

                var p = (data.providers || {})[provider] || {};
                if (p.base_url) document.getElementById('baseUrl').value = p.base_url;
                document.getElementById('apiKey').value = p.api_key || '';
                if (provider === 'custom' && p.base_url) document.getElementById('customUrl').value = p.base_url;

                var models = p.available_models || [];
                var sel = document.getElementById('model');

                if (models.length === 0) {
                    // Nothing detected yet: keep the saved model visible and selectable
                    sel.innerHTML = '';
                    if (model) {
                        var o = document.createElement('option');
                        o.value = model; o.textContent = model; o.selected = true;
                        sel.appendChild(o);
                    } else {
                        var ph = document.createElement('option');
                        ph.value = ''; ph.textContent = '-- click Detect Models --';
                        sel.appendChild(ph);
                    }
                } else {
                    sel.innerHTML = '';
                    // Always include the saved model even if detection missed it
                    var list = models.slice();
                    if (model && list.indexOf(model) === -1) list.unshift(model);
                    list.forEach(function(m) {
                        var opt = document.createElement('option');
                        opt.value = m; opt.textContent = m;
                        if (m === model) opt.selected = true;
                        sel.appendChild(opt);
                    });
                }

                if (!p.detected) {
                    document.getElementById('modelHint').textContent =
                        'Provider not verified yet — click "Detect Models" to refresh the list.';
                }
            } catch(e) {
                document.getElementById('modelHint').textContent = 'Could not load settings.';
            }
            loadScanSettings();
            loadRagStatus();
        }

        async function loadScanSettings() {
            try {
                var resp = await fetch('/api/settings');
                var data = await resp.json();
                var s = data.scan || {};
                document.getElementById('nmapTimeout').value = s.nmap_timeout != null ? s.nmap_timeout : 900;
                document.getElementById('deepScanTimeout').value = s.deep_scan_timeout != null ? s.deep_scan_timeout : 600;
                document.getElementById('llmTimeout').value = s.llm_timeout != null ? s.llm_timeout : 180;
                document.getElementById('exploitSessionTimeout').value = s.exploit_session_timeout != null ? s.exploit_session_timeout : 30;
                document.getElementById('maxExploitIterations').value = s.max_exploit_iterations != null ? s.max_exploit_iterations : 3;
                document.getElementById('maxPlaybookAttempts').value = s.max_playbook_attempts != null ? s.max_playbook_attempts : 2;
                document.getElementById('deepScanEnabled').checked = !!s.deep_scan_enabled;
                document.getElementById('autoExploit').checked = !!s.auto_exploit;
                document.getElementById('useRag').checked = !!s.use_rag;
                document.getElementById('dryRun').checked = !!s.dry_run;
                document.getElementById('postExploit').checked = s.post_exploit != null ? !!s.post_exploit : true;
                document.getElementById('lhost').value = s.lhost || '';
                document.getElementById('lportStart').value = s.lport_range_start != null ? s.lport_range_start : 4444;
                document.getElementById('lportSize').value = s.lport_range_size != null ? s.lport_range_size : 200;
                document.getElementById('notifyWebhook').value = s.notify_webhook || '';
                document.getElementById('scopeUnrestricted').checked = !!s.scope_unrestricted;
                document.getElementById('exploitEnabled').checked = !!(s['dawn.exploit']);
                document.getElementById('scopeAllow').value = s.scope_allow || '';
                document.getElementById('scopeDeny').value = s.scope_deny || '';
                document.getElementById('useWebCve').checked = s.use_web_cve != null ? !!s.use_web_cve : true;
                document.getElementById('nvdApiKey').value = s.nvd_api_key || '';
                document.getElementById('cveCacheHours').value = s.cve_cache_hours != null ? s.cve_cache_hours : 24;
            } catch(e) {}
            loadLhostStatus();
            loadPolicyStatus();
        }

        async function loadPolicyStatus() {
            var el = document.getElementById('policyStatus');
            if (!el) { return; }
            try {
                var resp = await fetch('/api/settings/policy');
                var p = await resp.json();
                if (!resp.ok) { throw new Error(p.error || ('HTTP ' + resp.status)); }
                el.textContent = 'Effective now: ' +
                    (p.unrestricted ? 'UNRESTRICTED (deny still applies)' : 'allow list') +
                    ' | allow: ' + ((p.allow || []).join(', ') || '(none)') +
                    ' | deny: ' + ((p.deny || []).join(', ') || '(none)') +
                    ' | exploitation: ' + (p.exploit_enabled ? 'on' : 'off');
                el.style.color = p.unrestricted ? 'var(--matrix-warning, #ffcc44)' : '';
            } catch (e) {
                el.textContent = 'Could not read the effective policy: ' + (e.message || String(e));
            }
        }

        async function loadLhostStatus() {
            var hint = document.getElementById('lhostAutoHint');
            if (!hint) return;
            try {
                var resp = await fetch('/api/settings/lhost');
                var data = await resp.json();
                if (!resp.ok) throw new Error(data.error || ('HTTP ' + resp.status));
                var lportRange = data.lport_range_start + '-' +
                    (Number(data.lport_range_start) + Number(data.lport_range_size) - 1);
                var text = data.auto
                    ? 'Auto-detected callback: ' + data.lhost + ' (source: ' + data.source + '). Ports: ' + lportRange + '.'
                    : 'Using your configured callback: ' + data.lhost + '. Ports: ' + lportRange + '.';
                if (data.warning) text += ' WARNING: ' + data.warning;
                hint.textContent = text;
                hint.style.color = data.warning ? 'var(--matrix-danger)' : '';
            } catch (error) {
                hint.textContent = 'Could not resolve the callback address: ' + (error.message || String(error));
            }
        }

        async function saveScanSettings() {
            var status = document.getElementById('scanSettingsStatus');
            var payload = {
                scan: {
                    nmap_timeout: parseInt(document.getElementById('nmapTimeout').value) || 900,
                    deep_scan_timeout: parseInt(document.getElementById('deepScanTimeout').value) || 600,
                    llm_timeout: parseInt(document.getElementById('llmTimeout').value) || 180,
                    exploit_session_timeout: parseInt(document.getElementById('exploitSessionTimeout').value) || 30,
                    max_exploit_iterations: parseInt(document.getElementById('maxExploitIterations').value) || 0,
                    max_playbook_attempts: parseInt(document.getElementById('maxPlaybookAttempts').value) || 0,
                    deep_scan_enabled: document.getElementById('deepScanEnabled').checked,
                    auto_exploit: document.getElementById('autoExploit').checked,
                    use_rag: document.getElementById('useRag').checked,
                    dry_run: document.getElementById('dryRun').checked,
                    post_exploit: document.getElementById('postExploit').checked,
                    lhost: document.getElementById('lhost').value.trim(),
                    lport_range_start: parseInt(document.getElementById('lportStart').value) || 4444,
                    lport_range_size: parseInt(document.getElementById('lportSize').value) || 200,
                    notify_webhook: document.getElementById('notifyWebhook').value.trim(),
                    scope_unrestricted: document.getElementById('scopeUnrestricted').checked,
                    'dawn.exploit': document.getElementById('exploitEnabled').checked,
                    scope_allow: document.getElementById('scopeAllow').value.trim(),
                    scope_deny: document.getElementById('scopeDeny').value.trim(),
                    use_web_cve: document.getElementById('useWebCve').checked,
                    nvd_api_key: document.getElementById('nvdApiKey').value.trim(),
                    cve_cache_hours: parseInt(document.getElementById('cveCacheHours').value) || 24
                }
            };
            try {
                await fetch('/api/settings', {
                    method: 'PUT',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(payload)
                });
                status.className = 'status success';
                status.textContent = 'Scan settings saved.';
                loadPolicyStatus();
                setTimeout(function(){ status.textContent = ''; }, 3000);
            } catch(e) {
                status.className = 'status error';
                status.textContent = 'Failed to save scan settings.';
            }
        }

        async function loadRagStatus() {
            var el = document.getElementById('ragStatus');
            try {
                var resp = await fetch('/api/rag/status');
                var d = await resp.json();
                el.innerHTML = 'Corpus: <strong>' + (d.documents || 0) + '</strong> documents, ' +
                    '<strong>' + (d.chunks || 0) + '</strong> chunks (' + (d.corpus_dir || '') + ')';
            } catch(e) {
                el.textContent = 'Reference corpus unavailable.';
            }
            loadEdbStatus();
        }

        async function loadEdbStatus() {
            var el = document.getElementById('edbStatus');
            try {
                var resp = await fetch('/api/exploitdb/status');
                var d = await resp.json();
                el.innerHTML = 'Exploit-DB: <strong>' + (d.exploits || 0) + '</strong> exploits (' +
                    (d.with_cve || 0) + ' with CVE, ' + (d.metasploit_tagged || 0) + ' Metasploit-tagged)';
            } catch(e) {
                el.textContent = 'Exploit-DB corpus unavailable.';
            }
        }

        async function analyzeExploitDB() {
            var status = document.getElementById('edbImportStatus');
            status.className = 'status running';
            status.textContent = 'Reading Metasploit references for all service modules (~30s)...';
            try {
                var resp = await fetch('/api/exploitdb/analyze');
                var d = await resp.json();
                var fams = Object.entries(d.by_family || {}).map(function(kv){ return kv[0] + ':' + kv[1]; }).join(', ');
                status.className = 'status success';
                status.innerHTML = 'Would create <strong>' + d.remote_exploits + '</strong> remote seed playbooks from ' +
                    '<strong>' + d.with_edb_or_cve_refs + '</strong> referenced modules. By service: ' + fams;
            } catch(e) {
                status.className = 'status error';
                status.textContent = 'Analysis failed.';
            }
        }

        async function importExploitDB() {
            var status = document.getElementById('edbImportStatus');
            status.className = 'status running';
            status.textContent = 'Importing Exploit-DB seed playbooks (~30-60s)...';
            try {
                var resp = await fetch('/api/exploitdb/import', {method: 'POST', headers: {'Content-Type':'application/json'}, body: '{}'});
                var d = await resp.json();
                if (d.error) { status.className = 'status error'; status.textContent = d.error; return; }
                status.className = 'status success';
                status.innerHTML = 'Indexed <strong>' + d.msf_modules_indexed + '</strong> MSF modules &middot; ' +
                    'created <strong>' + d.playbooks_created + '</strong> seed playbooks &middot; ' +
                    'skipped ' + d.skipped + '.';
                loadPlaybooks();
            } catch(e) {
                status.className = 'status error';
                status.textContent = 'Import failed.';
            }
        }

        // ---------------- Swarm ----------------
        var currentCampaignId = null;
        var swarmTimer = null;
        var lastMessageId = 0;

        async function populateSwarmScans() {
            try {
                var resp = await fetch('/api/reports');
                var data = await resp.json();
                var sel = document.getElementById('swarmScanId');
                sel.innerHTML = '<option value="">-- discover fresh --</option>';
                (data.reports || []).forEach(function(r) {
                    var opt = document.createElement('option');
                    opt.value = r.scan_id;
                    opt.textContent = (r.date || '') + '  ' + (r.target || '') + '  (' + (r.mode || '') + ')';
                    sel.appendChild(opt);
                });
            } catch(e) {}
        }

        async function startSwarm() {
            var target = document.getElementById('swarmTarget').value.trim();
            var scanId = document.getElementById('swarmScanId').value;
            if (!target && !scanId) { alert('Enter a target or pick a scan.'); return; }
            var body = {
                target: target || undefined,
                scan_id: scanId || undefined,
                mode: document.getElementById('swarmMode').value,
                max_bots: parseInt(document.getElementById('swarmMaxBots').value) || 4,
                max_attempts: parseInt(document.getElementById('swarmMaxAttempts').value) || 3,
                commander: document.getElementById('swarmCommander').checked
            };
            resetDeckConsole(target || ('scan ' + String(scanId).slice(0, 8)));
            deckLine('dispatching swarm request...', 'info');
            try {
                var resp = await fetch('/api/swarm/start', {method: 'POST', headers: {'Content-Type':'application/json'}, body: JSON.stringify(body)});
                var d = await resp.json();
                if (d.error) { deckLine('ERROR: ' + d.error, 'alert'); return; }
                currentCampaignId = d.campaign_id;
                lastMessageId = 0;
                document.getElementById('chatBoard').innerHTML =
                    '<div class="term-line"><span class="term-dim">no messages yet.</span></div>';
                delete document.getElementById('chatBoard').dataset.started;
                document.getElementById('swarmStopBtn').disabled = false;
                document.getElementById('swarmStartBtn').disabled = true;
                deckLine('campaign ' + String(d.campaign_id).slice(0, 8) +
                         (d.status === 'discovering' ? ' — discovering services...' :
                          ' — launched with ' + (d.bots || 0) + ' bot(s)'), 'info');
                pollSwarm();
                if (swarmTimer) clearInterval(swarmTimer);
                swarmTimer = setInterval(pollSwarm, 2000);
            } catch(e) {
                deckLine('ERROR: failed to start swarm', 'alert');
            }
        }

        async function stopSwarm() {
            if (!currentCampaignId) return;
            try { await fetch('/api/swarm/stop/' + currentCampaignId, {method: 'POST'}); } catch(e) {}
            deckLine('stop requested by operator', 'alert');
            document.getElementById('swarmStopBtn').disabled = true;
            document.getElementById('swarmStartBtn').disabled = false;
            if (swarmTimer) { clearInterval(swarmTimer); swarmTimer = null; }
        }

        var BOT_COLORS = {queued:'#6fa987', online:'#66ccff', attacking:'#e2d76b', compromised:'#00ff66',
                          exhausted:'#6fa987', error:'#ff5c66', done:'#6fa987', no_candidates:'#6fa987', stood_down:'#6fa987'};
        var MSG_COLORS = {info:'#7dffad', plan:'#66ccff', attack:'#e2d76b', success:'#00ff66',
                          failure:'#ff7777', intel:'#cc66ff', alert:'#ff5c66', kudos:'#ffd700'};

        function renderBotRail(bots) {
            var rail = document.getElementById('botRail');
            if (!bots || bots.length === 0) {
                rail.innerHTML = '<p class="empty">No bots deployed.</p>';
                return;
            }
            var h = '';
            bots.forEach(function(b) {
                var col = BOT_COLORS[b.status] || '#6fa987';
                h += '<div class="bot-item" style="border-left-color:' + col + ';">';
                h += '<div><div class="bot-name">' + escapeHtml(b.name || b.id) + '</div>';
                h += '<div class="bot-svc">' + escapeHtml(b.role || '') + ' &middot; ' + escapeHtml(b.service || '') + ':' + escapeHtml(String(b.port || '')) + '</div></div>';
                h += '<div class="bot-score">';
                h += '<span class="pill" title="successful compromises">S:' + (b.successes || 0) + '</span>';
                h += '<span class="pill gold" title="kudos awarded">K:' + (b.kudos || 0) + '</span>';
                h += '</div>';
                h += '<div class="tip"><strong style="color:' + col + '">' + escapeHtml(b.status || '') + '</strong><br>';
                h += '<span class="muted">' + escapeHtml(b.persona || '') + '</span><br><br>';
                h += 'target: ' + escapeHtml(b.service || '') + ':' + escapeHtml(String(b.port || '')) + '<br>';
                h += 'lport: ' + escapeHtml(String(b.lport || '')) + '<br>';
                if (b.current_module) h += 'module: ' + escapeHtml(b.current_module) + '<br>';
                h += 'wins: ' + (b.successes || 0) + ' &nbsp; kudos: ' + (b.kudos || 0) + '</div>';
                h += '</div>';
            });
            rail.innerHTML = h;
        }

        async function pollSwarm() {
            if (!currentCampaignId) return;
            try {
                var resp = await fetch('/api/swarm/status/' + currentCampaignId + '?since=' + lastMessageId);
                if (!resp.ok) return;
                var d = await resp.json();

                // Phase indicator + console feed
                if (d.phase === 'discovery') {
                    deckSetPhase('DISCOVERY');
                } else if (d.status === 'running') {
                    deckSetPhase('EXPLOITING');
                } else if (d.status === 'completed') {
                    deckSetPhase('COMPLETE');
                } else if (d.status === 'stopped') {
                    deckSetPhase('STOPPED');
                }

                var bots = d.bots || [];
                renderBotRail(bots);
                renderBotTable(bots, d.discovery);

                var comp = d.compromised_ports || [];
                document.getElementById('swarmCompromised').textContent = comp.length ? ('— compromised: ' + comp.join(', ')) : '';

                renderKudos(d.kudos || []);

                var msgs = d.messages || [];
                msgs.forEach(function(m) {
                    if (m.id > lastMessageId) lastMessageId = m.id;
                    deckLine(m.text, m.kind);
                });
                if (msgs.length) {
                    document.getElementById('swarmMsgCount').textContent = '(' + lastMessageId + ' messages)';
                }

                // Comms board uses its own full render when active
                if (document.getElementById('commsTab').classList.contains('active') && msgs.length) {
                    appendCommsMessages(msgs);
                }

                if (d.status === 'completed' || d.status === 'stopped') {
                    if (swarmTimer) { clearInterval(swarmTimer); swarmTimer = null; }
                    document.getElementById('swarmStartBtn').disabled = false;
                    document.getElementById('swarmStopBtn').disabled = true;
                    deckLine('campaign finished — ' +
                             (comp.length ? 'compromised: ' + comp.join(', ') : 'no compromises'), 'info');
                    loadHud();
                }
            } catch(e) {}
        }

        function renderBotTable(bots, discovery) {
            var bc = document.getElementById('swarmBots');
            if (!bots || bots.length === 0) {
                bc.innerHTML = '<p class="empty">' + (discovery || 'Waiting for bots...') + '</p>';
                return;
            }
            var h = '<table class="reports-table"><thead><tr><th>Bot</th><th>Role</th><th>Target</th><th>Status</th><th>Wins</th><th>Kudos</th><th>Current</th></tr></thead><tbody>';
            bots.forEach(function(b) {
                var col = BOT_COLORS[b.status] || 'var(--matrix-muted)';
                h += '<tr><td class="id">' + escapeHtml(b.name || b.id) + '</td>';
                h += '<td>' + escapeHtml(b.role || '') + '</td>';
                h += '<td>' + escapeHtml(b.service || '') + ':' + escapeHtml(String(b.port || '')) + '</td>';
                h += '<td style="color:' + col + ';font-weight:bold;">' + escapeHtml(b.status || '') + '</td>';
                h += '<td>' + (b.successes || 0) + '</td>';
                h += '<td style="color:var(--matrix-gold);">' + (b.kudos || 0) + '</td>';
                h += '<td class="id">' + escapeHtml(b.current_module || '') + '</td></tr>';
            });
            h += '</tbody></table>';
            bc.innerHTML = h;
        }

        function renderKudos(kudos) {
            var kb = document.getElementById('kudosBoard');
            if (!kudos || kudos.length === 0) {
                kb.innerHTML = '<p class="empty">No kudos awarded yet.</p>';
                return;
            }
            var kh = '<table class="reports-table"><thead><tr><th>Award</th><th>Holder</th><th>Reason</th></tr></thead><tbody>';
            kudos.forEach(function(k) {
                kh += '<tr><td style="color:var(--matrix-gold);font-weight:bold;">' + escapeHtml(k.title || k.award || '') + '</td>';
                kh += '<td>' + escapeHtml(k.holder || '') + '</td>';
                kh += '<td class="muted">' + escapeHtml(k.reason || '') + '</td></tr>';
            });
            kh += '</tbody></table>';
            kb.innerHTML = kh;
        }

        function appendCommsMessages(msgs) {
            var board = document.getElementById('chatBoard');
            if (board.querySelector('.term-line') && !board.dataset.started) {
                board.innerHTML = '';
                board.dataset.started = '1';
            }
            msgs.forEach(function(m) {
                var t = new Date((m.ts || 0) * 1000).toLocaleTimeString();
                var col = MSG_COLORS[m.kind] || 'var(--matrix-green-bright)';
                var line = document.createElement('div');
                line.className = 'term-line';
                line.innerHTML = '<span class="term-dim">[' + t + ']</span> ' +
                    '<span class="chat-who" style="color:' + col + ';">' + escapeHtml(m.bot_id) + '</span> ' +
                    '<span class="chat-kind">' + escapeHtml(m.kind) + '</span> ' +
                    '<span>' + escapeHtml(m.text) + '</span>';
                board.appendChild(line);
            });
            board.scrollTop = board.scrollHeight;
        }

        // ---------------- Deck live console ----------------
        var deckLines = 0;
        var deckPhase = null;

        var DECK_CLASS = {
            info: 'term-out',
            plan: 'term-out',
            attack: 'term-action',
            failure: 'term-err',
            success: 'term-out',
            alert: 'term-err',
            intel: 'term-out',
            kudos: 'term-action',
        };

        function deckSetPhase(text) {
            if (text === deckPhase) return;
            deckPhase = text;
            var el = document.getElementById('deckPhase');
            if (text) { el.style.display = 'inline-block'; el.textContent = text; }
            else { el.style.display = 'none'; }
        }

        function deckLine(text, kind) {
            var box = document.getElementById('deckConsole');
            var first = box.querySelector('.term-line');
            if (first && first.dataset.placeholder === '1') box.innerHTML = '';
            var d = document.createElement('div');
            var cls = DECK_CLASS[kind] || 'term-out';
            var t = new Date().toLocaleTimeString();
            d.className = 'term-line ' + cls;
            d.innerHTML = '<span class="term-dim">[' + t + ']</span> ' +
                          '<span class="term-prompt">&gt;</span> ' + escapeHtml(text);
            box.appendChild(d);
            deckLines++;
            while (deckLines > 1500 && box.firstElementChild) {
                box.removeChild(box.firstElementChild);
                deckLines--;
            }
            document.getElementById('deckCounter').textContent = deckLines + ' line(s)';
            if (document.getElementById('deckAutoscroll').checked) {
                box.scrollTop = box.scrollHeight;
            }
        }

        function clearDeckConsole() {
            document.getElementById('deckConsole').innerHTML =
                '<div class="term-line"><span class="term-prompt">dawn@localhost:~$</span> ' +
                '<span class="term-dim">console cleared.</span></div>';
            deckLines = 0;
            document.getElementById('deckCounter').textContent = '';
        }

        function resetDeckConsole(target) {
            document.getElementById('deckConsole').innerHTML =
                '<div class="term-line"><span class="term-prompt">dawn@localhost:~$</span> ' +
                '<span class="term-dim">campaign against ' + escapeHtml(target || '?') + ' starting...</span></div>';
            deckLines = 0;
            deckPhase = null;
        }

        // Shared live feed for scans launched by Dawndroid, Dawn chat, the
        // Command Deck, and callback agents. Each source writes to the same
        // scan progress store, so this console follows all of them.
        var scanFeedTimer = null;
        var scanFeedSeen = Object.create(null);
        var scanFeedStatuses = Object.create(null);
        var agentFeedSeen = Object.create(null);

        function startScanActivityFeed() {
            pollScanActivity();
            if (scanFeedTimer) clearInterval(scanFeedTimer);
            scanFeedTimer = setInterval(pollScanActivity, 2000);
        }

        async function resumeLiveSwarmActivity() {
            try {
                var response = await fetch('/api/swarm/campaigns');
                if (!response.ok) return;
                var data = await response.json();
                var active = (data.campaigns || []).find(function(campaign) {
                    return campaign.status === 'running' || campaign.status === 'discovering';
                });
                if (!active || !active.campaign_id) return;
                if (currentCampaignId === active.campaign_id && swarmTimer) return;
                currentCampaignId = active.campaign_id;
                lastMessageId = 0;
                resetDeckConsole(active.target || 'active campaign');
                deckLine('resuming live campaign ' + String(active.campaign_id).slice(0, 8), 'info');
                document.getElementById('swarmStopBtn').disabled = false;
                document.getElementById('swarmStartBtn').disabled = true;
                await pollSwarm();
                if (swarmTimer) clearInterval(swarmTimer);
                swarmTimer = setInterval(pollSwarm, 2000);
            } catch (_) {}
        }

        async function pollScanActivity() {
            try {
                var response = await fetch('/api/scan/active');
                if (!response.ok) return;
                var data = await response.json();
                (data.scans || []).forEach(function(scan) {
                    var id = String(scan.scan_id || '');
                    if (!id) return;
                    var progress = Array.isArray(scan.progress) ? scan.progress : [];
                    var count = Number(scan.progress_count);
                    if (!Number.isFinite(count)) count = progress.length;
                    var start = Number(scan.progress_start);
                    if (!Number.isFinite(start)) start = Math.max(0, count - progress.length);

                    if (scanFeedSeen[id] == null) {
                        deckLine('scan ' + id.slice(0, 8) + ' · ' + (scan.target || 'target pending') +
                            ' · ' + (scan.status || 'unknown'), 'info');
                        scanFeedSeen[id] = Math.max(start, count - Math.min(progress.length, 16));
                    }

                    var seen = scanFeedSeen[id];
                    var firstAvailable = Math.max(start, count - progress.length);
                    var from = Math.max(0, seen - firstAvailable);
                    progress.slice(from).forEach(function(message) {
                        var kind = /\b(error|failed|blocked|warning)\b/i.test(String(message)) ? 'failure' : 'info';
                        deckLine('[' + id.slice(0, 8) + '] ' + String(message || ''), kind);
                    });
                    if (count > seen) scanFeedSeen[id] = count;

                    var status = String(scan.status || 'unknown');
                    if (scanFeedStatuses[id] && scanFeedStatuses[id] !== status && status !== 'running') {
                        deckLine('scan ' + id.slice(0, 8) + ' ' + status +
                            (scan.report_available ? ' · report saved' : ''), status === 'failed' ? 'failure' : 'success');
                    }
                    scanFeedStatuses[id] = status;
                });
            } catch (_) {}
            pollAgentJobsIntoConsole();
        }

        async function pollAgentJobsIntoConsole() {
            try {
                var response = await fetch('/api/agent/jobs');
                if (!response.ok) return;
                var data = await response.json();
                (data.jobs || []).forEach(function(job) {
                    var id = String(job.job_id || job.scan_id || '');
                    if (!id) return;
                    var progress = Array.isArray(job.progress) ? job.progress : [];
                    var previous = agentFeedSeen[id] || { count: 0, status: '' };
                    if (!previous.status) {
                        deckLine('agent job ' + id.slice(0, 8) + ' · ' + (job.target || 'target pending') +
                            ' · ' + (job.status || 'unknown'), 'info');
                    }
                    progress.slice(previous.count).forEach(function(message) {
                        var kind = /\b(error|failed|warning)\b/i.test(String(message)) ? 'failure' : 'info';
                        deckLine('[agent ' + id.slice(0, 8) + '] ' + String(message || ''), kind);
                    });
                    if (job.error && job.error !== previous.error) {
                        deckLine('[agent ' + id.slice(0, 8) + '] ' + String(job.error), 'failure');
                    }
                    if (previous.status && previous.status !== job.status && /^(completed|failed)$/i.test(String(job.status || ''))) {
                        deckLine('agent job ' + id.slice(0, 8) + ' ' + job.status, job.status === 'failed' ? 'failure' : 'success');
                    }
                    agentFeedSeen[id] = { count: progress.length, status: job.status || '', error: job.error || '' };
                });
            } catch (_) {}
        }

        // ---------------- Comms tab ----------------
        var currentCommsCampaign = null;
        var commsTimer = null;

        async function populateCommsCampaigns() {
            var sel = document.getElementById('commsCampaign');
            try {
                var resp = await fetch('/api/swarm/campaigns');
                var d = await resp.json();
                var camps = d.campaigns || [];
                var prev = sel.value;
                sel.innerHTML = '';
                if (camps.length === 0) {
                    sel.innerHTML = '<option value="">-- no campaigns yet --</option>';
                    if (!currentCommsCampaign) {
                        document.getElementById('chatBoard').innerHTML = '<p class="empty">No campaigns yet. Launch a swarm from the Command Deck.</p>';
                    }
                    return;
                }
                camps.slice().reverse().forEach(function(c) {
                    var opt = document.createElement('option');
                    opt.value = c.campaign_id;
                    opt.textContent = (c.target || '?') + ' · ' + c.status + ' · ' + c.bots + ' bots';
                    sel.appendChild(opt);
                });
                currentCommsCampaign = currentCampaignId && camps.some(function(c){return c.campaign_id===currentCampaignId;})
                    ? currentCampaignId
                    : (prev || camps[camps.length - 1].campaign_id);
                sel.value = currentCommsCampaign;
                loadCommsHistory(currentCommsCampaign);
            } catch(e) {}
        }

        function switchCampaign() {
            var sel = document.getElementById('commsCampaign');
            currentCommsCampaign = sel.value;
            document.getElementById('chatBoard').innerHTML = '<p class="empty">Loading...</p>';
            loadCommsHistory(currentCommsCampaign);
        }

        function refreshComms() { populateCommsCampaigns(); }

        async function loadCommsHistory(campaignId) {
            if (!campaignId) return;
            try {
                var resp = await fetch('/api/swarm/status/' + campaignId + '?since=0');
                if (!resp.ok) return;
                var d = await resp.json();
                renderBotRail(d.bots || []);
                var board = document.getElementById('chatBoard');
                var msgs = d.messages || [];
                if (msgs.length === 0) {
                    board.innerHTML = '<p class="empty">No messages yet.</p>';
                    return;
                }
                var h = '';
                msgs.forEach(function(m) {
                    var t = new Date((m.ts || 0) * 1000).toLocaleTimeString();
                    var col = MSG_COLORS[m.kind] || '#7dffad';
                    h += '<div class="chat-line"><span class="chat-ts">[' + t + ']</span> ' +
                         '<span class="chat-who" style="color:' + col + ';">' + escapeHtml(m.bot_id) + '</span> ' +
                         '<span class="chat-kind">' + escapeHtml(m.kind) + '</span> ' +
                         '<span>' + escapeHtml(m.text) + '</span></div>';
                });
                board.innerHTML = h;
                board.scrollTop = board.scrollHeight;
                document.getElementById('swarmMsgCount').textContent = '(' + msgs.length + ' messages)';
                if (campaignId === currentCampaignId) lastMessageId = d.last_message_id || lastMessageId;
            } catch(e) {}
        }

        function escapeHtml(s) {
            return String(s).replace(/[&<>"']/g, function(c) {
                return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c];
            });
        }

        // ---------------- HUD ----------------
        var hudTimer = null;

        function fmtTokens(n) {
            n = Number(n) || 0;
            if (n >= 1000000) return (n / 1000000).toFixed(2) + 'M';
            if (n >= 1000) return (n / 1000).toFixed(1) + 'k';
            return String(n);
        }

        async function loadHud() {
            try {
                var d = await (await fetch('/api/hud')).json();
                var model = d.model || {};
                var el = document.getElementById('hudModel');
                el.textContent = (model.name || '--');
                el.title = (model.provider || '') + (model.base_url ? ' @ ' + model.base_url : '') +
                            (model.detected ? '' : '  (not verified)');
                el.style.color = model.detected ? 'var(--matrix-green-bright)' : 'var(--matrix-warning)';

                var t = d.tokens || {};
                var tok = document.getElementById('hudTokens');
                tok.textContent = fmtTokens(t.total);
                tok.title = (t.prompt || 0) + ' prompt + ' + (t.completion || 0) + ' completion over ' +
                            (t.calls || 0) + ' call(s)';

                document.getElementById('hudTarget').textContent = d.target || '--';
                document.getElementById('hudSuccess').textContent = d.successes || 0;
                document.getElementById('hudFailures').textContent = d.failures || 0;
                document.getElementById('hudKudos').textContent = d.kudos || 0;
                document.getElementById('hudNodes').textContent = d.nodes || 0;
            } catch(e) {}
        }

        function startHud() {
            loadHud();
            if (hudTimer) clearInterval(hudTimer);
            hudTimer = setInterval(loadHud, 5000);
        }

        // ---------------- Terminal chat ----------------
        var dawnSending = false;

        function termLine(html, cls) {
            var box = document.getElementById('dawnChat');
            var d = document.createElement('div');
            d.className = 'term-line ' + (cls || '');
            d.innerHTML = html;
            box.appendChild(d);
            box.scrollTop = box.scrollHeight;
            return d;
        }

        function termPrompt() {
            return '<span class="term-prompt">dawn@localhost:~$</span> ';
        }

        function renderDawnMessages(messages) {
            var box = document.getElementById('dawnChat');
            box.innerHTML = '<div class="term-line"><span class="term-prompt">dawn@localhost:~$</span> ' +
                            '<span class="term-dim">swarm commander online. type "status", "playbooks", or give me a target.</span></div>';
            if (!messages || messages.length === 0) return;

            messages.forEach(function(m) {
                var isUser = m.role === 'user';
                var t = new Date((m.ts || 0) * 1000).toLocaleTimeString();
                if (isUser) {
                    termLine(termPrompt() + escapeHtml(m.text), 'term-user');
                } else {
                    termLine('<span class="term-dim">[' + t + '] dawn&gt;</span> ' + escapeHtml(m.text), 'term-out');
                    if (m.action && m.action.action && m.action.action !== 'none') {
                        var res = m.action_result || {};
                        var kind = res.ok ? 'term-out' : 'term-err';
                        termLine('<span class="term-dim">-&gt;</span> ' + escapeHtml(m.action.action) +
                                  ' ' + escapeHtml(JSON.stringify(res)), 'term-action ' + kind);
                        if (res.ok && m.action.action === 'scan' && res.scan_id) {
                            var follow = document.createElement('button');
                            follow.className = 'btn btn-secondary btn-sm';
                            follow.textContent = 'Follow scan ' + String(res.scan_id).slice(0, 8) + ' in Live Console';
                            follow.style.margin = '4px 0 10px 18px';
                            follow.onclick = function(){ focusLiveConsole(res.scan_id); };
                            box.appendChild(follow);
                        }
                    }
                }
            });
            box.scrollTop = box.scrollHeight;
        }

        function focusLiveConsole(scanId) {
            switchTab('swarm');
            if (scanId) deckLine('Following chat-launched scan ' + String(scanId).slice(0, 8), 'info');
            pollScanActivity();
        }

        async function loadDawnHistory() {
            try {
                var resp = await fetch('/api/dawn/history');
                var d = await resp.json();
                renderDawnMessages(d.messages || []);
            } catch(e) {}
        }

        async function sendDawn() {
            if (dawnSending) return;
            var input = document.getElementById('dawnInput');
            var text = input.value.trim();
            if (!text) return;
            input.value = '';
            dawnSending = true;
            document.getElementById('dawnSendBtn').disabled = true;
            document.getElementById('dawnStatus').textContent = 'Dawn is thinking...';

            // optimistic render
            var box = document.getElementById('dawnChat');
            if (box.querySelector('.empty')) box.innerHTML = '';
            box.innerHTML += '<div class="chat-msg user"><div class="bubble"><div class="chat-text">' + escapeHtml(text) + '</div></div></div>';
            box.scrollTop = box.scrollHeight;
            deckLine('CHAT · operator: ' + text, 'info');

            try {
                var resp = await fetch('/api/dawn/chat', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({message: text})
                });
                var d = await resp.json();
                if (!resp.ok || d.error) throw new Error(d.error || ('HTTP ' + resp.status));
                if (d.history) renderDawnMessages(d.history);
                else if (d.reply) box.innerHTML += '<div style="margin:10px 0;"><div style="display:inline-block; padding:8px 12px; border-radius:10px; background:#1c1c1c; border:1px solid #2a2a2a; color:#ddd;">' + escapeHtml(d.reply) + '</div></div>';
                if (d.reply) deckLine('CHAT · Dawn: ' + d.reply, d.action && d.action.action !== 'none' ? 'plan' : 'info');
                document.getElementById('dawnStatus').textContent = d.action && d.action.action === 'scan'
                    ? 'Scan started. Follow Nmap output in the Live Console.' : '';
                if (d.action && d.action.action && d.action.action !== 'none') {
                    loadReports();
                    pollScanActivity();
                    if (d.action.action === 'swarm') resumeLiveSwarmActivity();
                }
            } catch(e) {
                document.getElementById('dawnStatus').textContent = 'Dawn chat error: ' + (e.message || String(e));
                deckLine('CHAT · error: ' + (e.message || String(e)), 'failure');
            } finally {
                dawnSending = false;
                document.getElementById('dawnSendBtn').disabled = false;
            }
        }

        async function resetDawn() {
            try { await fetch('/api/dawn/reset', {method: 'POST'}); } catch(e) {}
            loadDawnHistory();
        }

        // Enter sends, Shift+Enter makes a newline
        document.addEventListener('DOMContentLoaded', function() {
            var el = document.getElementById('dawnInput');
            if (el) {
                el.addEventListener('keydown', function(e) {
                    if (e.key === 'Enter' && !e.shiftKey) {
                        e.preventDefault();
                        sendDawn();
                    }
                });
            }
        });

        // ---------------- CVE Intel ----------------

        async function loadCveStatus() {
            var el = document.getElementById('cveStatus');
            try {
                var d = await (await fetch('/api/cve/status')).json();
                el.innerHTML = 'Sources: ' + (d.sources || []).join(' + ') + ' &middot; ' +
                    'known exploited (KEV): <strong>' + (d.kev_count || 0) + '</strong> &middot; ' +
                    'cache ' + (d.cache_hours || 0) + 'h';
            } catch(e) { el.textContent = ''; }
        }

        function sevClass(sev) {
            var s = String(sev || 'unknown').toLowerCase();
            if (['critical','high','medium','low'].indexOf(s) === -1) return 'sev-unknown';
            return 'sev-' + s;
        }

        function renderCves(results) {
            var box = document.getElementById('cveResults');
            if (!results || results.length === 0) {
                box.innerHTML = '<p class="empty">No CVEs found.</p>';
                return;
            }
            var h = '';
            results.forEach(function(c) {
                h += '<div class="cve-item' + (c.kev ? ' kev' : '') + '">';
                h += '<div class="cve-head">';
                h += '<span class="cve-id">' + escapeHtml(c.id) + '</span>';
                h += '<span class="' + sevClass(c.severity) + '">' + escapeHtml(String(c.severity || '').toUpperCase()) +
                     (c.score != null ? ' ' + c.score : '') + '</span>';
                if (c.kev) h += '<span class="kev-tag">EXPLOITED IN THE WILD</span>';
                if (c.published) h += '<span class="muted">' + escapeHtml(String(c.published).slice(0, 10)) + '</span>';
                h += '</div>';
                h += '<div>' + escapeHtml(c.description || '') + '</div>';
                h += '</div>';
            });
            box.innerHTML = h;
        }

        async function searchCve() {
            var q = document.getElementById('cveQuery').value.trim();
            if (!q) return;
            var btn = document.getElementById('cveBtn');
            btn.disabled = true;
            document.getElementById('cveStatus').textContent = 'Querying NVD + CISA KEV...';
            try {
                var d = await (await fetch('/api/cve/search?q=' + encodeURIComponent(q) + '&limit=25')).json();
                document.getElementById('cveStatus').textContent = 'Found ' + (d.count || 0) + ' CVE(s) for "' + q + '"';
                renderCves(d.results || []);
            } catch(e) {
                document.getElementById('cveStatus').textContent = 'Search failed.';
            } finally { btn.disabled = false; }
        }

        function quickCve(term) {
            document.getElementById('cveQuery').value = term;
            searchCve();
        }

        async function recentCve() {
            document.getElementById('cveStatus').textContent = 'Fetching CVEs published in the last 7 days...';
            try {
                var d = await (await fetch('/api/cve/recent?days=7&limit=25')).json();
                document.getElementById('cveStatus').textContent = 'Recent CVEs: ' + (d.count || 0);
                renderCves(d.results || []);
            } catch(e) {
                document.getElementById('cveStatus').textContent = 'Fetch failed.';
            }
        }

        // ---------------- Session console ----------------
        var activeSessionId = null;

        async function loadSessions(resumeSessionId) {
            var el = document.getElementById('sessionsList');
            try {
                var resp = await fetch('/api/exploit/sessions');
                if (!resp.ok) { el.innerHTML = '<p class="empty">Metasploit unavailable.</p>'; return []; }
                var d = await resp.json();
                var sessions = d.sessions || [];
                if (sessions.length === 0) {
                    el.innerHTML = resumeSessionId
                        ? '<p class="empty">Session ' + escapeHtml(resumeSessionId) + ' is no longer active. Use the originating report to re-establish it; Dawn will re-check scope first.</p>'
                        : '<p class="empty">No active sessions.</p>';
                    return [];
                }
                var h = '<table class="reports-table"><thead><tr><th>ID</th><th>Type</th><th>Target</th><th>Module</th><th></th></tr></thead><tbody>';
                sessions.forEach(function(s) {
                    h += '<tr><td class="id">' + escapeHtml(s.id) + '</td>';
                    h += '<td>' + escapeHtml(s.type || '') + '</td>';
                    h += '<td>' + escapeHtml(s.target_host || s.info || '') + '</td>';
                    h += '<td>' + escapeHtml(s.via_exploit || '') + '</td>';
                    h += '<td class="actions"><button class="btn btn-sm" data-sid="' + escapeHtml(s.id) + '" onclick="attachSession(this.dataset.sid)">Attach</button></td></tr>';
                });
                h += '</tbody></table>';
                el.innerHTML = h;
                if (resumeSessionId) {
                    var live = sessions.find(function(s){ return String(s.id) === String(resumeSessionId); });
                    if (live) attachSession(live.id);
                    else el.insertAdjacentHTML('afterbegin', '<p class="empty">Recorded session ' + escapeHtml(resumeSessionId) + ' is not in the current live session list.</p>');
                }
                return sessions;
            } catch(e) {
                el.innerHTML = '<p class="empty" style="color:#f66">Failed to load sessions.</p>';
                return [];
            }
        }

        function attachSession(id) {
            activeSessionId = id;
            document.getElementById('sessionConsole').style.display = 'block';
            document.getElementById('sessionTarget').textContent = id;
            document.getElementById('sessionOutput').textContent = '[attached to session ' + id + ']\n';
            document.getElementById('sessionCmd').focus();
        }

        async function runSessionCmd() {
            if (!activeSessionId) return;
            var input = document.getElementById('sessionCmd');
            var cmd = input.value.trim();
            if (!cmd) return;
            input.value = '';
            var out = document.getElementById('sessionOutput');
            out.textContent += '$ ' + cmd + '\n';
            out.scrollTop = out.scrollHeight;
            try {
                var resp = await fetch('/api/exploit/session/' + activeSessionId + '/exec', {
                    method: 'POST', headers: {'Content-Type':'application/json'},
                    body: JSON.stringify({command: cmd})
                });
                var d = await resp.json();
                out.textContent += (d.output || '(no output)') + '\n\n';
            } catch(e) {
                out.textContent += '[error running command]\n\n';
            }
            out.scrollTop = out.scrollHeight;
        }

        async function closeSession() {
            if (!activeSessionId) return;
            try { await fetch('/api/exploit/session/' + activeSessionId, {method: 'DELETE'}); } catch(e) {}
            activeSessionId = null;
            document.getElementById('sessionConsole').style.display = 'none';
            loadSessions();
        }

        async function reloadRag() {
            var el = document.getElementById('ragStatus');
            try {
                var resp = await fetch('/api/rag/reload', {method: 'POST'});
                var d = await resp.json();
                el.innerHTML = 'Reloaded: <strong>' + ((d.status && d.status.documents) || 0) + '</strong> documents, ' +
                    '<strong>' + (d.loaded_chunks || 0) + '</strong> chunks.';
            } catch(e) {
                el.textContent = 'Reload failed.';
            }
        }

        async function importPlaybooks() {
            var status = document.getElementById('importStatus');
            status.className = 'status running';
            status.textContent = 'Importing walkthroughs and validating modules against Metasploit...';
            try {
                var resp = await fetch('/api/playbooks/import', {method: 'POST'});
                var d = await resp.json();
                if (d.error) {
                    status.className = 'status error';
                    status.textContent = d.error;
                    return;
                }
                status.className = 'status success';
                status.innerHTML = 'Scanned <strong>' + d.documents_scanned + '</strong> docs &middot; ' +
                    'created <strong>' + d.playbooks_created + '</strong> seed playbooks from ' +
                    '<strong>' + d.documents_with_techniques + '</strong> docs &middot; ' +
                    'skipped ' + d.invalid_modules_skipped + ' invalid modules.';
                loadPlaybooks();
            } catch(e) {
                status.className = 'status error';
                status.textContent = 'Import failed.';
            }
        }

        async function detectModels() {
            var btn = document.getElementById('detectBtn');
            var status = document.getElementById('detectStatus');
            var provider = document.getElementById('provider').value;

            btn.disabled = true;
            btn.innerHTML = '<span class="spinner"></span> Detecting...';
            status.style.display = 'block';
            status.className = 'status running';
            status.textContent = 'Scanning for available models...';

            try {
                var baseUrl = document.getElementById('baseUrl').value;
                var apiKey = document.getElementById('apiKey').value;
                if (provider === 'custom') baseUrl = document.getElementById('customUrl').value;

                await fetch('/api/settings', {
                    method: 'PUT',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({
                        ai_provider: provider,
                        providers: { [provider]: { base_url: baseUrl, api_key: apiKey } }
                    })
                });

                var resp = await fetch('/api/settings/detect/' + provider, { method: 'POST' });
                var data = await resp.json();

                var sel = document.getElementById('model');
                sel.innerHTML = '';
                if (data.available_models && data.available_models.length > 0) {
                    data.available_models.forEach(function(m) {
                        var opt = document.createElement('option');
                        opt.value = m;
                        opt.textContent = m;
                        sel.appendChild(opt);
                    });
                    status.className = 'status success';
                    status.textContent = 'Found ' + data.available_models.length + ' model(s)';
                } else {
                    var opt = document.createElement('option');
                    opt.value = '';
                    opt.textContent = '-- No models found --';
                    sel.appendChild(opt);
                    status.className = 'status error';
                    status.textContent = 'No models detected. Check your connection.';
                }
            } catch(e) {
                status.className = 'status error';
                status.textContent = 'Error: ' + e.message;
            }

            btn.disabled = false;
            btn.innerHTML = 'Detect Models';
        }

        async function saveSettings() {
            var status = document.getElementById('settingsStatus');
            var provider = document.getElementById('provider').value;
            var model = document.getElementById('model').value;
            var baseUrl = document.getElementById('baseUrl').value;
            var apiKey = document.getElementById('apiKey').value;
            if (provider === 'custom') baseUrl = document.getElementById('customUrl').value;

            try {
                await fetch('/api/settings', {
                    method: 'PUT',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({
                        ai_provider: provider,
                        ai_model: model,
                        providers: { [provider]: { base_url: baseUrl, api_key: apiKey } }
                    })
                });
                status.className = 'status success';
                status.style.display = 'block';
                status.textContent = 'Settings saved!';
                setTimeout(function() { status.style.display = 'none'; }, 3000);
            } catch(e) {
                status.className = 'status error';
                status.style.display = 'block';
                status.textContent = 'Failed to save: ' + e.message;
            }
        }

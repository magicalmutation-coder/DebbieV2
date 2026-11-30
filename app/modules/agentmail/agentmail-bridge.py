# modules\agentmail\agentmail-bridge.py
#
# IMAP + SMTP for the agent's own email address. Called by the agentmail.psm1
# routes and tools, one invocation per action, JSON on stdout:
#
#   agentmail-bridge.py check [--limit N]     list the newest messages
#   agentmail-bridge.py send                  read the JSON payload from stdin
#
# The credentials come from Settings > Agent comms (config), passed as environment
# variables so they never appear on a command line.

import imaplib, email, json, smtplib, ssl, sys, os
from email.header import decode_header
from email.mime.text import MIMEText
from email.utils import formatdate

def decode_hdr(raw):
    if not raw:
        return ""
    parts = decode_header(raw)
    out = []
    for data, charset in parts:
        if isinstance(data, bytes):
            out.append(data.decode(charset or "utf-8", errors="replace"))
        else:
            out.append(data)
    return "".join(out)

def check(provider_cfg, limit):
    host = provider_cfg.get("imap_host", "")
    port = int(provider_cfg.get("imap_port", 993))
    user = provider_cfg.get("imap_user", "")
    pw = provider_cfg.get("imap_pass", "")
    if not host or not user or not pw:
        print(json.dumps({"ok": False, "error": "agent comms is not configured (Settings > Agent comms)"}))
        return

    ctx = ssl.create_default_context()
    conn = imaplib.IMAP4_SSL(host, port)
    conn.login(user, pw)
    conn.select("INBOX", readonly=True)
    _, data = conn.search(None, "ALL")
    ids = data[0].split()
    recent = ids[-limit:] if len(ids) > limit else ids
    messages = []
    for mid in reversed(recent):
        _, msg_data = conn.fetch(mid, "(RFC822)")
        msg = email.message_from_bytes(msg_data[0][1])
        messages.append({
            "from": decode_hdr(msg.get("From", "")),
            "subject": decode_hdr(msg.get("Subject", "")),
            "date": msg.get("Date", ""),
            "snippet": (msg.get("Body", "") or "")[:200],
        })
    conn.logout()
    print(json.dumps({"ok": True, "count": len(messages), "messages": messages}))

def send(provider_cfg, payload):
    to = payload.get("to", "")
    subject = payload.get("subject", "")
    body = payload.get("body", "")
    if not to or not subject:
        print(json.dumps({"ok": False, "error": "to and subject are required"}))
        return
    host = provider_cfg.get("smtp_host", "")
    port = int(provider_cfg.get("smtp_port", 587))
    user = provider_cfg.get("smtp_user", "")
    pw = provider_cfg.get("smtp_pass", "")
    if not host or not user or not pw:
        print(json.dumps({"ok": False, "error": "agent comms is not configured (Settings > Agent comms)"}))
        return
    from_addr = provider_cfg.get("address", user)
    display = payload.get("display_name", from_addr)
    msg = MIMEText(body, "plain", "utf-8")
    msg["Subject"] = subject
    msg["From"] = f"{display} <{from_addr}>"
    msg["To"] = to
    msg["Date"] = formatdate(localtime=True)

    ctx = ssl.create_default_context()
    try:
        server = smtplib.SMTP(host, port, timeout=30)
        server.starttls(context=ctx)
        server.login(user, pw)
        server.sendmail(from_addr, [a.strip() for a in to.split(",")], msg.as_string())
        server.quit()
        print(json.dumps({"ok": True, "sent_to": to, "subject": subject}))
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))

if __name__ == "__main__":
    cfg = json.loads(os.environ.get("AGENTMAIL_CFG", "{}"))
    cmd = sys.argv[1] if len(sys.argv) > 1 else "check"
    if cmd == "check":
        limit = int(os.environ.get("AGENTMAIL_LIMIT", "10"))
        check(cfg, limit)
    elif cmd == "send":
        payload = json.loads(os.environ.get("AGENTMAIL_PAYLOAD", "{}"))
        send(cfg, payload)
    else:
        print(json.dumps({"ok": False, "error": "unknown command: " + cmd}))

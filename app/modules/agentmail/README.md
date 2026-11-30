The agent's own mailbox, connected through the same app registration the operator
uses. The token store is per account (graph-tokens-agent.json, DPAPI), the access
cache is keyed by profile, and the mail/calendar tools take an optional account
argument (me = the operator, agent = the agent's own). The Files tab stays on the
operator's OneDrive; the agent's drive is reachable to tools but not yet browsable.
See docs/agent-mail-accounts.md for the full picture.

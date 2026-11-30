# app registrations and accounts for the agent's own mailbox

The same app registration works for any Microsoft account - the operator just signs
in with the agent's account instead of their own. No second registration needed.

## What the agent needs

1. A Microsoft account for the agent (a fresh @outlook.com is free).
2. The same app registration the operator uses (Settings > Microsoft 365): the
   client ID, client secret, tenant and redirect URI are already set. The tenant must
   be `common` and the registration's sign-in audience must include **personal
   Microsoft accounts**, or a personal @outlook.com login is refused.

## Connecting

1. Open /graph, switch the account pill to **Agent**, press connect, sign in with
   the agent's Microsoft account. The tokens land in graph-tokens-agent.json
   (DPAPI, separate from the operator's).
2. Settings > **Agent comms**: provider `m365`, the address, and a display name.
   (For any other mail host use provider `imap` and fill in the IMAP/SMTP fields
   instead - no Microsoft account is involved.)
3. The profile page (Settings > Me and security > Contact) records the address
   with purpose: agent, so the agent knows which address is its own.

## What works once connected

- mail_send, mail_digest, mail_read, mail_search and calendar_list with
  account=agent - the agent's own mailbox, separate from the operator's.
- agentmail_check / agentmail_inbox / agentmail_send / agentmail_reply - the
  agent's own conversations, in its own voice, on its own address.
- **The Files tab follows the account pill.** Every file-manager call goes through
  the page's `api()`, which appends `account=`, so switching the pill to Agent
  browses the agent's OneDrive (its `poweragent-backup\` folder is there after a
  backup) and Me browses yours. There is no separate Files view to wire up.
- agent_backup - zips `workspace\`, `notes\` and `skills\` (minus the trash and logs,
  never a secret) and uploads it to the agent's OneDrive under `poweragent-backup\`.

## The conversation loop

`agentmail_reply` is how the agent answers as itself. The routine `email-replies`
(owned by `modules\agentmail`, created by its `syncFunction`) polls the mailbox and
answers mail from a **conversational contact**:

- The primary user's own addresses come from the profile and are always answerable.
- Anyone else is added with `agentmail_contact_set` (or the table on
  Settings > Agent comms) as `always`, `mention` or `off`.
- Only mail newer than `agentcomms.maxAgeHours` (default 24) is answered, no more
  than `agentcomms.maxRepliesPerDay` (default 20) a day, and each message is marked
  handled in `jobs\email-state.json` so it is answered once.
- Outlook puts mail from a new sender in **Junk Email**, so the poll reads the inbox
  and junk both.

## What does not work yet

- A second mailbox needs the same OAuth consent flow as the first: the operator
  signs in once and the refresh token is stored. If the agent's account is in a
  different tenant, the tenant setting in the graph token store may need to match.

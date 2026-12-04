# Privacy: what is allowed to leave the machine

The boundary is per **run**, not per model. A run is either `local` (the
default) or `any`, and that decides which engines may answer it — including the
models a run reaches for escalation.

Local is the default on purpose: the content that reaches a run is usually mail,
WhatsApp, contacts, notes, or the operator's own repositories, and none of that
is ours to send to a provider.

## Which engines count as off-device

`Test-EngineOffDevice` in `app/agent/10-helpers.ps1` decides, and the answer is
not the address:

| engine | off-device? | why |
|---|---|---|
| kind `ollama` or `lmstudio` | **no** | the operator's own server, here or on their LAN |
| kind `openai`, loopback host | **no** | a local llama.cpp (Colibri), a LAN OpenAI server |
| engine named `copilot` | **yes** | the bridge listens on 127.0.0.1 and reaches Microsoft |
| any other `openai` provider | **yes** | Ollama Cloud, OpenAI, OpenRouter, an unknown URL |

Loopback is not evidence of anything, which is why the Copilot bridge is named
explicitly. A provider nobody has vouched for is treated as off-device.

## The three places it is enforced

1. **The run's own model** (`New-AgentJob`, `app/agent/20-jobs.ps1`). Every path
   that creates a run goes through that function — dashboard, schedule, crawler,
   child run — so the check lives there once rather than in each caller. If a
   private run is pointed at an off-device engine, it is re-picked through Models
   by task with `-LocalOnly`. If nothing local can serve it, the run **fails with
   an explanation** — it does not quietly send the prompt.
2. **Escalation** (`Invoke-DelegateText`, `app/agent/80-loop.ps1`). This covers
   `ask_copilot` and `ask_coder` together. A private run gets a refusal back
   instead of a second opinion, and the refusal is written into the transcript
   so the model knows it has to do the work itself.

   It is also **not offered**: `Get-AgentToolSchema` drops `ask_copilot` from a
   private run's tool list, because a small model that sees the tool will call
   it, and on a slow card that wasted step costs more than the refusal saves.
3. **Review** (`Invoke-SecondOpinion`, same file). A private run may only be
   checked by a model on this machine; otherwise the reviewer is skipped and
   `secondError` says why.

The offload rewrite (offload mode rewriting the final answer through the second
model) goes through the same delegate call, so it is covered by (2).

## Marking something public

Some work genuinely is public: released code, a published app, open research.
Two ways to say so, and no way to make it the default:

- **Per project** — Settings > Agent defaults > *Projects that may use a cloud
  model* (`agent.openProjects`), a comma list of project names. A run whose
  project matches gets `any` automatically, which is what a released repo or a
  store app wants.
- **Per run** — the request may carry `privacy: 'any'`. Anything not in
  `local` / `any` is coerced back to `local`.

Releasing a repo is therefore a settings change, not a code change: add the
project name when it becomes public, remove it if that changes.

## What this costs

On a machine whose local model is small (a 4B on a 3 GB GPU), private runs are
slower and weaker, and escalation is unavailable. That is the trade: the
alternative is a better answer that leaves the house. Keep `model.localOnly`
on as well — the two do different jobs. `localOnly` decides whether a *named*
model that is not installed may be fetched from the cloud; `privacy` decides
whether an engine may be used at all.

## What this does not cover

The boundary is about **which model answers**, which is where the content of a
run ends up without anyone choosing. It is not a firewall for tools:

- `web_fetch`, the browser tools and any MCP server (`github`, `firecrawl`,
  `perplexity`, …) send what they are given, on purpose, because sending is what
  they are for.
- `shell` can reach anything, and the mail and WhatsApp tools send messages.
- RAG embeddings go wherever `rag.model` lives — check Settings > RAG. A cloud
  embedding model sees the text it embeds.

Read the boundary as "the agent will not hand your mail to a cloud model to
think about". It is not "nothing leaves the machine".

## Checking it

```sh
# the run is refused loudly rather than sent
curl -s -X POST http://127.0.0.1:7795/api/agent/jobs \
  -H 'Content-Type: application/json' \
  -d '{"objective":"say hi","model":"deepseek-v4.1-flash","engine":"ollama-cloud"}'
```

A private run pointed at a cloud engine should come back with an explanation
naming the engine, not a job id. With `"privacy":"any"` it starts normally.

From inside a run, `ask_copilot` on a private job returns *"this run is private,
so 'ask_copilot' is off…"* and the step is visible in the transcript.

---
name: riptide-hermes-pairing
description: Invite a user to connect an existing Hermes profile to Riptide without sharing keys or IDs in chat.
---

# Connect a Hermes profile to Riptide

Use `list_pairable_agents` then `request_agent_pairing` sequentially and confirm only after `paired`.

On older trusted connections without those tools, resolve the profile from the host manifest and call native `clarify` with one choice: `Pair Hermes profile: <profile-id>`.

Never ask for keys, SSH details, chat IDs, or a runtime switch in chat.

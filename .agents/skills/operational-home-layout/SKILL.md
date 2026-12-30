---
name: operational-home-layout
description: Load when locating, interpreting, or changing Firstmate home, config, data, state, project, or generated runtime paths.
user-invocable: false
metadata:
  internal: true
---

# Operational home layout

Apply before locating, interpreting, or changing home, config, data, state, project, or runtime paths.
Read the relevant sections of [docs/configuration.md](../../../docs/configuration.md) before acting:

- **FM_HOME**: establish the addressed operational home and any directory overrides; shared scripts still come from the tracked code root.
  Never substitute a different home's paths; `fm-send` requires explicit `FM_HOME`.
- **Operational home layout and state**: `.env`, `config/`, `data/`, `state/`, `projects/`, and `.no-mistakes/` are private and gitignored.
  Firstmate reads projects and changes them only under `AGENTS.md`'s guarded or concrete captain-approved exceptions.
- **Generated runtime ownership**: use the producing helpers, never hand-edit generated authority, trust, locks, watcher coordination, or supervision records.
  Only the named disposable caches may be deleted at the reader's own choice; removals prescribed by a producing script or skill, such as handled Relay `x-inbox/` payloads in `fmx-respond`, follow that contract.
- **Captain Preferences**, **Operational learnings**, and **Secondmate routes**: inspect before updating private knowledge, preserve primary-authoritative read-only copies, and use the provisioning contract for inherited material.

Configuration defaults, schemas, inheritance, and runtime-file owners live in that document's named setting sections and ownership tables.
This routing skill does not grant mutation, merge, discard, or cross-home authority.

# Pleroma Press Kit

Visual identity plates, alchemical brand system, and press boilerplate for **Pleroma** — the modular, multi-harness agent-orchestration control plane for Rex and beyond.

> *Pleroma* (Πλήρωμα — "the fullness") borrows its visual and conceptual vocabulary from Gnostic cosmology and Renaissance Hermetic cartography: an ordered celestial hierarchy where calm sovereign oversight conducts diverse autonomous spirits toward completion.

---

## Plates & Assets

| File | Aspect | Recommended Use |
|---|---|---|
| `01-hero-banner.jpg` | 16:9 | GitHub README header, Open Graph / social preview card, launch announcement hero |
| `02-logo-mark.jpg` | 1:1 | App icon, GitHub avatar, Discord/Slack icon, favicon source (circular-crop safe) |
| `03-architecture-poster.jpg` | 16:9 | Cosmological architecture plate — docs overview, blog post diagram, talk slide |
| `04-archon-keyart.jpg` | 16:9 | Editorial feature illumination, release notes splash, long-form article header |
| `05-brand-sheet.jpg` | 16:9 | Brand guidelines plate — dark/light lockups, seven-color alchemical palette, core & harness sigils |

> **Out of date:** `03-architecture-poster.jpg` and `05-brand-sheet.jpg` still show the old Archon and Familiar diamonds and a Gemini · agy harness Pleroma no longer supports. Don't use them until they are remade; the role icons below replace their diamonds.

---

## Brand System

### Alchemical Palette (The Sacred Seven)

Seven tones anchor the visual system — echoing the seven classical planets and the seven Ophite Archons. The first six tokens are also compiled directly into Pleroma's SVG Seal of Completion (`pleroma/src/kamea/seal.zig`).

| Token | Hex | Role |
|---|---|---|
| **Obsidian** | `#0B0D12` | Primary nocturnal surface, terminal canvas, copperplate ground |
| **Burnished Gold** | `#D4A853` | Pleroma core, Archon hierarchy, celestial astrolabe geometry, Kamea lattice |
| **Parchment** | `#EAE4D3` | Primary typography, Codex folios, OpenCode & light print surfaces |
| **Ember** | `#D97757` | Claude Code (`claude`) Familiar accent |
| **Starlight** | `#58B8F0` | Celestial state & info accent |
| **Amethyst** | `#B388EB` | GitHub Copilot CLI (`copilot` `◈`) & extensible custom CLI harnesses (`seal.zig` custom strokes) |
| **Verdigris** | `#58B89A` | OpenAI Codex CLI (`codex` `◎`) & harmonic active-state accent |

### Core Cosmology Icons

<img src="../icons/archon.svg" height="16" alt=""> and <img src="../icons/familiar.svg" height="16" alt=""> and <img src="../icons/aeon.svg" height="16" alt=""> are the role icons: Nerd Font glyphs from the Material Design set in Rex tab titles (the pane and `pleroma status` use some of them too), and the matching SVGs in [`docs/icons/`](../icons/README.md) for pages without that font.

- **Archon** (crown, `md-crown`) — Long-lived goal orchestrator (one Rex session each; named from the seven Ophite Archons paired with Agrippa's planetary Kameas: Ialdabaoth ♄ 3×3, Iao ♃ 4×4, Sabaoth ♂ 5×5, Adonaios ☉ 6×6, Astaphaios ♀ 7×7, Ailoaios ☿ 8×8, Horaios ☽ 9×9). Only the human retires an Archon.
- **Familiar** (owl, `md-owl`) — Task-scoped worker summoned and bound to a single Archon (one Rex tab each), running any built-in, preset, or custom coding CLI harness.
- **Aeon** (four-point star, `md-star_four_points`) — Optional reviewer such as Horos, the Verifier, which decides whether a Familiar's finished work may pass.
- **Codex** — Append-only markdown ledger of notes, decisions, results, checkpoints, and file lists per Archon.
- **Quantum Kamea** — Optional Agrippa planetary magic square per Archon with genesis casts, an Engineering Oblique Strategies oracle (`pleroma_oracle`), and a deterministic SVG/ASCII **Seal of Completion** upon retirement.
- **Pluggable UI** — Decoupled presentation layer over Pleroma's local HTTP + SSE API: use the bundled OpenTUI, embed headless Ladybird inside Mac Rex, connect a custom web/native client, or run purely headless.

### Agent Harness Sigils

Pleroma is harness-agnostic. Native harnesses wire hooks and MCP automatically; preset and custom harnesses register in one command (`pleroma harness add <name>`), one `config.json` entry, or one click in the UI.

| Harness | Kind | Sigil | Accent |
|---|---|---|---|
| **Claude Code** (`claude`) | Built-in | Claude logo (`md-asterisk` in the pane) | Ember (`#D97757`) |
| **GitHub Copilot CLI** (`copilot`) | Preset | `◈` | Amethyst (`#B388EB`) |
| **OpenAI Codex CLI** (`codex`) | Preset | `◎` | Verdigris (`#58B89A`) |
| **OpenCode CLI** (`opencode`) | Preset | `⬡` | Parchment (`#EAE4D3`) |
| **Any Custom CLI** | User-defined | Custom (default `◈`) | Amethyst (`#B388EB`) |

---

## Press Boilerplate

**One-liner:**
> Pleroma is a modular, hub-and-spoke agent-orchestration control plane for macOS and Windows that keeps human attention calm while fleets of coding agents — across any CLI harness — ship work.

**Short description:**
> Built around a standalone Zig control plane with zero runtime dependencies, Pleroma brings clear Hermetic order to multi-agent engineering: long-lived **Archons** own goals and summon task-scoped **Familiars** running Claude Code, GitHub Copilot CLI, OpenAI Codex CLI, OpenCode, or any custom coding CLI. Every route is hub-enforced, every decision is preserved in an append-only **Codex** (optionally traced onto a planetary **Quantum Kamea** and sealed on completion), every human decision lands in one calm **Ask Queue**, and the UI itself is completely pluggable — from the bundled OpenTUI to embedded browser frontends inside Rex or headless operation.

**Visual guidance:**
- Prefer the dark Obsidian (`#0B0D12`) lockup for screens, decks, and social cards; use the Parchment (`#EAE4D3`) lockup for light editorial or print layouts.
- Preserve clear obsidian breathing room around `02-logo-mark.jpg` — never crop into the four cardinal diamonds.
- When depicting Familiars, represent multiple harness accents rather than a single vendor color.

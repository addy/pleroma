# Quantum Kamea & Optional QRNG Entropy

Each Archon in Pleroma is paired with one of Cornelius Agrippa's classic planetary magic squares (*De occulta philosophia* II.22), from Saturn (order 3) up to the Moon (order 9):

| Archon | Planet | Order | Magic Constant |
|---|---|---:|---:|
| Ialdabaoth | Saturn | 3×3 | 15 |
| Iao | Jupiter | 4×4 | 34 |
| Sabaoth | Mars | 5×5 | 65 |
| Adonaios | Sun | 6×6 | 111 |
| Astaphaios | Venus | 7×7 | 175 |
| Ailoaios | Mercury | 8×8 | 260 |
| Horaios | Moon | 9×9 | 369 |

---

## 1. Genesis

When an Archon is summoned:
- If `--name` is omitted, a free Archon name is drawn uniformly by lot.
- One entropy byte selects one of the square's 8 dihedral symmetries (`id`, `r90`, `r180`, `r270`, `mirror-h`, `mirror-v`, `transpose`, `anti-transpose`).
- A 1024-byte burst is cast onto the square (unbiased via rejection sampling). Per-cell binomial z-scores identify:
  - **Attractor** — cell with maximum z-score
  - **Void** — cell with minimum z-score
  - **Genesis sigil** — the number walk from Attractor to Void on the transformed square
- The `kamea_genesis` event and a `genesis` Codex entry record the transform, Attractor, Void, power (`max |z|`), any magic line hit, and entropy provenance (`anu_qrng` or `os_fallback`).

---

## 2. The Oracle (`pleroma_oracle` / `pleroma oracle`)

Agents and users can consult the Archon's Kamea in three modes:

- **`cast`:** Casts a fresh burst onto the square and reads Attractor & Void against 81 original Engineering Oblique Strategies (or against caller-supplied `--option` values).
- **`lot`:** Picks one of 2+ options with zero modulo bias (rejection sampling).
- **`seed`:** Returns a 32-byte hex seed plus an `n×n` balanced parameter matrix whose rows, columns, and diagonals share the same sum.

Every reading is logged to the Archon's Codex.

---

## 3. Codex Replay, Harmony & the Seal of Completion

- **Replay strokes:** Each Codex entry in sequence order traces cell `(i mod n²) + 1` on the square, colored by agent role/kind (Gold for Archon, Ember for Claude, Starlight for `agy`, Amethyst for custom harnesses).
- **Harmony:** Measures the share of progress entries (`result`, `decision`, `files`) across the recent window (`forming`, `harmonic`, `drifting`, `thrashing`).
- **Viewing:** Run `pleroma kamea <archon> [--replay] [--json]` or press **`k`** inside `Pleroma · UI`.
- **Seal of Completion:** Retiring an Archon deterministically renders `<shared>/codex/<archon>/seal.svg` and `seal.txt` combining the transformed square, Genesis sigil, strokes, and retirement summary.

---

## 4. Entropy & ANU QRNG Pool

Pleroma never requires an API key and never blocks on the network:

1. **Key resolution:** `PLEROMA_ANU_QRNG_KEY` env var → `<data>/anu-qrng.key` file → none (`os_fallback`). Keys are held in memory only, zeroed after use, and never logged or printed.
2. **Offline / fallback mode:** Without a key, with `PLEROMA_NO_QRNG=1`, or whenever the local pool is low, draws come cleanly from the OS CSPRNG and are labeled `os_fallback`.
3. **Background pool:** When a key is configured, `pleroma serve` maintains a 32 KiB pool in `<data>/qrng-pool.bin` (refilling in the background within a conservative daily/monthly budget of 8/day and 90/month, with exponential backoff on 429/403). Each draw consumes bytes atomically so quantum bytes are never reused across restarts.
4. **Inspection:** `pleroma doctor` reports the key source (`present (env)`, `present (file)`, or OS CSPRNG fallback) and current pool fill level.

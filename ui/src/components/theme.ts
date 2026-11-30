/** Colours for the pane (call 10 of the P5 plan). */
import type { Tone } from "../format";

export const toneColor: Record<Tone, string> = {
  asking: "#f0a830",
  working: "#6cc96c",
  waiting: "#5fb8c8",
  idle: "#d4d4d4",
  alarm: "#ff6b6b",
  resting: "#8a8a8a",
  finished: "#6e6e6e",
  review: "#c792ea",
  unknown: "#d4d4d4",
};

export const noteColor: Record<"info" | "warn" | "error", string> = {
  info: "#d4d4d4",
  warn: "#f0a830",
  error: "#ff6b6b",
};

export const ui = {
  text: "#d4d4d4",
  dim: "#808080",
  accent: "#c3a6ff",
  border: "#5a5a6e",
  focusBorder: "#c3a6ff",
  panel: "#1b1b26",
};

/** Brand palette for the Kamea view (docs/press-kit/README.md). */
export const kameaPalette = {
  obsidian: "#0B0D12",
  gold: "#D4A853",
  parchment: "#EAE4D3",
  ember: "#D97757",
  starlight: "#58B8F0",
  amethyst: "#B388EB",
};

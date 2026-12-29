# Lanes Tool

A small desktop program (Free Pascal and Lazarus) for the model "lanes" started by
`scripts/llm_lanes.sh`: start and stop presets, watch which lanes are up, chat with one
lane, and make two lanes work together (relay, review, chat).

It does not load models itself. It drives `llm_lanes.sh` and talks to the `llama-server`
processes over their OpenAI-style HTTP API on 127.0.0.1.

## Windows

| Tab | What it does |
|---|---|
| Lanes | Pick a preset, **Start**, **Stop all**. A table lists every lane with device, port, model, context and a status word (`● ready`, `◐ loading`, `○ down`). It refreshes every 3 seconds. |
| Chat | Talk to one lane. **Thinking off** sends `enable_thinking=false`, which thinking models (Qwen3, Qwen3.5, DictaLM) need for short answers. |
| Two models | Pick lane A and lane B, a mode and a question. *relay*: A answers, B post-processes (translate, summarize). *review*: B reviews A, A rewrites. *chat*: A and B talk for N rounds. |
| Settings | Path of `llm_lanes.sh`, model folder, `llama-server` path, state folder, first GPU and CPU port, ROCm switch. Saved in `~/.config/lanes_tool/settings.json`. |

Dark is the default; **Dark / Light** switches. The interface is in English, Hebrew
(right to left) and Spanish. Status is always a word and a symbol, never a colour alone.

## Build

```bash
sudo nala install fpc lazarus-ide-gtk2 lcl-gtk2     # Linux Mint 22 / Ubuntu 24.04
bash tools/lanes_tool/build.sh                       # makes tools/lanes_tool/lanes_tool
```

Use `WS=qt5 bash build.sh` with `lazarus-ide-qt5` for the Qt 5 look. The window code builds
without a `.lfm` file, so any Lazarus 2.2+ can open `lanes_tool.lpi`.

## Run

```bash
./tools/lanes_tool/lanes_tool
```

Defaults: script `~/scripts/llm_lanes.sh`, models `~/models`, ports 8180 and 8190 (8080 is often
taken). Change them in Settings.

## Files

| File | Purpose |
|---|---|
| `lanes_core.pas` | Everything that is not a window: settings, running the script, `lanes.json`, health checks, chat calls, the three two-lane modes. No LCL, so it is tested with `fpc` alone. |
| `lanes_ui.pas` | The window, built in code. Slow work runs in worker threads. |
| `lanes_i18n.pas` | The interface texts in three languages. |
| `lanes_tool.lpr`, `lanes_tool.lpi` | Lazarus project. |

## Tests

```bash
bash tests/lanes_core_test.sh
```

42 checks: JSON handling, thinking-text removal, request bodies, `lanes.json`, settings,
health states and the relay, review and chat modes against fake servers started inside the test.

## Limits

* Built and tried on Linux (GTK 2). Windows and macOS were not tried; starting presets needs
  `bash`, so there the tool would only chat with lanes started by hand.
* Replies are not streamed: the text appears when the model has finished.
* The Hebrew layout works, but a few GTK 2 widgets (tab captions, combo lists) ignore right-to-left.
* The tool stops no lane when it is closed; lanes keep running until **Stop all**.

Licence: Apache-2.0, like AI Cockpit.

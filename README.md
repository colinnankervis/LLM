# LLM

Emacs tool for talking to more than one model at once. The current program is `llm-v6/llm-session-manager.el`. It keeps named sessions, sends the buffer you are in, and can run those sessions as a pipeline.

A session is one vendor, one model, and a directory. Its display buffer is `*name*`. `*Master Set*` lists the sessions that exist. `*Log Buffer*` records sends, errors, and reasoning traces. Four vendors are built in:

| Type | Endpoint | Default model |
|---|---|---|
| `grok` | `https://api.x.ai/v1/chat/completions` | `grok-4.7` |
| `chatgpt` | `https://api.openai.com/v1/chat/completions` | `gpt-6.2-sol` |
| `claude` | `https://api.anthropic.com/v1/messages` | `claude-opus-5-5` |
| `qwen` | `http://192.168.1.20:8080/v1/chat/completions` | `qwen4` |

Defaults apply when you create a session with `C-c m`. A loaded org file uses the `:TYPE:` and `:MODEL:` written in that file. The sample configs still name `grok-4.6`, `gpt-5.6-sol`, and `claude-sonnet-5`.

Grok, ChatGPT, and Qwen share one chat-completions body (`max_completion_tokens`). Claude uses the Messages API (`max_tokens`) and asks for a summarized thinking trace. The output cap is 64000 tokens. Calls are synchronous, with a 300 second timeout. A reasoning trace, when the vendor returns one, is written to `*Log Buffer*` with the session name. It is not part of the reply.

## Setup

The file depends on Emacs `cl-lib`, `json`, and the [`request`](https://github.com/tkf/emacs-request) package.

```elisp
(load "~/LLM/llm-v6/llm-keys.el")
(load "~/LLM/llm-v6/llm-session-manager.el")
```

Load the keys file first. It reads three single-line files from `~/.emacs.d/`:

- `openai-api-key`
- `anthropic-api-key`
- `xai-api-key`

Qwen is the string `"dummy"`. The local server is expected to ignore `Authorization`. The endpoint and the model id `qwen4` are the constants in `llm-session-manager.el`.

Loading either file binds the `C-c` keys below. They are global.

## Sessions, sets, and stages

`C-c m` asks for a vendor, a model, a name, and a directory, then creates `*name*` and adds the name to `*Master Set*`.

A set is a buffer with one session name per line. `C-c S` points the set cursor at one. `*Master Set*` starts as that cursor.

A stage buffer is a list of set names, one per line. Each set is a column. Row `i` is the `i`-th name in every column, and that row is one pipe running left to right. Columns must be the same length. `C-c P` runs the matrix.

An emitter, if set, reads the current buffer once. Its reply is copied into every row. A collector, if set, receives the last column's row outputs in one concatenated prompt. Without an emitter, the current buffer is the seed. Without a collector, the last reply stays in each session's display buffer.

`C-c l` builds this from an org file, then opens a 16-window layout. The samples are:

- `pipeline-1x2.conf` — one pipe, two hops
- `pipeline-2x1.conf` — two pipes, one hop
- `pipeline-3x1.conf` — three pipes, one hop

Each sample leaves the emitter and the collector as `nil`. Loading a config clears `*Master Set*`, session metadata, standing history, and the display buffers, then recreates them from the file.

## History

Standing history is per session. A pipeline reads it and does not append. The only writers are `C-c y`, and a successful `C-c Y`.

That split is the point of a rerun. Use `C-c y` to leave a standing exchange on a session ("avoid this bug", "pseudocode only"). The next stage run replays that exchange and then sends the new input. The run's own prompt and reply are not stored. Put different notes on different sessions when two hops should not share them. A session used in two columns carries one history into both.

The display buffer is separate. Replies accumulate there until `C-c e` or `C-c E`. `C-c w` writes that buffer to `name-YYYYMMDD-HHMMSS.out` in the session directory. `C-c d` writes standing history to a `.dmp` file. History does not survive restarting Emacs.

## Keys

Lowercase is one session. Shift is the same verb on the current set.

| Key | Action |
|---|---|
| `C-c m` | Create a session |
| `C-c k` | End a session |
| `C-c s` | Select the session cursor |
| `C-c y` | Send the current buffer to that session and record the turn |
| `C-c w` | Write its display buffer to a `.out` file |
| `C-c d` | Dump its standing history to a `.dmp` file |
| `C-c S` | Select a set buffer |
| `C-c Y` | Send the current buffer to each session in the set and record each turn |
| `C-c W` | Write the set's display buffers |
| `C-c D` | Dump the set's histories |
| `C-c n` | Chain the current buffer through the set, left to right, without recording |
| `C-c e` | Erase the current buffer |
| `C-c E` | Erase the set's display buffers |
| `C-c c` | Change the selected session's directory |
| `C-c C` | Change the directory for every session in the set |
| `C-c B` | Broadcast one session's display buffer to the set, without recording |
| `C-c ,` | Select the emitter |
| `C-c .` | Select the collector |
| `C-c F` | Funnel the set into the collector |
| `C-c $` | Select the stage buffer |
| `C-c P` | Run the stage matrix |
| `C-c l` | Load an org config and lay out 16 windows |
| `C-c 6` | Create the 16-window layout |
| `C-c [` | Save that layout to register `w` |
| `C-c ]` | Restore register `w` |

## License

Copyright (c) 2026 Colin Nankervis. [PolyForm Noncommercial License 1.0.0](LICENSE).

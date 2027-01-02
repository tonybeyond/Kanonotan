# Kanonotan

A Mac app to choose, tune and serve language models that run on your own computer. *Kanonotan* means "mind" or "thoughts" in Pangasinan, a language of the Philippines.

Kanonotan has no chat: it is made for the coding agents you already use, such as Claude Code, OpenCode, Codex, Hermes and Pi. The models run on [Splash](https://github.com/incoai/splash), used as it is. GGUF models that Splash does not run can use [llama.cpp](https://github.com/ggml-org/llama.cpp), if it is installed.

**Status: early development.** What works today:

- **Search Hugging Face** for GGUF and MLX models, with a link to each model's page. Those already on this Mac are marked, and those Splash does not run say why: an architecture, a size or a format it does not know.
- **Will it run on this Mac?** Each variant is rated from its size, the context you choose and the memory Metal gives a program, before you download anything. Variants in a format Splash does not read name that format.
- **What this Mac uses now**: its memory, processor and graphics chip at the foot of the sidebar, with a button that opens Activity Monitor, and on each model's page, whether it finds room in memory at this moment, with what else is open.
- **Suggestions**: a few models Splash knows well, each in the largest variant that runs well on this Mac, the quickest for agents first.
- **Fast enough for your agents?** Claude Code sends about 26,500 tokens before your first question. The app estimates how long a model takes to read them, then replaces the estimate with the speed measured on your Mac.
- **Settings kept for each model**: context, memory, sampling, thinking, Neural Engine and more. A model can have several named sets of them, its profiles.
- **Reasoning effort that fits the model**: only the levels it knows, with its usual one. You can also impose yours on the agents.
- **Models that need approval**: your Hugging Face token is kept in the macOS keychain, and the app opens the page where you accept the terms.
- **Models you already have**: those of Ollama and LM Studio, and of any folder you add, run from where they are. You can also copy or move them, and those of Splash, to a folder of your own.
- **A second engine, llama.cpp**, for the GGUF models that Splash does not run: those already on this Mac, and those of Hugging Face whose architecture or size Splash does not take, which the app downloads itself. Splash stays the usual one; where both can run a model, its page lets you choose. With llama.cpp there is no Neural Engine, no speed-up model and no cache kept on the disk, and Hermes and Pi do not open on it.
- **Dory 2, NVIDIA's looped model**, which neither Splash nor the official llama.cpp knows yet: one button opens a script in your terminal that builds the llama.cpp made for it, from one exact revision. While it is built and when it runs, that version cannot reach other computers, nor read your folders, apart from the model. You choose how many times it goes through the model: more passes answer better, and more slowly.
- **Downloads and deletions**: one download at a time, with its progress. Splash downloads the models it runs, and Kanonotan those for llama.cpp, whose files it checks against the SHA-256 that Hugging Face states. A cancelled one goes on from where it stopped. Each model has a button that deletes its files, except Ollama's. What else the Hugging Face cache holds, such as speed-up models, is listed too.
- **The server**: start it, stop it, and see its state, memory, reading and writing speeds, how much the speed-up model helps, how much of the last prompts came from the cache, and whether the Neural Engine takes part. A speed test takes a minute at most on most models.
- **The requests, live**: a window shows each one as the model works on it, with its progress, its size, what came from the cache, and its reading and writing speeds. Reading and writing each have their own chart of the last minute. The tokens read and written since the model started are added up. With a swarm, the same window shows the requests of the other Macs, and a chart of the memory, the graphics chip and the processor of each computer.
- **The text of requests**, if you turn it on: choose a request to read what the agent sent and what the model answers, as it writes. The last 50 stay in memory only, never on the disk, and are gone when you quit. Search them for a word, or export a conversation as a Markdown file. Kanonotan then stands between your agents and Splash, which moves to the next free port; your agents keep the same address.
- **Your other computers**, if you allow them: they reach the running model through a port of its own, with a key kept in the macOS keychain, and only from private networks. One button copies the command that opens Claude Code, OpenCode or Codex there, with nothing else to set. The requests window tells which computer each request came from. The traffic is encrypted if you ask for it, with a certificate this Mac makes for itself and the command carries; without it, use a network you trust.
- **Several computers, one address**, if you turn it on: your agents keep asking this Mac, and Kanonotan passes each request to the computer that should answer it first. These can be this Mac, other Macs with Kanonotan, and any computer with LM Studio or another server that speaks OpenAI's API, a Windows PC included. It measures how fast each one reads and writes, counts what waits there, and knows who has read a conversation already. When a computer stops answering, another one takes over, unless the answer had begun. Models are never split between computers, and each can run its own. You choose how new conversations are shared: by speed, in the order of the list, or to each in turn. An agent can also ask for one computer by name, such as `kanonotan/office-pc`, in place of the model. You can keep a computer for the agents that name it: it then gets no other request.
- **A swarm of Macs**: show a code on one, type it on the other, and both know each other, with nothing else to copy; what they exchange is encrypted. Make one of them the primary, and the others refuse any direct request, even from their own apps, and tell which Mac to ask. One button downloads a model on every paired Mac that has the memory and the disk for it. The list shows the free memory, the processor and the graphics chip of each Mac, and one that is busy with something else is asked after the others. From any of them you can start, change or stop the model of another, with the engine you choose where both can run it, or let Kanonotan suggest a setup for all of them (a large model on one, quick ones on the others), and have it install its update if you allowed it there. The Requests window of each Mac also shows the PCs that the primary one knows. A Windows PC can tell its load too (experimental), with a small PowerShell script that the app saves for you (`App/macOS/kanonotan-load.ps1`).
- **The model of a PC with LM Studio**: choose it from the list of computers, and Kanonotan has LM Studio load it with a context that suits it, instead of the same one for all. With the script above, which also tells how much graphics memory each model needs, that is the longest one, up to 131,072 tokens, that leaves some of it free; without it, 32,768 at most.
- **A cache that outlives a stop**, if you turn it on for a model: what it has read is kept on the disk, encrypted by Splash, so an agent's first answer after a restart does not wait for the whole prompt again. The app shows its size and can delete it.
- **Does it use its tools?** Twenty questions that need a tool, such as reading a file, show whether a model looks before it answers or makes things up. No tool is run. The app tells which questions were missed, and you can change them, or write your own.
- **Your agents**: Claude Code, OpenCode, Codex, Hermes or Pi open in your terminal, in the folder you choose, connected to the running model. An agent in a [Lima](https://lima-vm.io) virtual machine reaches it at `http://host.lima.internal:8000/v1`, with the model name `kanonotan`.
- **One name for every model**: your agents can ask for `kanonotan`, whichever model runs. Change models without touching their settings; the model's own name works too.
- **The whole model in memory** where this Mac has the room. Otherwise the server page tells how much of it is read from the SSD.
- **Other apps**: the addresses and the model name to copy into their settings, and a note when one of them asks for a wrong model or address.
- **The menu bar**: start, change or stop a model, or change its profile, with the window closed.
- **Your last model, one click away**: Kanonotan offers to start it again when it opens, or always does it by itself.
- **Ready at login**, if you like: the app opens without its window and starts the last model.
- **New versions of Splash**: the app can tell when there is one, and run Homebrew's update in your terminal.
- **Another speed-up model**, for those who have one made for theirs.
- **Compare two models** on a question of yours. They answer one after the other, since memory rarely holds both, and you see their answers side by side, with their speeds and, if you like, how well each uses its tools. One model with two profiles works too.
- **History**: the results of the tests and comparisons are kept on this Mac, to read again or copy as a table.
- **Notifications**, if you like, when a model is ready, a download or a comparison ends, or the server stops by itself.
- **Stop when idle**, if you like, after a time without requests. Splash already frees the model's memory after 10 minutes, and loads it again for the next request.
- **Your agents can compare too**, with the `kanonotan` command (see below).

The interface is in English and French.

## Requirements

- A Mac with Apple silicon, M3 or later, and macOS 27.
- Splash: `brew install incoai/tap/splash`. The app tells when it is missing, and can run this command in your terminal.
- llama.cpp, if you want the second engine: `brew install llama.cpp`. The settings can run this command, and its update, in your terminal.
- For Dory 2, Xcode or its command line tools, and `cmake`, which Homebrew installs if it is missing.

## The `kanonotan` command

While the app is open, an agent, or you in a terminal, can list the models and compare two of them:

```bash
kanonotan models
```

```bash
kanonotan compare <model> <model> "Write a Swift function that parses a date."
```

The report comes as JSON: each model's answer, its speeds and its tool calls. `--no-tools`, right after `compare`, skips the tool test. A comparison takes several minutes, so give your agent enough time: it stops if the command is stopped. It is refused while a model runs, so it is mostly for agents that use a model elsewhere.

`kanonotan status` tells, as JSON, what each of your computers runs and uses.

### For agents, with MCP

`kanonotan mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server, which the agent starts by itself. Each of these commands adds it to one agent, for all your projects:

```bash
claude mcp add --scope user kanonotan -- kanonotan mcp
opencode mcp add --global kanonotan -- kanonotan mcp
codex mcp add kanonotan -- kanonotan mcp
hermes mcp add kanonotan -- kanonotan mcp
pi mcp add kanonotan -- kanonotan mcp
```

They were tried with Claude Code 2.1, OpenCode 2.5, Codex 0.180, Hermes 1.0 and Pi 1.12.

| Tool | What it does |
| --- | --- |
| `swarm_status` | Lists your computers: the model each runs, its context, speed and load, and the other models it holds |
| `ask` | Puts a question to one of them, or to the one that should answer first |

Nothing is started, stopped or downloaded from there. What `swarm_status` tells, the names of your computers included, goes to the agent, and so to the provider of its model.

The app's settings give the line that installs the command. It is a link to the app's own program.

## Build

You need Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. In `project.yml`, replace `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` with your own.
2. Run `scripts/run.sh`. It runs the tests, builds the app, installs it in `~/Applications` and opens it.

`scripts/release.sh` makes a notarized disk image in `dist/`. It needs a Developer ID certificate. It can also make a signed update feed: see the top of the script.

| Folder | Content |
| --- | --- |
| `App/macOS` | The app, in SwiftUI |
| `Packages/KanonotanKit` | Hugging Face client, memory estimate, settings, keychain, local models, downloads, servers, with their tests |

## Privacy

Kanonotan talks to huggingface.co and to the server on your Mac, which only your Mac can reach. Splash downloads its models from Hugging Face, and the app those for llama.cpp. The token goes to Hugging Face only, from the app and from Splash during a download; neither the server nor the agents get it, and it is never written to a file. If you share requests between your computers, their text goes to the computers you added, and only those. Without encryption, Kanonotan sends it to private networks only. The keys of these computers are kept in the macOS keychain. Paired Macs tell each other, always encrypted, their name, their private addresses, their models and version, what they use of their memory and chips, and the sizes, times and speeds of their requests, never their text; your Hugging Face token never goes from one to another. The `kanonotan` command reaches the app through a socket in your own library folder, which other users of the Mac cannot open. There is no tracking. The history of tests and comparisons, with the questions and answers of the comparisons, is a file in your own library folder, which you can empty from the app. The text of your agents' requests is kept in memory only, and only if you turn it on; an export is a file you save yourself. For a request from another computer, the app asks your network for that computer's name. To know the latest version of Splash, the app reads its Homebrew formula on raw.githubusercontent.com: when you ask, or once a day if you turn it on. A build whose settings name an update feed also asks that address for new versions, through [Sparkle](https://sparkle-project.org): when you ask, or once a day if you accept it. A build from this source names none.

## Known limits

- The requests window shows sizes and speeds, not the text of the requests, which Splash does not give. For a PC, or a Mac with an older Kanonotan, it only shows the requests that pass through the shared address of this Mac; the writing speed of a PC is counted from the pieces of the answer as they arrive. Splash reads prompts in large blocks: with a slow model, the reading speed may take half a minute to show.
- The memory rating is an estimate: the weights, the conversation cache and 2 GB for the rest. It counts the whole model as held in memory, so it is stricter than Splash for models that Splash can partly read from the SSD.
- The waiting time is a rough estimate until the model has run, drawn from two models measured on one M3 Pro. It counts the GPU cores but not their generation, so newer chips should do better.
- The Neural Engine helps to read long prompts, with dense models only. Splash does the rest on the GPU, and leaves only small steps to the CPU.
- The tool test is short, and its result can change by one or two from one run to the next. A score with your own questions is marked, and is not to be compared with the others. It says nothing of how good the code is.
- With one name for every model, an agent does not see which one answers, nor that a new one has a shorter context. The Server page shows both.
- Between several computers, Kanonotan compares speeds, not the quality of the models. A conversation can move from one model to another, and a request that already waits on a computer stays there. The speed is measured with three short requests when a computer is idle, when its model changes, and now and then while you use it. Until then, or if it fails, that computer comes after those whose speed is known. A server that does not tell its context, as Kanonotan, LM Studio, llama.cpp and vLLM do, is not measured: the order of the list then decides.
- The address shared by several computers answers on this Mac only, unless this Mac is the primary of a swarm: then its network address does the same for the others. Sharing was tried with Kanonotan and LM Studio, over NetBird.
- Only Macs with Kanonotan 0.17 or later can be paired. Other computers, such as a PC with LM Studio, are added by their address: they take their share of the requests, but still answer whoever asks them directly.
- The lock of a secondary Mac prevents mistakes, not malice: a program on that Mac can still find the port of Splash itself.
- A Mac takes part in one swarm at a time. Models that ask you to accept their terms need your Hugging Face token on each Mac.
- A comparison asks without reasoning, as the tool test does, and stops an answer at 1,500 tokens. With the tool test, it shows whether a model asks for the right tool, not how it does in long work.
- Splash does not use the MTP heads of a model, and speeds up writing with a small model of its own. The app marks the `-mtp` variants and does not pick them by default.
- Splash loads certain sizes of each architecture, from about 27 billion parameters: Qwen3.8-27B, but no Qwen3.5-4B. The app marks the others from what Hugging Face states, and Splash checks each model before it downloads its weights.
- For a GGUF model that Splash does not know, Kanonotan downloads the file itself, to the Hugging Face cache, and llama.cpp runs it. Only the first start tells whether llama.cpp knows the model. It was tried with llama.cpp 1.2.0.
- Dory 2 was tried with its 4B model only, in the Q4_K_M and Q8_0 variants. Left on automatic, it makes two passes, answers one request at a time and stops thinking after 2,048 tokens.
- Models live in the Hugging Face cache, `~/.cache/huggingface`. An app opened from the Finder does not see the variables of your shell, such as `HF_HUB_CACHE` or `SPLASH_DATA_DIR`.
- Kanonotan looks for Ollama's models in the folder that `OLLAMA_MODELS` gives in your terminal, or else in `~/.ollama/models`, and for LM Studio's in the folder of its settings. If yours are elsewhere, on another disk for example, add that folder in the settings.
- A model from another app needs the small speed-up model of its family, which Splash does not make optional. The app offers to download it, once.
- Kanonotan never deletes Ollama's files, since several of its models can share one. After a copy, use `ollama rm`.
- Splash 1.9 leaves behind the large files of a model that came from the newer `hf` tool. Kanonotan removes them after a deletion, unless another model uses them.

## Credits

[Splash](https://github.com/incoai/splash) by its authors, under the Apache License 2.0. Kanonotan is an independent project, and does not include it.

## License

[MIT](LICENSE)

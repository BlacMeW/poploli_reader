# Poploli Reader

A Flutter ebook reader with **interactive AI translation**. Import EPUB or TXT
books, tap any paragraph to translate it on the fly, or translate whole
chapters — powered by any OpenAI-compatible LLM API.

## Features

- 📚 **EPUB & TXT import** — pick files with the system picker; EPUB parsing
  (container.xml → OPF → spine) is implemented with a built-in minimal zip
  reader (stored + deflate), no native dependencies.
- 🌐 **Tap-to-translate** — long-press/tap a paragraph to translate it into
  your target language via AI; translations are cached per chapter so cached
  ones render instantly offline.
- 📖 **Chapter translation** — translate an entire chapter in one request.
- 💬 **Ask AI** — ask a follow-up question about the selected paragraph.
- ⚙️ **Configurable AI backend** — base URL, API key and model for any
  OpenAI-compatible endpoint (OpenAI, OpenRouter, Ollama, LM Studio, …) with
  quick presets.
- 🔤 **Typography controls** — font size, line height, margins, theme
  (light/dark/sepia).
- 🌍 Default target language: Vietnamese (configurable in Settings).

## Architecture

| Path | Purpose |
| --- | --- |
| `lib/models/` | Book/chapter/paragraph models + JSON persistence (shared_preferences) |
| `lib/services/book_parser.dart` | EPUB/TXT parsing, minimal zip reader, HTML → paragraphs |
| `lib/services/llm_client.dart` | OpenAI-compatible chat completion client |
| `lib/services/settings_repository.dart` | Persisted app + AI settings, translation cache |
| `lib/state/app_state.dart` | Provider-based global state |
| `lib/screens/` | Library, reader, settings screens |

## Getting started

```sh
flutter pub get
flutter run
```

## Configure the AI

Open **Settings** and set:

- **Base URL** — e.g. `https://api.openai.com/v1` or `http://localhost:11434/v1` (Ollama)
- **API key** — required for hosted providers
- **Model** — e.g. `gpt-4o-mini`, `qwen2.5:7b`

Translations are sent through the standard `/chat/completions` endpoint.

## Tests

```sh
flutter test
```

Unit tests cover TXT parsing (chapters by headings/blank lines), EPUB
parsing (a minimal stored-zip EPUB built in-test), and the LLM client's
request/response handling.

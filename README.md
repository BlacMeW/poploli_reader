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
- 📖 **Page translation** — translate only the page being read, one sentence
  at a time, each shown as soon as it is ready; turning the page moves the translation to the new page.
- 🈯 **Line-by-line bilingual view** — every sentence with its translation right
  below it; side-by-side columns and a translation card are also available.
- 🎭 **ရသ / သုတ book types** — fiction and non-fiction rules per book, with voice,
  rhythm, diction, readership, technical-term and numeral options.
- 👆 **Page turning** — swipe left/right, the Previous / Next buttons, or the
  arrow keys.
- 💬 **Ask AI** — ask a follow-up question about the selected paragraph.
- ⚙️ **Configurable AI backend** — base URL, API key and model for any
  OpenAI-compatible endpoint (OpenAI, OpenRouter, Ollama, **oMLX**, LM Studio, …)
  with quick presets and a **Test connection** button.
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
The settings screen has a **Test connection** button that verifies the
current (unsaved) values with a tiny chat request before you save.

### Using oMLX (local Apple Silicon inference)

[oMLX](https://github.com/jundot/omlx) serves OpenAI-compatible APIs locally.

1. Start the server (defaults to `http://127.0.0.1:8000`):

   ```sh
   omlx serve
   ```

2. In **Settings**, tap the **oMLX (local)** preset — it fills in
   `http://localhost:8000/v1` and a placeholder API key (oMLX optionally
   accepts `--api-key`, otherwise it is ignored).
3. Tap **Fetch models** — the app queries the server's `GET /models`
   endpoint and shows a picker of loaded model ids; tap one to fill in
   the **Model** field. (You can also type a model id manually: it is the
   name of a model subdirectory under `~/.omlx/models`.)
4. Tap **Test connection**, then save.

Both tap-to-translate and Ask AI use the same client, so all AI features work
against oMLX. Note: oMLX must run on the same device as the app (localhost).

## Tests

```sh
flutter test
```

Unit tests cover TXT parsing (chapters by headings/blank lines), EPUB
parsing (a minimal stored-zip EPUB built in-test), and the LLM client's
request/response handling.

<img src="Resources/logo.svg" alt="AI Balance logo" width="120">

# ai-provider-balance-indicators

macOS 14+ menu bar indicator: `[Claude] 59%  [OpenAI] 20%  [DeepSeek] $4.20` — each provider shown by its company logo (black/white to match the menu bar, SVGs in `Resources/`).

- **Claude** — % left on your Claude plan, read from Claude Code's Keychain login (`/api/oauth/usage`).
- **Codex** (OpenAI logo) — % left on your ChatGPT/Codex plan, read from `~/.codex/auth.json` (`/backend-api/wham/usage`).
- **DeepSeek** — account balance from `api.deepseek.com/user/balance`. Set the key via the menu → "Set DeepSeek API Key…" (stored in Keychain).

The bar shows the 5-hour window (or the weekly one once it is used up); click it for both windows with reset times. Turns orange ≤25%, red ≤10%, `!` on error. Refreshes every 5 min and on wake.

```sh
./build.sh --install   # build, copy to ~/Applications, launch
"build/AI Balance.app/Contents/MacOS/AIBalance" --print   # one-shot terminal output
```

Enable "Launch at Login" from the menu.

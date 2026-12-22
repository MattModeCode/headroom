# Headroom

A small macOS menu bar app that shows how much of your ChatGPT, Claude, Antigravity and Gemini limits you have left, and when they reset.

<img src="docs/panel.png" width="320" alt="Headroom's panel, listing the percentage left and reset time for each provider's 5-hour and weekly limits">

The menu bar shows the lowest limit you have left, with that provider's icon. Limits that are already used up are skipped unless nothing else is left. Click a provider's name in the panel to pin it to the menu bar instead.

## Install

Needs macOS 14 or later and Xcode 16 or later.

```sh
git clone https://github.com/MattModeCode/headroom.git
cd headroom
./build.sh
mv build/Headroom.app /Applications/
open /Applications/Headroom.app
```

To start it when you log in, add it under System Settings > General > Login Items.

The build is signed ad hoc by default. Set `SIGN_IDENTITY` to a certificate name so the keychain recognizes the app after you rebuild it.

## Where the numbers come from

| Provider | Source | Needs |
|---|---|---|
| ChatGPT | Codex's session logs in `~/.codex/sessions` | Codex, used on this Mac |
| Claude | `claude -p /usage` | Claude Code, signed in |
| Antigravity | `agy usage --json` | Antigravity CLI, signed in |
| Gemini | The query behind gemini.google.com/usage | Signing in to Google from the panel |

Good to know:

- ChatGPT shows Codex limits, not message caps in regular chats. The number only updates when Codex runs on this Mac.
- Claude shows the 5-hour and all-models weekly limits, not limits for a single model.
- Gemini uses an undocumented query that Google can change at any time. Reading limits from a signed-in account has not been tested yet.

## Privacy

There is no analytics and no server. Headroom never reads your Claude, Codex or Antigravity sign-ins. Your Google session is stored in your login keychain and sent only to gemini.google.com. Right-click Gemini in the panel to sign out.

## Resource use

Measured on one Mac: about 24 MB of memory before the panel is first opened and 40 to 50 MB after, with a brief peak of about 160 MB the first time it opens. The app sleeps between refreshes.

Refreshes run every 5 minutes (30 for Antigravity) and when you open the panel. The Claude and Antigravity tools run for a few seconds at low priority, using about 230 to 250 MB each while they do.

## Tests

```sh
swift test
HEADROOM_LIVE=1 swift test --filter testLive   # also reads the real sources on this Mac
```

## Credits

The Gemini query was identified by [CodexBar](https://github.com/steipete/CodexBar), which supports many more providers.

Not affiliated with OpenAI, Anthropic or Google.

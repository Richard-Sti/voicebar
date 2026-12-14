# VoiceBar

Menu-bar dictation for macOS using Whisper: on [Groq](https://console.groq.com) (model chosen in Settings) until its free-tier limit is reached, then Whisper Large V3 locally with [whisper.cpp](https://github.com/ggml-org/whisper.cpp) on the Mac's GPU. Press a shortcut, speak, and the text is pasted into the focused window.

Originally a fork of [williamjameshandley/linux-voice](https://github.com/williamjameshandley/linux-voice) by Will Handley; now developed independently.

## Install

Needs the Xcode Command Line Tools (`xcode-select --install`) and CMake (`brew install cmake`). The first build fetches and compiles whisper.cpp (pinned in `macos/whisper.sh`).

```bash
git clone https://github.com/Richard-Sti/voicebar
cd voicebar
macos/build.sh                 # builds and installs ~/Applications/VoiceBar.app
open ~/Applications/VoiceBar.app
```

Then download the local model's weights once (3.1 GB) and check them against the [published SHA-256](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-large-v3.bin):

```bash
mkdir -p ~/Library/Application\ Support/VoiceBar/Models && cd "$_"
curl -fL -o ggml-large-v3.bin.part https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin
echo "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2  ggml-large-v3.bin.part" | shasum -a 256 -c &&
    mv ggml-large-v3.bin.part ggml-large-v3.bin
```

The weights stay outside the app, so rebuilding does not download them again. If they are missing, VoiceBar keeps the recording and asks for the file instead (it verifies the checksum before using it).

1. Open **Settings** from the menu-bar microphone and enter a Groq API key ([free](https://console.groq.com)), or choose **This Mac only** to keep all audio on the Mac.
2. Allow VoiceBar under System Settings › Privacy & Security › **Accessibility** (needed to paste) and **Microphone**.
3. Optionally turn on **Launch at login**.

### Keeping permissions across rebuilds

macOS ties the Accessibility and Microphone grants to the code signature. `build.sh` signs with a self-signed certificate named "VoiceBar Local Signing" if one is in your login keychain; otherwise it signs ad hoc and the grants are lost on every rebuild. Create the certificate once:

```bash
cat > /tmp/vb.cnf <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = VoiceBar Local Signing
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/vb.key -out /tmp/vb.pem -days 3650 -config /tmp/vb.cnf
/usr/bin/openssl pkcs12 -export -inkey /tmp/vb.key -in /tmp/vb.pem -out /tmp/vb.p12 -passout pass:vb -name "VoiceBar Local Signing"
security import /tmp/vb.p12 -k ~/Library/Keychains/login.keychain-db -P vb -T /usr/bin/codesign
rm /tmp/vb.key /tmp/vb.p12
```

## Usage

All shortcuts are set in Settings (click a field and press the keys). Defaults:

| Shortcut | Action |
|----------|--------|
| `Cmd+Shift+Space` | Dictate |
| `Cmd+Shift+Ctrl+Space` | Dictate, then press Return |
| `Cmd+Shift+J` | Dictate, wrapped in a template such as `\rs{...}` (`...` is the dictation; type it in the menu bar or Settings) |
| `Cmd+Shift+K` | Insert the empty wrapper and move the cursor to its `...` (or `…`) placeholder, without recording |
| `Cmd+Shift+H` | Send a spoken edit to one paired VS Code session |
| `Esc` | Discard a recording or cancel an edit before handoff |

### Editing with an existing session

Run `./vscode/install.sh` (requires Python 3 and the `code` command). In a trusted local VS Code window, run **VoiceBar: Pair Editing Session** from the Command Palette. Select an integrated Claude Code terminal running in the paper folder or enter a Codex thread UUID from `/status` → Session. The extension expects the selected CLI in `~/.local/bin`. Pairing lasts for this window until disconnected or reloaded. Click the status bar ID to change it, or run **VoiceBar: Disconnect Editing Session**.

Save the file, select one passage and press **⌘⇧H** to start and again to finish (or hold and release in hold mode). Keep the selection and window unchanged. Claude can be working. VoiceBar submits the request as the next message in the paired terminal. Keep the input line empty and resolve any approval prompts first. A terminal with unfinished input can append the request to that input. Check the session for approval prompts and inspect the file diff. The agent edits the saved file using its own permissions. Escape cannot recall a delivered instruction and editor Undo may not undo an external change.

VoiceBar sends audio through the configured transcription path. The paired agent receives the file path, range, selected text and instruction via a private request file under `~/Library/Application Support/VoiceBar/Edits`. The extension schedules deletion after ten minutes and cleans stale requests on activation. A delayed session may miss the request. The session can retain the content in its history. Local transcription alone does not make the edit local.

After an upgrade, check the version beside the paired ID. If it is missing or outdated, save your work and use **Developer: Reload Window**, then pair again. **View → Output → VoiceBar** shows the last delivery stage without the selected text or transcript. Submission is not confirmation that the agent applied the edit.

Run `node vscode/test.js` for offline pairing checks.

### Wrappers

The empty-wrapper shortcut uses the same **Wrap in** setting: `\rs{...}` inserts `\rs{}` with the cursor inside the braces.
Without a placeholder, the cursor stays at the end.
It is ignored while recording or processing; insertion replaces any selected text, just like paste.

By default a dictation shortcut starts recording and pressing it again stops; Settings can switch to hold-to-talk.

- **Vocabulary hint** (Settings) helps Whisper with names, jargon and British spelling.
- **Spoken language:** choose **English** or **Czech** at the top of the microphone menu; the tick marks the current choice. Settings also offers automatic detection.
- **Keep microphone ready** keeps the mic open between recordings so the first word is never clipped.
- **Bluetooth headphones:** VoiceBar records from the Mac's built-in microphone when the default input is a Bluetooth headset, since opening the headset's microphone switches it to its call profile and degrades whatever is playing. Other inputs are used as they are.
- **Groq, then this Mac:** dictations go to Groq first. When Groq refuses one for its rate limit, that dictation and every one after it run on the Mac until the time Groq gives for retrying (an hour if it gives none). Without a network, or if Groq fails otherwise, single dictations run locally. The top of the menu says which one transcribed the last dictation and which mode is active.
- **Memory:** the local model takes about 3.5 GB while loaded. It loads on the first local dictation (a second or two once the file is cached, longer after a reboot) and is released after 10 minutes unused.
- **Recovery:** if a transcription fails or the weights are missing, the audio is kept on disk and the menu offers to retry it.

The Groq key lives in the Keychain; other settings in the app's preferences.

## Troubleshooting

- **Shortcut does nothing:** check Accessibility permission; remove and re-add VoiceBar after a macOS update or an ad-hoc rebuild. Secure Input (a focused password field, `sudo` in a terminal) blocks global shortcuts.
- **Text not appearing:** text is pasted with `Cmd+V`, so apps that block paste will not receive it.

## Development

```bash
macos/check.sh             # offline self-check
macos/check.sh --mic       # also test recording
macos/check.sh --model     # also transcribe speech from `say` with the local weights
macos/check.sh --groq      # also transcribe it on Groq (key from ~/.config/voicebar/config.toml)
```

## Python script (legacy)

`voicebar.py` is the original cross-platform script (Linux X11 and macOS) that VoiceBar grew out of. It is configured through `~/.config/voicebar/config.toml`, which VoiceBar also imports once on first launch. Run it with `uv run python voicebar.py`; do not run it alongside the app, or both will react to the same shortcuts.

## License

MIT

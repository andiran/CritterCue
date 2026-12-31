# CritterCue · 桌邊小動物

A pixel pet that shows what Claude Code is doing, whichever desktop you are on

[繁體中文](README.zh-TW.md) · [Get started](#get-started) · [Privacy](#privacy) · [Security](SECURITY.md) · [Changes](CHANGELOG.md)

A small native macOS companion for Claude Code. The pet floats above every desktop and full-screen app, so you can see from anywhere whether Claude Code is working, finished or waiting for you. The interface is in English and Traditional Chinese.

![The 12 pets](docs/pets.png)

> [!NOTE]
> This is an unofficial personal project. It is not affiliated with or endorsed by Anthropic.

## What the pet tells you

![A pet in each of the six states](docs/states.png)

The bubble shows what is happening, the folder and the elapsed time. With several sessions open, it lists up to four and counts the rest, and the pet acts out the most urgent one.

| Action | Result |
| --- | --- |
| Drag | Move the pet |
| Click | Open the Claude desktop app |
| Right-click | Menu |

The right-click menu lets you:

- **Choose a Pet**: classic cat, cat, dog, brown bear, panda, chick, otter, owl, seal, leopard, deer or raccoon
- **Pet Size**: small, medium, large or extra large
- Turn the progress bubble, wandering, opening at login and the connection to Claude Code on or off
- **語言 / Language**: English or Traditional Chinese. Until you choose, the app uses Traditional Chinese on a Mac set to Chinese, and English on any other.

## Every animal moves its own way

![How each pet moves](docs/walking.gif)

The dog trots, the leopard stalks, the seal heaves itself along on its belly and the owl flies. The pet stands still while Claude Code waits for your answer, for 20 seconds after it finishes, while the pointer is over it, and when Reduce Motion is on.

## Get started

**There is no prebuilt app to download. You build CritterCue from source on your own Mac.** GitHub's "Download ZIP" contains the source code only.

You need macOS 13 or later, an up-to-date Claude Code (terminal or the Code tab of the Claude desktop app), and Apple's Command Line Tools. The full Xcode app is not required. If you don't have the tools yet, run this in Terminal and wait for the installation to finish:

```sh
xcode-select --install
```

CritterCue is built for both Apple silicon and Intel Macs, but it has not been run on an Intel Mac or macOS 13 yet.

### 1. Get the source

With Git:

```sh
git clone https://github.com/andiran/CritterCue.git
cd CritterCue
```

Or choose **Code → Download ZIP** on this page, open the ZIP, then:

```sh
cd ~/Downloads/CritterCue-main
```

### 2. Build and install

```sh
sh build.sh --install
```

This installs CritterCue in the Applications folder of your home folder (`~/Applications`), or replaces the copy in `/Applications` if there is one, and opens it.

### 3. Connect to Claude Code

On first launch the pet asks whether to connect. Choose **Connect**, then start a new Claude Code session.

## Update

New pets and fixes arrive as source code. In the project folder, run:

```sh
git pull
sh build.sh --install
```

If you used Download ZIP, download the source again and repeat step 2. Your pet, its size and the connection to Claude Code are kept.

The app never goes online, so it cannot tell you about updates. See [Changes](CHANGELOG.md) for what is new.

## Privacy

- **Stored** — For each session: its state, tool name, folder name, times, process ID and session ID, in `~/Library/Application Support/CritterCue`. Prompts, commands and file contents are never stored.
- **Settings** — With your consent, the app adds [hooks](https://code.claude.com/docs/en/hooks) to `~/.claude/settings.json`. It first saves a copy next to it as `settings.json.crittercue-backup`. Your other settings stay the same, but the file is reformatted and its keys are sorted.
- **Network** — None. There are no analytics, accounts or uploads.

## Uninstall

1. Right-click the pet and turn off **Connect to Claude Code**, and **Open at Login** if it is on. Do this first, so the hooks are removed.
2. Choose **Quit CritterCue**.
3. Move CritterCue from Applications to the Trash. To remove its data too, delete `~/Library/Application Support/CritterCue`.

## Development

`pet.swift` is the app, including all the artwork. `hook.swift` is the helper that Claude Code's hooks run.

```sh
sh build.sh
sh Tests/run.sh
```

The tests use a temporary folder and never touch your own settings. Builds are signed ad hoc, not with a Developer ID, and are not notarized by Apple.

## License

[MIT](LICENSE) © 2026 Andiran. Claude is a trademark of Anthropic.

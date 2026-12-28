# 🎬 VidRift CLI (`vidrift`)

Lightweight, app-like **Termux CLI** for browsing **Movies, TV Series & Anime** using **`embed.vidrift.net`** — opens straight in your browser with automatic **Hindi subtitles (`?sub=hi`)** and **0 MB disk cache**.

## Features (v3)
- **Unified Global Search:** Searches Movies, TV Series & Anime *in parallel* inside one `fzf` menu (`[MOVIE]`, `[SERIES]`, `[ANIME]`).
- **Instant Continue (`vidrift -c`):** Resumes your last watched movie or episode in 1 command.
- **Details Card Before Play:** Shows **Title, Year, Rating, Length/Runtime, Genre, and Plot/Synopsis** before opening (press `Enter` to play, `b` to go back).
- **Real Episode Lists & Titles:**
  - **TV Series:** Full season & episode names via Cinemeta (`Ep 01 — Pilot`, etc.).
  - **Anime:** Full episode names via **AniZip** (with AniList fallback).
- **Smart Search:** Combines **IMDb Suggestion API** + **Cinemeta** so abbreviations like **`CID`**, **`TMKOC`**, **`KGF`**, and **`Pushpa`** show up at `#1`.
- **Hindi Subtitles ON:** Every link appends `?sub=hi` automatically.
- **Persistent App Loop:** Never closes on wrong names or `Esc` (cleanly goes back), plus a post-play menu (`Next Episode`, `Reopen Same`, `Back to List`, `Back to Home`, `Quit`).
- **Watch History:** Last 25 items stored in `~/.local/state/vidrift/history.tsv` with 1-tap clear.

## RAM & Storage Usage
- **While running:** ~10–20 MB RAM (`bash` + `fzf`)
- **When closed:** **0 MB RAM**, 0 background processes
- **Dependencies:** `fzf`, `jq`, `curl` (`~7.8 MB` total in Termux)

## 1-Click Install (Termux)
```bash
git clone --depth 1 https://github.com/OddBoyXD/scripts.git /tmp/scripts
bash /tmp/scripts/vidrift/install.sh
rm -rf /tmp/scripts
```

## Usage
```bash
vidrift                 # Launch full interactive app
vidrift -c              # Instant Continue (last watched)
vidrift movie <tmdb_id> # Open movie directly
vidrift tv <id> <s> <e> # Open TV episode directly
vidrift anime <id> <ep> # Open anime episode directly
```

## Uninstall Completely
```bash
rm -f "$PREFIX/bin/vidrift"
rm -rf "$HOME/.local/state/vidrift"
apt purge -y fzf jq && apt autoremove -y && apt clean
```

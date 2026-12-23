# CCUsageMenu

[日本語](README.ja.md)

A lightweight macOS menu bar app for checking your local [`ccusage`](https://github.com/ryoppippi/ccusage) usage at a glance. Usage history is processed locally and never sent to an external server. To keep costs current, `ccusage` fetches LiteLLM's pricing data online, and the app downloads the same LiteLLM pricing data to estimate Devin costs.

<p align="center">
  <img src="docs/ccusage-menu-en.png" width="320" alt="CCUsageMenu showing daily cost, a seven-day chart, token breakdowns, and model usage">
</p>

## Features

- Today's cost and token usage
- Seven-day cost or token chart
- Daily service, token breakdown, and model details
- Monthly calendar for reviewing historical usage
- Optional cost, token count, or icon-only menu bar display
- Configurable language, aggregation time zone (JST or UTC), and refresh interval
- Claude and Codex service indicators; click a service to show only its usage
- Devin CLI local sessions, read directly from `~/.local/share/devin/cli/sessions.db` (see [Devin usage](#devin-usage))
- Japanese and English interfaces

## Requirements

- macOS 14 Sonoma or later
- The [`ccusage`](https://github.com/ryoppippi/ccusage) command

Development additionally requires Xcode 16 or later and Swift 6.

## Devin Usage

`ccusage` does not support Devin, so the app reads Devin CLI's local database (`$XDG_DATA_HOME/devin/cli/sessions.db`, defaulting to `~/.local/share/devin/cli/sessions.db`) in read-only mode and merges it into the daily totals. Devin Cloud sessions are not included.

- Costs are pay-as-you-go estimates using LiteLLM token prices, not your actual Devin plan or ACU charges.
- Models missing from LiteLLM (such as `swe-2-1-max`) are counted as $0 and shown as `-` in the per-model cost.
- Messages that Devin copies when compacting or forking a conversation are counted once, on the day they were generated.

## Installation

1. Download the latest `CCUsageMenu-*.zip` from [Releases](../../releases/latest).
2. Extract it and move `CCUsageMenu.app` to your `Applications` folder.
3. On first launch, right-click the app in Finder and select **Open**.

GitHub Actions builds are ad-hoc signed and are not notarized with an Apple Developer ID, so macOS will show a confirmation on first launch.

Install `ccusage` globally if it is not already available:

```sh
npm install -g ccusage
```

## Run From Source

```sh
git clone <repository-url>
cd ccusage_manu
swift run CCUsageMenu
```

To create a Finder-launchable app bundle:

```sh
./Scripts/build-app.sh
open .build/CCUsageMenu.app
```

## Testing

```sh
swift test
```

The README screenshot can be regenerated with representative sample data. No real usage data is read.

```sh
./Scripts/generate-screenshot.sh
```

## Releasing

Pushing a tag beginning with `v` runs the tests, builds and packages the app, generates a SHA-256 checksum, and publishes a GitHub Release.

```sh
git tag v0.1.0
git push origin v0.1.0
```

For regular pushes and pull requests, the [CI workflow](.github/workflows/ci.yml) tests the package and verifies the app bundle.

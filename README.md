# Sparkish

A native Mac app for watching, tuning, and benchmarking NVIDIA DGX Spark machines over SSH.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/overview-dark.png">
  <img src="docs/overview-light.png" alt="Sparkish overview showing four Sparks in 3D with live charts below">
</picture>

## What it does

- **Shows your fleet live.** Each Spark is drawn in 3D and lit by its own GPU load, temperature, memory and power. Paired Sparks are joined by their QSFP traffic.
- **Charts everything.** CPU, GPU, unified memory, temperatures, storage, network and ConnectX-7, with history kept in SQLite on your Mac.
- **Shows live processes.** An `htop`-style list with sorting, a filter and a tree view. Open any process for its CPU, memory, disk and threads in real time. Nothing is recorded.
- **Benchmarks models.** Time to first token, prefill and decode speed at different context sizes, GSM8K and MMLU-Pro quality, and the same test across every Spark at once.
- **Tests and tunes QSFP links.** Topology, connectivity checks, TCP and RDMA speed tests, and recommended settings you can revert.
- **Tunes the system.** Nine optional tweaks with a dry run, recorded original values and a reset. Failed steps roll back.

Nothing is installed on a Spark just to monitor it.

![One Spark's live dashboard](docs/spark.png)

## Requirements

- A Mac with Apple silicon, macOS 14 or later
- One or more DGX Sparks (or other GB10 machines) you can reach with `ssh`, using keys rather than a password
- For benchmarks: a model server with an OpenAI-compatible API running on the Spark

## Install

1. Download the disk image from [Releases](https://github.com/ajensenwaud/sparkish/releases/latest) and drag Sparkish to Applications.
2. Open it. macOS will block it the first time, because this release is not yet signed with an Apple developer certificate.
3. If you are happy to trust it, go to **System Settings → Privacy & Security** and click **Open Anyway**.

Or build it yourself with Xcode 16 or later:

```sh
git clone https://github.com/ajensenwaud/sparkish.git
cd sparkish
Scripts/bundle.sh
open build/Sparkish.app
```

## Get started

1. Check that `ssh your-spark` works in Terminal without asking for a password.
2. In Sparkish, choose **Add Spark…** and enter the same host name. Aliases from `~/.ssh/config` and Tailscale names work too.

No Spark to hand? Try the demo fleet: `SPARKISH_DEMO=4 swift run Sparkish`

## Security and privacy

- Sparkish uses your Mac's own `ssh`, keys and config. It has no accounts, analytics or server.
- A Spark's host key is trusted the first time you connect. If it changes later, the connection is refused.
- Monitoring is read-only. Tuning, installs, reboots and link settings run only when you ask, and use `sudo`.
- The sudo password is kept in memory only and is never saved or logged.
- Quality benchmarks download their question sets from Hugging Face.

**Tuning changes system settings as root.** Use the dry run first. Firmware updates cannot be undone.

## Development

```sh
swift test             # run the tests
swift run Sparkish     # run a debug build
```

`Scripts/release.sh` builds the signed and notarised disk image. Its header lists the settings it needs.

## Credits

The tuning recommendations come from the community research collected by [0xWhiteMage](https://github.com/0xWhiteMage) in [Local AI System Optimiser](https://github.com/0xWhiteMage/local-ai-system-optimiser) (formerly DGX-Spark-GB10-SystemOptimiser). Sparkish applies them with its own scripts.

## Licence

Sparkish is licensed according to [BSD 3-Clause](LICENSE). Made by Anders Jensen-Waud - [@ajensenwaud](https://github.com/ajensenwaud) ([@andersjw_](https://x.com/andersjw_) on X).

Sparkish is an independent project, not affiliated with or endorsed by NVIDIA. NVIDIA and DGX Spark are trademarks of NVIDIA Corporation.

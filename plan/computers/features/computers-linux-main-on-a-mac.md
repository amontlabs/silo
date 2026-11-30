# Linux computers on your Mac

## The choice

An agent's part, 30 November 2026. You install Silo on your Mac and create a Linux computer from an
arm64 Ubuntu image (or a recipe). Your terminal, editor and agent programs reach it over SSH, with
full access and Docker inside, while Silo stays outside to enforce the network boundary and record
what happens. Nothing from your Mac is shared into the computer; files move between your Mac and
the computer only through an explicit channel you grant.

The options:

- Build it in MVP (recommended). Ships fast, verified Linux computers on Apple Silicon first (Zig
  helper on libkrun, Silo's locked-down 6.12 kernel with no initrd, sealed network stack), avoiding
  macOS-guest unknowns (macOS restore download, Apple provisioning, Apple's two-VM cap, Keychain
  over SSH). macOS computers follow after MVP on the same engine and boundary. It costs Xcode and
  macOS-native builds during MVP.
- Wait for macOS computers first. Delays the first working Silo behind unverified macOS-guest work.

Recommended: build it in MVP.

## polarzero's words, 30 November 2026

polarzero dropped the `main` framing (`computers-are-peers`) and asked to remove obvious
restatements from the feature description ("several agents work in it at once, across several
repositories, with Docker"), while keeping the explicit Mac-to-computer file channel. The entry
keeps its id (`computers-linux-main-on-a-mac`) so downstream `needs` and site links stay intact.

Benchmarks on polarzero's M4 Max (30 November 2026) verified the full Linux computer stack:
[`2026-11-30-libkrun-mac-benchmark`](../../../research/2026-11-30-libkrun-mac-benchmark/README.md)
and [`2026-11-30-silo-kernel-benchmark`](../../../research/2026-11-30-silo-kernel-benchmark/README.md)
(2.8 s cold boot to SSH on a trimmed Ubuntu 26.04 disk with Silo's initrd-free 6.12.119 kernel,
`systemd` running with 0 failed units, Docker 29 working on bridged containers, and root lockdown
passing every hostile check).

## polarzero's words, 28 November 2026

Owner: "On os yes we can just do a linux first if that's faster."

An agent's part. So the first option above is the one followed: this feature is in the first
build in place of a macOS computer, and `computers-main-on-a-mac` comes after the first build.

## Earlier notes

An agent's part, 25 November 2026. It counts 96 open decisions with the first build's other
features, against 87 for the macOS computer with the record of model traffic (#373). The 10 that
only it needs, and the 3 whose answer changes, have second opinions in the specs' `decisions.md`.

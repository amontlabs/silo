# Presenting it

## The choice

An agent's part, 2 December 2026. The home page (`website/index.html`), `README.md` and
`plan/PRODUCT.md` now lead with the headline "Computers for agents, built on deterministic
primitives." followed by the inside/probabilistic vs. outside/deterministic contrast and live
walkthroughs. Meanwhile this decision's 22 November answer still warned against saying "computers
for agents" and still mentioned "the dashboard built by hand" (a word `guides/writing.md` avoids).

Docker's November 2026 reposition around closed-source local microVMs with a mandatory login
(`research/2026-12-02-docker-sandboxes-comparison`) also sharpened the last two sentences: being
easy to try alone with no account gate, and keeping the engine readable and open source, are concrete
differences rather than background ideals.

The options:

- Align with the current site and README thesis (recommended). Lead with the structural contrast
  between inside/probabilistic controls and deterministic primitives outside, keep the headline
  "Computers for agents, built on deterministic primitives.", show concrete receipts and examples
  from real runs alongside what Silo replaces, and call out no account gate beside open source. It
  costs naming the category ("computers for agents") up front, qualified immediately by
  "deterministic primitives".
- Keep the 22 November framing. It avoids naming a category in the first line. It costs
  contradicting `website/index.html` and `README.md`, keeping "dashboard", and leaving out the
  inside-vs-outside thesis.

Recommended: align with the current site and README thesis.

## The earlier choice, 22 November 2026

An agent's part, 22 November 2026. A developer lands on the home page from a link, and gives it
thirty seconds.

The options:

- The problem first, and what Silo replaces (recommended). The page shows the Mac bought for the
  agent, the spare laptop, the cheap server, and what takes their place. It costs pictures to make,
  a first run that must not fail, and a visitor who cannot file Silo under a known category.
- The category first. The page says "computers for agents". It is filed at once. It costs standing
  next to the products Silo does not want to be compared with.

Recommended: the problem first. People who bought a Mac for their agent know the problem already,
and no category says it for them.

## The first picture, and the video

An agent's part, 24 November 2026.

- What the picture shows depends on the build. With the first build of #348, it is `silo changes`
  after a night: the folders that changed, outside the repository first, and one put back. Once
  receipts exist, it is one receipt: the last run of the whole test suite and its exit code, the
  files changed in and outside the repository, what is still running, and the agent's own last
  sentence beside them.
- Pictures and videos come from a real night with real agents and real models. The morning of #371
  used a scripted model, so its false "All tests pass." was written into the script. It shows the
  shape of a receipt, and cannot be shown as something an agent did.
- Wherever going back is shown, say what it cannot bring back: a push, a deploy, or a request that
  reached another server stays done.
- The short video of going back that the research asks for fits in about 90 seconds once receipts
  exist: the first screen, one receipt, the chain from an alert down to the command, and a put back
  of one folder. With the first build, about 45 seconds: a delete, `silo changes`, a put back.

## Notes

Marked Notes in the design record. It adds that the research has a request for a short video of
going back in time.

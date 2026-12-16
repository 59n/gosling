# Why Gosling: evidence you can check

A strap client is only as good as its reasons for believing what a byte
means. Gosling writes those reasons down.

## How it is built

- **Golden fixtures.** Real sessions are captured byte for byte and ship
  as fixtures (with synthetic twins where a capture would carry someone's
  health data). Every parser is tested against them, and `Simulator`
  replays them so an app can be built and tested without owning a strap.
- **Per-field evidence.** Each decoded field's doc comment says what
  attests it: golden bytes, statistics across thousands of captured
  records, a controlled test (the gravity axes were named by holding the
  wrist in known poses), or agreement with another open client. Where the
  evidence disagrees with an older decoder, the comment says so.
- **Measured link manners.** The 30-second reconnect cooldown (2-10 s
  cooldowns failed every cycle, 30-60 s all passed), MTU 247 and the
  strap's sleep states are measured, not guessed. They live in
  ``Gosling/LinkEtiquette``.
- **A written list of unknowns.** Where nothing has pinned a byte yet, it
  ships raw and the question is written down with what would settle it.
  See UNKNOWNS.md in the repo.
- **A safe surface.** The public API is a curated set of reversible
  commands. The raw command write is internal, and a test fails if a new
  public command appears without review.

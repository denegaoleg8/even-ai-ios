# MentraBluetoothSDK — vendored with one EvenAI patch

Source: https://github.com/Mentra-Community/mentra-bluetooth-sdk-ios.git
Revision: `d655ad84dda7ef346aa65dd422327d1fc3116719` (tag `0.1.21-beta.5`,
the exact version EvenAI pinned before vendoring). MIT License (see `LICENSE`).

## Patch

`ios/Source/sgcs/G2.swift`, `handleTouchEvent(_:)`, TextEvent branch:
a TextEvent without field 3 (event type) is treated as `click`.

G2 never sends the zero-valued `click` event type (proto3 omits default
values). The SysEvent branch already maps a missing type to `click`; the
TextEvent branch required the field, so every single tap on a text
container — including the page's `evt-0` event-capture container, i.e.
every tap while EvenAI's page is shown — was dropped without a log line.
Swipes (1, 2) and double tap (3) carry non-zero types and were unaffected.

Still present upstream as of 3.3.0-beta.1221 / 3.4.0-dev.1223 (checked
2026-10-31). Drop this vendored copy once upstream fixes it.

Everything else is byte-identical to the tagged revision.

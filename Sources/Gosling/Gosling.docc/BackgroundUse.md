# Using the strap in the background

An app that uses Gosling usually wants its strap link to survive the app
going away: overnight sleep, a phone in a pocket, iOS reclaiming memory.
Without help, the link dies with the process. With a restore identifier,
iOS hands the strap back when it relaunches your app.

## The three pieces

**1. Declare the background mode.** In your app target's Info.plist, add
`bluetooth-central` to `UIBackgroundModes`. This is what lets iOS keep a
BLE connection alive while your app is backgrounded, and what lets it
relaunch the app to deliver a restoration.

**2. Give the connection a restore identifier.** Opt-in, at creation:

```swift
let strap = Strap(restoreIdentifier: "com.example.strap")
```

Default nil means today's behaviour: no restoration, the link dies with
the app. The identifier is yours to choose; any stable string works. It
makes the central manager memorable to iOS: when the system relaunches
your app with the same identifier, CoreBluetooth rebuilds the manager
and hands the restored peripherals to
``Strap/centralManager(_:willRestoreState:)``.

**3. Create the `Strap` (and connect) early.** Restoration lands while
your app is still launching. Create the `Strap` and call `connect(to:)`
in `application(_:didFinishLaunchingWithOptions:)`, not after a user
tap, or there is nothing to receive the restoration.

## What iOS hands back

When restoration fires, Gosling adopts the restored peripheral that
matches the identifier you connected to:

- **Link still up** (the common overnight case): Gosling reattaches,
  rediscovers the services and characteristics, resubscribes, and the
  hello handshake re-fires, so ``Strap/onHello`` reports the fresh
  session like any reconnect.
- **Link down**: Gosling calls `connect` on the restored peripheral. A
  pending connect never times out on iOS, which is exactly what an
  overnight background link needs: the strap can come back hours later
  and the connect completes whenever it can.

Everything else is unchanged after a restoration: drops still follow the
same rule (see below), ``Strap/autoReconnect`` still decides whether a drop
reconnects at all, and ``Strap/disconnect()`` still ends the session
for good (a released manager is not restored).

## Drops while the app is in the background

- **A link that was up for at least 30 seconds** reconnects at once. The
  connect stays pending, CoreBluetooth holds it while the app is suspended,
  and iOS wakes the app when the strap is back.
- **A shorter link, or a connect that failed,** waits out the measured
  cooldown of 30 seconds first (``LinkEtiquette/reconnectCooldown``). A
  suspended app cannot wait, so Gosling asks iOS for the time. When iOS does
  not give all of it, the connect goes out early, just before the app is
  suspended. Such an early link may take writes and answer nothing;
  ``Strap/onLinkProblem`` then reports ``StrapError/silentStrap``.
- **Bluetooth off** ends the link (``Strap/onPowerChange``, then
  ``Strap/onDisconnect``). When it is on again and iOS lets the app run,
  Gosling connects anew, unless you switched ``Strap/autoReconnect`` off
  meanwhile.

## A link that is up but gives no heart rate

It happened once, on a 5.0: the strap was connected, answered commands and
gave its history, but sent no live heart rate until a new link was made. iOS
hands the old link back to an app it relaunches, so a restart does not cure
it. ``Strap/renewLink()`` does the whole step: it drops the link, waits until
the system holds it no more, and leaves a connect pending that iOS keeps while
the app is suspended. When the old link would not go,
``Strap/onLinkProblem`` reports ``Strap/LinkProblem/linkNotRenewed``.

A strap that is not worn sends no heart rate either. Gosling cannot tell the
two apart, so your app decides when to call it.

## The first connect needs a pairing

The strap's own service answers only over a paired link. On an unpaired one
``Strap/onLinkProblem`` reports ``Strap/LinkProblem/pairingNeeded``. Let the
user pair while your app is on the screen: from the background nobody can
tap the strap until its lights flash blue, or accept the system's question.

## What only a phone can prove

The decision logic (adopt, reconnect, or ignore the restored straps) is
a pure function and fully tested without CoreBluetooth. The restoration
itself, the relaunch-and-hand-back dance, only happens on an iPhone:
the simulator has no BLE stack, and macOS has no state restoration at
all (the restore identifier is ignored there by design). The same goes for
how much time iOS gives the cooldown, and for what it reports when Bluetooth
is switched off under a live link.
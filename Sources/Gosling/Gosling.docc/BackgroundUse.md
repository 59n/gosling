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
same rule (a link that was up for at least 30 s reconnects at
once, a shorter one waits out the measured 30 s cooldown,
``LinkEtiquette/reconnectCooldown``), ``Strap/autoReconnect`` still decides whether a drop
reconnects at all, and ``Strap/disconnect()`` still ends the session
for good (a released manager is not restored).

## What only a phone can prove

The decision logic (adopt, reconnect, or ignore the restored straps) is
a pure function and fully tested without CoreBluetooth. The restoration
itself, the relaunch-and-hand-back dance, only happens on an iPhone:
the simulator has no BLE stack, and macOS has no state restoration at
all (the restore identifier is ignored there by design).
# ``Gosling``

A Swift harness for WHOOP 5.0 / MG straps: connect, read the strap's
history and live streams, and test all of it without a strap.

## Overview

Every decoded field says in its doc comment what attests it, every link
timing is measured, and everything not yet pinned is written down instead
of guessed. Golden fixtures replay through a simulator, so an app's strap
layer is testable without hardware. See <doc:WhyGosling>.

## Get started with a strap

```swift
import Gosling

let browser = StrapBrowser()
browser.onStrapFound = { device in
    let strap = Strap()
    strap.onHello = { hello in
        print(hello.serial, hello.firmware, hello.batteryPercent)
    }
    strap.connect(to: device.identifier)
}
browser.start()
```

The hello handshake fires itself the moment the strap connects. When the
link drops, the harness reconnects by itself (see ``LinkEtiquette``), and
the hello fires again on the fresh session.

## Get started without one

Golden captures of real sessions ship with the package. Replay one
as a live strap would, with no Bluetooth anywhere:

```swift
let fixture = try Fixture.bundled("hello-session-20261213")
for await event in Simulator(fixture: fixture).replay() {
    print(event.direction, event.frame ?? event.text ?? "")
}
```

See <doc:BuildingWithoutAStrap>.

## Topics

### About

- <doc:WhyGosling>

### Working with the harness

- <doc:Protocol>
- <doc:BuildingWithoutAStrap>
- <doc:BackgroundUse>

### The wire

- ``Frame``
- ``Frame/Kind``
- ``Frame/Routing``

### Talking to a strap

- ``Strap``
- ``HistorySync``
- ``HistorySync/Event``
- ``StrapBrowser``
- ``StrapDevice``
- ``Hello``
- ``Hello/LockState``
- ``LinkEtiquette``
- ``Channel``
- ``StrapError``

### What comes off the wire

- ``DataPacket``
- ``HistoricalRecord``
- ``HistoricalRecord/Activity``
- ``HistoricalRecord/Gravity``
- ``HistoricalRecord/SleepState``
- ``RealtimeRecord``
- ``RealtimeSample``
- ``RealtimeRawSample``
- ``LiveStepsSample``
- ``RawEcgRecord``
- ``OpticalRecord``
- ``HeartRateMeasurement``
- ``BatteryLevel``
- ``PublishedRecord``
- ``PublishedRecord/Marker``
- ``EventPacket``
- ``HistoryEvent``

### Testing without a strap

- ``Fixture``
- ``FixtureEvent``
- ``StrapInfo``
- ``Simulator``
- ``Simulator/ReplayOptions``
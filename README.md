# Headphone Control for Soundcore Sleep A30

Headphone Control is an independent iOS app that controls the Anker Soundcore Sleep A30 earbuds and exposes every
control to Shortcuts and Siri: audio source (Bluetooth or local), noise cancelling, the sleep
timer, and the once-asleep behaviour.

Soundcore and Sleep A30 are trademarks of Anker Innovations. This project is not affiliated with
or endorsed by Anker.

## How it works

The official app talks to the earbuds over GATT carried on the Bluetooth Classic link. This app
finds that channel with CoreBluetooth using the A30 model's service UUID, without hard-coded
individual device identifiers, and speaks the same packet
format. `PROTOCOL.md` documents everything learned so far, how it was learned, and what is open.

Pair the earbuds in Settings › Bluetooth and make sure they are connected before opening the app.
Discovery uses system-connected queries and bounded scans, without requiring a
previously saved device. An A30 can also be identified by its control service if its name changes.

The main screen shows the current playback destination, all connected peripherals returned by
CoreBluetooth, and nearby BLE advertisements. iOS does not provide a complete Settings-style list
of paired/connected Bluetooth devices; audio routes and control peripherals are listed separately.
The app observes audio routes without activating an audio session or interrupting music. Use
**Check controls** to inspect a device; only an identified Sleep A30 receives Soundcore probes,
and controls appear only after a response. Other Soundcore models are not yet supported.

If the A30 appears only as a playback destination, reconnect it in Settings › Bluetooth while the
app is running, then return to the app. The new-phone Classic discovery path still needs validation
on physical earbuds; simulator tests cannot establish Bluetooth connections.

## Building

Open `Soundcore Utilities.xcodeproj` in Xcode 26 or later and run on a physical iPhone; the
simulator has no Bluetooth. Unit tests cover the packet layer and state-dump parsing:

```
xcodebuild -project "Soundcore Utilities.xcodeproj" -scheme "Soundcore Utilities" \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

## Scheduled Shortcuts with the phone locked

Use a **Time of Day** automation with **Set Audio Source → Local**. Enable automatic
execution and, where shown, **Allow Running When Locked** in the shortcut's privacy settings.
The app's intents do not require unlocking or opening the app. Bluetooth permission must
already be granted and the earbuds must be awake, in range, and connected to the iPhone.

Each action runs briefly when Shortcuts invokes it; the app does not run a timer all night.
The app holds its control connection while its screen is active. Background actions acquire a
temporary session, run and verify their commands, then release that session when the last
queued/running action finishes. Foreground buttons use the same action ownership, so leaving
the app during a command does not release it before the command finishes. If the app opens
during an action, the foreground screen takes over ownership of the connection.

Release stops scans and pending work, unsubscribes reply notifications, and cancels only the
app-local CoreBluetooth connection. It does not unpair the earbuds, change the audio route, or
request a physical Bluetooth disconnection. There is no connection-event registration, idle
reconnect loop, Bluetooth restoration, or background headphone-event monitoring. A dropped
connection is recovered by the next action; a Local-mode action can also reconnect during its
own bounded retry. New sessions wait for a pending local release to finish before connecting.

Do not use a long Shortcuts Wait action to schedule it. The audio-source action makes a fresh
state request, waits for reply subscriptions and Bluetooth write capacity, writes only if a
change is needed, then reads the state again. A missing acknowledgement triggers readback;
an unverified result allows one reconnect-and-retry. Other settings (including sleep timers)
are not automatically retried because repeating them can have side effects.

Operations are serialized, with six-second reply waits and a thirty-second operation budget.
The app requests finite background execution time, but iOS may end it earlier. Background BLE
scans specify service UUIDs; already-connected queries and the saved working identity remain
the preferred path to the Classic control channel.

To validate on hardware: install from Xcode, launch once and verify the controls work, then
stop the debugger and open the installed app normally. Set Bluetooth mode, schedule the action
a few minutes ahead, return to the Home Screen and lock the phone. Check that the earbuds
switch to Local without opening the app. Check that releasing an idle foreground session leaves
Bluetooth audio playing, and that a subsequent background action can create a new session.
Also test consecutive actions and a Get Status action (its readings must survive session release).
Repeat after leaving the phone idle longer. Keep the
earbuds connected and let the app suspend normally. Simulator tests cannot validate radio
behavior or iOS's locked-device scheduling.

The last completed or failed Shortcut run is saved locally and included in **Settings → Send
feedback** diagnostics, even after relaunching. A process killed before its cleanup runs may
not save that run. The log includes commands, replies and connection errors for troubleshooting.

References: [Apple's background Bluetooth guidance](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html),
[Shortcut automation settings](https://support.apple.com/guide/shortcuts/add-automations-apdfbdbd7123/ios).

## Developer mode

Settings › tap the version number seven times. This reveals the raw Bluetooth view, the packet
log, and the state-snapshot tool used to map the earbuds' state dump.

## License

MIT. See `LICENSE`.

## Feedback

Settings › Send feedback composes an email to developer@weldawadyathink.com with the diagnostic
log attached.

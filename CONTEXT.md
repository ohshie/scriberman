# Scriberman

A macOS app that records meetings (microphone, app audio, optional screen) and transcribes them locally.

## Language

### Recording

**Recording service**:
The one module that owns a live recording from start to its ending: capture, pause, recovery and failure.
_Avoid_: recorder, capture engine

**Recording session**:
The saved record of one recording, kept after it ends.
_Avoid_: using it for the live recording itself

**Recording request**:
What the caller asks the Recording service to capture: workspace, title, microphone, app and display.
_Avoid_: capture choice (that is the picker's selection before it is resolved)

**Snapshot**:
The current state of a live recording as callers see it: phase, elapsed time, captured microphone, levels and activity.
_Avoid_: status (that is the saved Recording session's state)

**Phase**:
Where a live recording is in its life: idle, starting, recording, paused or stopping.

**Ending**:
How a live recording finished: requested by the user, or failed with a reason.
_Avoid_: stop result

**Fail-stop**:
An ending the Recording service triggers itself when capture cannot be recovered.

**Pause clock**:
The single clock of a live recording that excludes paused time; it gives both the shown elapsed time and the saved duration.

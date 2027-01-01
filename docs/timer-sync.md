# Timer and phase synchronization (development branch)

The dryer is authoritative. STAT field indices after the verb are [6] batch
elapsed seconds, [7] reported phase elapsed seconds, [8] panel status,
[16] prep countdown (type 17), and [10] purge countdown (type 8, active flag
bit 2 at [9]). See decoded/PROTOCOL_NOTES.md, especially the 2026-08-11
capture and 2026-09-17 type 8/44 capture. In the latter the phase counter
can hold at 92830; a nonzero value alone is not proof of an advancing clock.
For type 6, captured status 46 means drying to completion, 47 timed final
dry; type 44 is the handover. Other status values keep the legacy mapping.
This does not change raw screen IDs or control gating. Defrost types 9/10
are reported mappings without actual wire captures.

The HTTP snapshot includes tel_age_ms (age of decoded STAT, not last
arbitrary traffic), phase_clock_ok (two consistent samples within the
phase), and purge_on. No new endpoint, tasks, flash writes, or polling
frequency. One tracker is updated atomically with its sample. Browser
interpolation only advances supported elapsed/countdown clocks from that
snapshot, for up to 90 seconds of sample age (capture gaps up to 76s) and
10 seconds without a successful HTTP response. Stale readings are last
known, not proof of idle. Link timeout and command safety checks remain
unchanged; a delayed link shows last known state rather than Ready.

The stage clock is unknown until two samples verify it. During drying and
final dry, the ring falls back to the machine-reported batch elapsed clock
(labeled batch elapsed) if the phase clock cannot be verified. If neither
clock is available, it shows time unknown. Timers stop interpolating when
the dryer link is down, even if the HTTP snapshot is recent. Countdown zero
requires a machine-reported transition; the app never predicts one.
Drying has no reliable overall progress or completion ETA. The dashboard
shows historical completed batch durations only when actual history exists.
The legacy freeze-rate API remains for compatibility, not a completion
prediction or dashboard clock.

## Tests
Run bash test/run_tests.sh and node test/test_dashboard_timing.js.
For device acceptance, compare raw /api/state and dryer panel after opening
late, refreshing, reconnecting, entering timed final dry, adding dry time,
and completion/defrost. Record frames from any firmware with phase counters
that do not advance or reset. Real machine runs and firmware build/size
validation are required before deploying.

## Final-dry capture (6.3.667160)

Two status-47/type-6 STAT samples 24 seconds apart reported batch elapsed
81506 -> 81530, while phase elapsed remained 63583. Fields [16] and [17]
both decreased from 85823 to 85799. This confirms a frozen phase counter
and two countdown-like fields, but not their exact meaning. The older
status-47/type-44 capture has [16]=0 and [17]=31370 alongside a transition
notification with 7200. Do not decode either field as final-dry remaining
time until correlated with the panel or a reliable complete-cycle capture.

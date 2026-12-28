/* SPDX-License-Identifier: GPL-3.0-or-later */
// How long the main loop goes without turning while a test drives the code under it

public class Test.Stall {
    // A frame is 16 ms; a loaded CI machine needs some room above that
    public const int64 LIMIT_MS = 50;

    private Source tick;
    private int64 last;
    private int64 longest = 0;

    public Stall () {
        last = get_monotonic_time ();
        tick = new TimeoutSource (5);
        tick.set_priority (Priority.HIGH);
        tick.set_callback (() => {
            measure ();
            return Source.CONTINUE;
        });
        tick.attach (MainContext.default ());
    }

    private void measure () {
        var now = get_monotonic_time ();
        longest = int64.max (longest, now - last);
        last = now;
    }

    /** Turns the loop for `ms` more, so that replies still on their way are handled, and returns the longest gap */
    public int64 finish (uint ms) {
        var end = get_monotonic_time () + ms * TimeSpan.MILLISECOND;
        while (get_monotonic_time () < end) {
            MainContext.default ().iteration (false);
            Thread.usleep (1000);
        }

        measure ();
        tick.destroy ();
        return longest / TimeSpan.MILLISECOND;
    }
}

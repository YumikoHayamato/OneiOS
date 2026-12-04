// SPDX-License-Identifier: MIT
// Host test of oneios_actuator.h: the requests the Actuator device's samples make (drivers/tests/host.sh).
#include "oneios_actuator.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

static int failures, checks;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

#define PERIOD 240u   // the engine's period: 5 ms at 48 kHz

struct tally { unsigned vibs, stops, impacts, impact_intensity, first_ms, last_intensity, last_hz, fed_ms, first_at_ms, held_ms; };

// Feeds `ms` of a sine of `hz` at `amplitude` (0: silence) in engine periods; counts the requests.
static void feed(struct oa_state *s, struct tally *t, unsigned ms, double hz, double amplitude, unsigned channels, double *phase)
{
	static int16_t buf[PERIOD * 2];
	for (unsigned done = 0; done < ms; done += 5) {
		for (unsigned i = 0; i < PERIOD; i++) {
			int16_t v = (int16_t)lrint(amplitude * sin(*phase));
			*phase += 2 * M_PI * hz / 48000.0;
			for (unsigned c = 0; c < channels; c++) buf[i * channels + c] = v;
		}
		struct oa_request r = oa_period(s, buf, PERIOD, channels);
		t->fed_ms += 5;
		if (r.action == OA_VIB) {
			if (!t->vibs) { t->first_ms = r.ms; t->first_at_ms = t->fed_ms; t->held_ms = r.held_ms; }
			t->vibs++;
			t->last_intensity = r.intensity;
			t->last_hz = r.hz;
		} else if (r.action == OA_STOP) {
			t->stops++;
		} else if (r.action == OA_IMPACT) {
			t->impacts++;
			t->impact_intensity = r.intensity;
		}
	}
}

int main(void)
{
	double phase = 0;

	// Silence asks for nothing.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 2000, 0, 0, 1, &phase);
		CHECK(t.vibs == 0 && t.stops == 0, "silence: %u requests, %u stops", t.vibs, t.stops);
	}
	// A UI tap: 5 ms of a 230 Hz carrier at full scale -> one request of the tap length, no stop.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 5, 230, 32000, 1, &phase);
		feed(&s, &t, 200, 0, 0, 1, &phase);
		CHECK(t.vibs == 1, "tap: %u requests", t.vibs);
		CHECK(t.first_ms == OA_TAP_MS, "tap: %u ms", t.first_ms);
		CHECK(t.stops == 0, "tap: %u stops (a tap runs out)", t.stops);
		CHECK(t.last_intensity > 900, "tap: intensity %u", t.last_intensity);
	}
	// A keyboard key: 10 ms at 0.10 of full scale (iOS's Keyboard-Key.wav) -> felt, intensity about 100.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 10, 145, 3277, 1, &phase);
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(t.vibs >= 1 && t.vibs <= 2, "key: %u requests", t.vibs);
		CHECK(t.last_intensity >= 80 && t.last_intensity <= 120, "key: intensity %u", t.last_intensity);
	}
	// A long vibration: 1 s of 160 Hz at half scale -> about 20 requests a second, the frequency found, one stop.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 1000, 160, 16000, 1, &phase);
		unsigned during = t.vibs;
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(during >= 15 && during <= 40, "long: %u requests in 1 s", during);
		CHECK(t.last_hz >= 150 && t.last_hz <= 170, "long: %u Hz", t.last_hz);
		CHECK(t.stops == 1, "long: %u stops", t.stops);
		CHECK(t.last_intensity >= 450 && t.last_intensity <= 520, "long: intensity %u", t.last_intensity);
	}
	// A level change of more than a step is sent at once; quiet below the threshold is silence.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 100, 200, 6000, 1, &phase);
		unsigned before = t.vibs;
		feed(&s, &t, 5, 200, 30000, 1, &phase);
		CHECK(t.vibs == before + 1 && t.last_intensity > 850, "step: %u -> %u requests, intensity %u", before, t.vibs, t.last_intensity);
		struct oa_state q; memset(&q, 0, sizeof q);
		struct tally u = { 0 };
		feed(&q, &u, 500, 200, 200, 1, &phase);
		CHECK(u.vibs == 0, "below the threshold: %u requests", u.vibs);
	}
	// Two channels: the louder one counts; a pattern with 50 ms gaps restarts each pulse.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		for (int i = 0; i < 4; i++) { feed(&s, &t, 100, 180, 20000, 2, &phase); feed(&s, &t, 50, 0, 0, 2, &phase); }
		CHECK(t.stops == 4, "pulses: %u stops", t.stops);
		CHECK(t.vibs >= 4 * 3, "pulses: %u requests", t.vibs);
	}
	// Hours of periods: the clock does not wrap into a stuck request.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 1100000, 0, 0, 1, &phase);   // about 18 minutes of silence
		feed(&s, &t, 5, 230, 32000, 1, &phase);
		CHECK(t.vibs == 1, "after a long silence: %u requests", t.vibs);
	}
	/* Opt-in native taps: do not turn the first 20-ms segment of a
	 * continuous waveform into a spurious impact. A short isolated burst
	 * becomes one tagged impact after 10 ms of silence. */
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.native_taps = true;
		struct tally t = { 0 };
		feed(&s, &t, 5, 230, 32000, 1, &phase);
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(t.impacts == 1 && t.vibs == 0 && t.stops == 0 && t.impact_intensity > 900,
		    "native tap: impacts %u vibs %u stops %u intensity %u",
		    t.impacts, t.vibs, t.stops, t.impact_intensity);
		feed(&s, &t, 10, 145, 3277, 1, &phase);
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(t.impacts == 2 && t.vibs == 0 && t.stops == 0 && t.impact_intensity >= 80 &&
		    t.impact_intensity <= 120,
		    "native keyboard: impacts %u vibs %u intensity %u",
		    t.impacts, t.vibs, t.impact_intensity);
	}
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.native_taps = true;
		struct tally t = { 0 };
		feed(&s, &t, 1000, 160, 16000, 1, &phase);
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(t.impacts == 0 && t.vibs >= 15 && t.vibs <= 40 && t.stops == 1,
		    "native sustained: impacts %u, vib %u, stops %u", t.impacts, t.vibs, t.stops);
	}

	// The hold (oneios_haptic_hold=10): a tap is played once, 10 ms after it began, as loud as it was, although the
	// samples are silent by then; without the hold it is asked in its first period.
	{
		struct oa_state s; memset(&s, 0, sizeof s);
		struct tally t = { 0 };
		feed(&s, &t, 5, 230, 32000, 1, &phase);
		CHECK(t.vibs == 1 && t.first_at_ms == 5 && t.held_ms == 0, "no hold: %u requests, the first after %u ms", t.vibs, t.first_at_ms);
		struct oa_state h; memset(&h, 0, sizeof h); h.hold_us = 10000;
		struct tally u = { 0 };
		feed(&h, &u, 5, 230, 32000, 1, &phase);
		CHECK(u.vibs == 0 && h.held, "hold: %u requests in the tap's own period, held %d", u.vibs, h.held);
		feed(&h, &u, 200, 0, 0, 1, &phase);
		CHECK(u.vibs == 1 && u.stops == 0 && !h.held, "hold: tap: %u requests, %u stops", u.vibs, u.stops);
		CHECK(u.first_at_ms == 15 && u.held_ms == 10, "hold: tap asked after %u ms (held %u ms)", u.first_at_ms, u.held_ms);
		CHECK(u.first_ms == OA_TAP_MS && u.last_intensity > 900, "hold: tap of %u ms, intensity %u", u.first_ms, u.last_intensity);
		// the next tap is held again
		feed(&h, &u, 5, 230, 16000, 1, &phase);
		CHECK(u.vibs == 1 && h.held, "hold: second tap: %u requests, held %d", u.vibs, h.held);
		feed(&h, &u, 100, 0, 0, 1, &phase);
		CHECK(u.vibs == 2 && u.last_intensity > 400 && u.last_intensity < 520, "hold: second tap: %u requests, intensity %u", u.vibs, u.last_intensity);
	}
	// The hold and the stream's end: 5 ms after a tap began nothing was asked yet, so the caller (StopIO) can drop it.
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.hold_us = 30000;
		struct tally t = { 0 };
		feed(&s, &t, 15, 230, 20000, 1, &phase);
		feed(&s, &t, 10, 0, 0, 1, &phase);
		CHECK(t.vibs == 0 && s.held && s.held_us == 20000 && s.held_peak > 19000, "hold: at the stop: %u requests, held %d for %u us, peak %u",
		    t.vibs, s.held, s.held_us, s.held_peak);
	}
	// The hold and a long vibration: late by the hold, then as without it (the frequency, one stop).
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.hold_us = 20000;
		struct tally t = { 0 };
		feed(&s, &t, 1000, 160, 16000, 1, &phase);
		unsigned during = t.vibs;
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(during >= 15 && during <= 40 && t.first_at_ms == 25 && t.held_ms == 20, "hold: long: %u requests in 1 s, the first after %u ms", during, t.first_at_ms);
		CHECK(t.last_hz >= 150 && t.last_hz <= 170 && t.stops == 1, "hold: long: %u Hz, %u stops", t.last_hz, t.stops);
	}
	// A hold longer than the run and its quiet time: a 30 ms run is still played once, and not stopped at once.
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.hold_us = 40000;
		struct tally t = { 0 };
		feed(&s, &t, 30, 200, 12000, 1, &phase);
		feed(&s, &t, 200, 0, 0, 1, &phase);
		CHECK(t.vibs == 1 && t.stops == 0 && t.first_at_ms == 45, "hold: 30 ms run: %u requests, %u stops, after %u ms", t.vibs, t.stops, t.first_at_ms);
	}
	// Native taps keep a run back by themselves: the hold is not added to it.
	{
		struct oa_state s; memset(&s, 0, sizeof s); s.native_taps = true; s.hold_us = 30000;
		struct tally t = { 0 };
		feed(&s, &t, 5, 230, 32000, 1, &phase);
		feed(&s, &t, 100, 0, 0, 1, &phase);
		CHECK(t.impacts == 1 && t.vibs == 0 && !s.held, "hold with native taps: impacts %u vibs %u held %d", t.impacts, t.vibs, s.held);
	}

	printf("actuator: %d checks, %d failures\n", checks, failures);
	return failures ? 1 : 0;
}

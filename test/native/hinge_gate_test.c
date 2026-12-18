// The hinge throttle on iOS (MOB-243).
//
//     make -C test/native run
//
// Compiles ios/mob_hinge_gate.h itself, the rule mob_nif.m applies to every
// hinge reading before it is sent to a subscribed screen. It does not cover
// the dispatch of the trailing edge or which screens are subscribed; the
// source-contract test (test/mob/hinge_native_source_test.exs) pins that
// wiring and the Duo simulator run in the PR measures it.
#include "../../ios/mob_hinge_gate.h"

#include <stdio.h>

static int failures = 0;

#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

#define MS(n) ((int64_t)(n) * 1000000)

enum { CLOSED = 1, PARTIALLY_OPEN = 2, FULLY_OPEN = 3 };

// A sweep the way UIKit delivers it: one reading every `step_ms` for
// `duration_ms`, the angle growing, the status fixed. Returns how many readings
// were sent at once plus at the trailing edges, firing each trailing edge when
// it falls due as mob_nif.m's dispatch_after does.
static int sweep(int throttle_ms, int step_ms, int duration_ms, int *superseded_total) {
    MobHingeGate gate = mob_hinge_gate_init(throttle_ms);
    int sent = 0;
    int64_t due_at = -1;
    *superseded_total = 0;
    for (int t = 0; t <= duration_ms; t += step_ms) {
        int64_t now = MS(t);
        if (due_at >= 0 && now >= due_at) {
            int status;
            double angle;
            int64_t wait;
            if (mob_hinge_gate_due(&gate, due_at, &status, &angle, &wait))
                sent++;
            due_at = wait > 0 ? due_at + wait : -1;
        }
        int64_t wait;
        int superseded;
        MobHingeVerdict v =
            mob_hinge_gate_offer(&gate, now, PARTIALLY_OPEN, 0.01 * (t + 1), &wait, &superseded);
        *superseded_total += superseded;
        if (v == MOB_HINGE_SEND)
            sent++;
        else if (v == MOB_HINGE_HOLD && due_at < 0)
            due_at = now + wait;
    }
    if (due_at >= 0) {
        int status;
        double angle;
        int64_t wait;
        if (mob_hinge_gate_due(&gate, due_at, &status, &angle, &wait))
            sent++;
    }
    return sent;
}

int main(void) {
    int64_t wait;
    int superseded;
    int status;
    double angle;

    // The first reading goes at once.
    MobHingeGate gate = mob_hinge_gate_init(16);
    CHECK(mob_hinge_gate_offer(&gate, MS(1000), CLOSED, 0.0, &wait, &superseded) == MOB_HINGE_SEND,
          "first reading sent");
    CHECK(!superseded, "nothing superseded by the first reading");

    // The same reading again: nothing to send.
    CHECK(mob_hinge_gate_offer(&gate, MS(1100), CLOSED, 0.0, &wait, &superseded) == MOB_HINGE_SAME,
          "a repeat is not sent");

    // A status change inside the interval still goes at once.
    CHECK(mob_hinge_gate_offer(&gate, MS(1101), PARTIALLY_OPEN, 0.5, &wait, &superseded) ==
              MOB_HINGE_SEND,
          "a status change is never held");

    // Angle moves inside the interval are held, the newest replacing the last.
    CHECK(mob_hinge_gate_offer(&gate, MS(1105), PARTIALLY_OPEN, 0.6, &wait, &superseded) ==
              MOB_HINGE_HOLD,
          "an angle move inside the interval is held");
    CHECK(wait == MS(12), "held until the interval is up (12 ms left), got %lld", (long long)wait);
    CHECK(!superseded, "the first held reading replaces nothing");
    CHECK(mob_hinge_gate_offer(&gate, MS(1110), PARTIALLY_OPEN, 0.7, &wait, &superseded) ==
              MOB_HINGE_HOLD,
          "a newer move is held too");
    CHECK(superseded, "and replaces the older held reading (a throttled drop)");
    CHECK(wait == MS(7), "still due at the same time, got %lld", (long long)wait);

    // Not due yet: nothing, and how long to wait.
    CHECK(!mob_hinge_gate_due(&gate, MS(1112), &status, &angle, &wait), "not due before 16 ms");
    CHECK(wait == MS(5), "5 ms left, got %lld", (long long)wait);

    // The trailing edge sends the newest held reading.
    CHECK(mob_hinge_gate_due(&gate, MS(1117), &status, &angle, &wait), "due after 16 ms");
    CHECK(status == PARTIALLY_OPEN && angle == 0.7, "the newest held reading, got %d %f", status,
          angle);
    CHECK(!mob_hinge_gate_due(&gate, MS(1200), &status, &angle, &wait) && wait == 0,
          "nothing held after the trailing edge");

    // A move after a full interval goes at once.
    CHECK(mob_hinge_gate_offer(&gate, MS(1133), PARTIALLY_OPEN, 0.8, &wait, &superseded) ==
              MOB_HINGE_SEND,
          "a move a full interval later is sent at once");

    // A status change drops the held reading in favour of itself.
    mob_hinge_gate_offer(&gate, MS(1140), PARTIALLY_OPEN, 0.9, &wait, &superseded);
    CHECK(mob_hinge_gate_offer(&gate, MS(1141), FULLY_OPEN, 3.14, &wait, &superseded) ==
              MOB_HINGE_SEND,
          "status change while a reading is held");
    CHECK(superseded, "the held reading is dropped, not sent after the newer status");
    CHECK(!mob_hinge_gate_due(&gate, MS(1300), &status, &angle, &wait),
          "and nothing stale is sent at the trailing edge");

    // A hinge that moves away and back within the interval sends nothing more.
    gate = mob_hinge_gate_init(16);
    mob_hinge_gate_offer(&gate, MS(0), PARTIALLY_OPEN, 1.0, &wait, &superseded);
    mob_hinge_gate_offer(&gate, MS(4), PARTIALLY_OPEN, 1.1, &wait, &superseded);
    mob_hinge_gate_offer(&gate, MS(8), PARTIALLY_OPEN, 1.0, &wait, &superseded);
    CHECK(!mob_hinge_gate_due(&gate, MS(16), &status, &angle, &wait) && wait == 0,
          "back where it was: the trailing edge has nothing new");

    // Back to the last reading sent, after the interval, while a newer one is
    // held: nothing is sent, and the held one is dropped.
    gate = mob_hinge_gate_init(16);
    mob_hinge_gate_offer(&gate, MS(0), PARTIALLY_OPEN, 1.0, &wait, &superseded);
    mob_hinge_gate_offer(&gate, MS(4), PARTIALLY_OPEN, 1.1, &wait, &superseded);
    CHECK(mob_hinge_gate_offer(&gate, MS(17), PARTIALLY_OPEN, 1.0, &wait, &superseded) ==
              MOB_HINGE_SAME,
          "a return to the last reading sent is not sent again");
    CHECK(superseded, "the held reading is counted as dropped");
    CHECK(!mob_hinge_gate_due(&gate, MS(40), &status, &angle, &wait) && wait == 0,
          "and nothing stale is sent at the trailing edge");

    // A slower screen: 100 ms.
    gate = mob_hinge_gate_init(100);
    mob_hinge_gate_offer(&gate, MS(0), PARTIALLY_OPEN, 1.0, &wait, &superseded);
    CHECK(mob_hinge_gate_offer(&gate, MS(50), PARTIALLY_OPEN, 1.1, &wait, &superseded) ==
              MOB_HINGE_HOLD,
          "held inside a 100 ms interval");
    CHECK(wait == MS(50), "50 ms left of 100, got %lld", (long long)wait);

    // Rates. A one-second sweep with a reading every 8 ms (120 Hz) reaches a
    // 16 ms screen about 60 times, never more than one per 16 ms, plus the
    // trailing edge; every reading is either sent or counted as dropped.
    int dropped;
    int sent = sweep(16, 8, 1000, &dropped);
    CHECK(sent >= 59 && sent <= 64, "120 Hz sweep at 16 ms: ~60 sent, got %d", sent);
    CHECK(sent + dropped == 126, "every reading sent or counted: %d + %d", sent, dropped);
    // At 60 Hz input (every 17 ms) a 16 ms screen gets every reading.
    sent = sweep(16, 17, 1000, &dropped);
    CHECK(sent == 59 && dropped == 0, "60 Hz sweep passes whole, got %d sent, %d dropped", sent,
          dropped);
    // At 100 ms a 120 Hz sweep is ~10 messages a second.
    sent = sweep(100, 8, 1000, &dropped);
    CHECK(sent >= 10 && sent <= 12, "120 Hz sweep at 100 ms: ~10 sent, got %d", sent);

    CHECK(mob_hinge_gate_init(MOB_HINGE_MIN_THROTTLE_MS).throttle_ns == MS(16),
          "the floor is 16 ms");

    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("hinge gate: ok\n");
    return 0;
}

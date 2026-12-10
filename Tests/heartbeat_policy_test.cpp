// Unit test for the driver's "is the app still there?" rule (pure, no CoreAudio):
//   clang++ -std=c++17 -I Driver Tests/heartbeat_policy_test.cpp -o /tmp/hb && /tmp/hb
#include "HeartbeatPolicy.hpp"

#include <cassert>
#include <cstdio>

int main()
{
    using namespace vi;
    constexpr uint64_t s = 1'000'000'000ull;

    // The device starts absent: no ping since the driver loaded.
    assert(!DeviceShouldBePresent(kNoPing, 100 * s));

    // A fresh ping makes it present, and it stays present up to the timeout.
    assert(DeviceShouldBePresent(100 * s, 100 * s));
    assert(DeviceShouldBePresent(100 * s, 104 * s));
    assert(DeviceShouldBePresent(100 * s, 100 * s + kHeartbeatTimeoutNs - 1));

    // At the timeout (app quit, crashed or killed) it disappears.
    assert(!DeviceShouldBePresent(100 * s, 100 * s + kHeartbeatTimeoutNs));
    assert(!DeviceShouldBePresent(100 * s, 200 * s));

    // A clock reading older than the ping (threads racing) never drops it.
    assert(DeviceShouldBePresent(100 * s, 99 * s));

    // The timeout is about 5 s, as specified.
    assert(kHeartbeatTimeoutNs == 5 * s);

    // How long the worker may sleep before the answer can change.
    assert(NsUntilChange(kNoPing, 100 * s) == kNoChange);
    assert(NsUntilChange(100 * s, 101 * s) == 4 * s);
    assert(NsUntilChange(100 * s, 105 * s) == kNoChange);
    assert(NsUntilChange(100 * s, 99 * s) == kHeartbeatTimeoutNs + 1 * s);

    // A ping taken at a clock reading of zero still counts as a ping.
    assert(PingStamp(0) != kNoPing);
    assert(PingStamp(7 * s) == 7 * s);

    // Goodbye only ages the last ping: the device goes kGoodbyeGraceNs later
    // unless another ping arrives (a second app instance quitting must not
    // remove the mic under the instance that is still running).
    assert(kGoodbyeGraceNs == 1'500'000'000ull);
    {
        const uint64_t last = AfterGoodbye(99 * s, 100 * s);
        assert(DeviceShouldBePresent(last, 100 * s));
        assert(DeviceShouldBePresent(last, 100 * s + kGoodbyeGraceNs - 1));
        assert(!DeviceShouldBePresent(last, 100 * s + kGoodbyeGraceNs));
        // The running instance's next ping (1 s later) keeps it.
        assert(DeviceShouldBePresent(PingStamp(101 * s), 101 * s + kGoodbyeGraceNs));
    }
    // Goodbye never extends an older ping, and never revives an absent device.
    assert(AfterGoodbye(96 * s, 100 * s) == 96 * s);
    assert(AfterGoodbye(kNoPing, 100 * s) == kNoPing);
    // Very early after boot it still never returns kNoPing for a live ping.
    assert(AfterGoodbye(1 * s, 2 * s) != kNoPing);
    assert(DeviceShouldBePresent(AfterGoodbye(1 * s, 2 * s), 2 * s));

    std::printf("heartbeat policy ok\n");
    return 0;
}

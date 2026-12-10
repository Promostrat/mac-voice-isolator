// The driver's rule for "is the Voice Isolator app still running?".
//
// The app pings the driver about once a second. The virtual mic exists only while
// pings keep arriving: none since the driver loaded (or since the app said goodbye)
// means absent, and a ping older than the timeout means the app quit, crashed or
// was killed. Times are nanoseconds on a clock that stops during system sleep
// (CLOCK_UPTIME_RAW), so a sleeping Mac never counts as a missed ping.
//
// Pure functions, no CoreAudio, so Tests/heartbeat_policy_test.cpp can check them.

#pragma once

#include <cstdint>

namespace vi {

// How long without a ping before the device is removed.
constexpr uint64_t kHeartbeatTimeoutNs = 5'000'000'000ull;

// After a goodbye the device stays this long, so a second app instance quitting
// can't remove the mic under the instance still running (it pings every 1 s).
constexpr uint64_t kGoodbyeGraceNs = 1'500'000'000ull;

// "No ping since load."
constexpr uint64_t kNoPing = 0;

// "Nothing will change until the next ping arrives."
constexpr uint64_t kNoChange = UINT64_MAX;

// Stamp to store for a ping taken at clock reading `nowNs` (never kNoPing).
inline uint64_t PingStamp(uint64_t nowNs)
{
    return nowNs == kNoPing ? 1 : nowNs;
}

// Last-ping value after a goodbye at `nowNs`: aged so the device goes
// kGoodbyeGraceNs from now unless another ping arrives. Never extends an older
// ping and never brings back an absent device.
inline uint64_t AfterGoodbye(uint64_t lastPingNs, uint64_t nowNs)
{
    if (lastPingNs == kNoPing) {
        return kNoPing;
    }
    const uint64_t aged = nowNs + kGoodbyeGraceNs > kHeartbeatTimeoutNs
        ? nowNs + kGoodbyeGraceNs - kHeartbeatTimeoutNs
        : kNoPing;
    return aged < lastPingNs ? PingStamp(aged) : lastPingNs;
}

inline bool DeviceShouldBePresent(
    uint64_t lastPingNs, uint64_t nowNs, uint64_t timeoutNs = kHeartbeatTimeoutNs)
{
    if (lastPingNs == kNoPing) {
        return false;
    }
    if (nowNs <= lastPingNs) {
        return true;
    }
    return nowNs - lastPingNs < timeoutNs;
}

// Nanoseconds until DeviceShouldBePresent() would turn false, or kNoChange when
// it is already false (only a ping can change it then).
inline uint64_t NsUntilChange(
    uint64_t lastPingNs, uint64_t nowNs, uint64_t timeoutNs = kHeartbeatTimeoutNs)
{
    if (!DeviceShouldBePresent(lastPingNs, nowNs, timeoutNs)) {
        return kNoChange;
    }
    return lastPingNs + timeoutNs - nowNs;
}

} // namespace vi

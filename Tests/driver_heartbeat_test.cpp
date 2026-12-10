// End-to-end test of the built driver's heartbeat, without coreaudiod: loads the
// driver binary in this process, plays the part of the HAL (a fake host that
// records notifications), and checks the virtual mic appears on a ping and
// disappears when the pings stop (also while another app is running I/O on it).
//
//   scripts/build-driver.sh
//   clang++ -std=c++17 Tests/driver_heartbeat_test.cpp -framework CoreAudio -framework CoreFoundation -o /tmp/dht
//   /tmp/dht build/driver/VoiceIsolator.driver/Contents/MacOS/VoiceIsolator
//
// Takes about 12 s (it waits out the 5 s timeout once). Exits non-zero on failure.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <mutex>
#include <thread>
#include <vector>

namespace {

constexpr AudioObjectPropertySelector kHeartbeat = 'viHb';
constexpr AudioObjectPropertySelector kGoodbye = 'viBy';
constexpr AudioObjectPropertySelector kActiveUsers = 'viUs';

std::mutex gMutex;
std::vector<std::pair<AudioObjectID, AudioObjectPropertySelector>> gNotes;
int gFailures = 0;

#define CHECK(cond, what)                                                              \
    do {                                                                               \
        if (cond) {                                                                    \
            std::printf("  ok   %s\n", what);                                          \
        } else {                                                                       \
            std::printf("  FAIL %s\n", what);                                          \
            gFailures++;                                                               \
        }                                                                              \
    } while (0)

OSStatus HostPropertiesChanged(AudioServerPlugInHostRef, AudioObjectID objectID, UInt32 count,
    const AudioObjectPropertyAddress* addresses)
{
    std::lock_guard<std::mutex> lock(gMutex);
    for (UInt32 i = 0; i < count; i++) {
        gNotes.emplace_back(objectID, addresses[i].mSelector);
    }
    return 0;
}
OSStatus HostCopyFromStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef* out)
{
    if (out) *out = nullptr;
    return kAudioHardwareUnknownPropertyError;
}
OSStatus HostWriteToStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef) { return 0; }
OSStatus HostDeleteFromStorage(AudioServerPlugInHostRef, CFStringRef) { return 0; }
OSStatus HostRequestConfigChange(AudioServerPlugInHostRef, AudioObjectID, UInt64, void*) { return 0; }

AudioServerPlugInHostInterface gHost = {
    HostPropertiesChanged,
    HostCopyFromStorage,
    HostWriteToStorage,
    HostDeleteFromStorage,
    HostRequestConfigChange,
};

AudioServerPlugInDriverRef gDriver = nullptr;

AudioObjectPropertyAddress Addr(AudioObjectPropertySelector sel)
{
    return {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}

std::vector<AudioObjectID> DeviceList()
{
    auto a = Addr(kAudioPlugInPropertyDeviceList);
    UInt32 size = 0;
    if ((*gDriver)->GetPropertyDataSize(gDriver, kAudioObjectPlugInObject, 0, &a, 0, nullptr, &size)) {
        return {};
    }
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    if (!ids.empty()) {
        (*gDriver)->GetPropertyData(
            gDriver, kAudioObjectPlugInObject, 0, &a, 0, nullptr, size, &size, ids.data());
    }
    return ids;
}

OSStatus SetSignal(AudioObjectPropertySelector sel)
{
    auto a = Addr(sel);
    CFPropertyListRef value = kCFBooleanTrue;
    return (*gDriver)->SetPropertyData(
        gDriver, kAudioObjectPlugInObject, 0, &a, 0, nullptr, sizeof(value), &value);
}

int ActiveUsers(AudioObjectID device)
{
    auto a = Addr(kActiveUsers);
    CFPropertyListRef value = nullptr;
    UInt32 size = sizeof(value);
    if ((*gDriver)->GetPropertyData(gDriver, device, 0, &a, 0, nullptr, size, &size, &value)) {
        return -1;
    }
    int n = -1;
    if (value) {
        CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberIntType, &n);
        CFRelease(value);
    }
    return n;
}

bool DeviceListNotified()
{
    std::lock_guard<std::mutex> lock(gMutex);
    for (auto& [obj, sel] : gNotes) {
        if (obj == kAudioObjectPlugInObject && sel == kAudioPlugInPropertyDeviceList) {
            return true;
        }
    }
    return false;
}

void ClearNotes()
{
    std::lock_guard<std::mutex> lock(gMutex);
    gNotes.clear();
}

// Polls until the device count matches or the deadline passes.
bool WaitForCount(size_t want, double seconds)
{
    auto end = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);
    while (std::chrono::steady_clock::now() < end) {
        if (DeviceList().size() == want) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return DeviceList().size() == want;
}

void Sleep(double seconds)
{
    std::this_thread::sleep_for(std::chrono::duration<double>(seconds));
}

} // namespace

int main(int argc, char** argv)
{
    if (argc != 2) {
        std::fprintf(stderr, "usage: %s <path to driver binary>\n", argv[0]);
        return 2;
    }
    void* lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        std::fprintf(stderr, "could not load the driver binary\n");
        return 2;
    }
    using Factory = void* (*)(CFAllocatorRef, CFUUIDRef);
    auto factory = reinterpret_cast<Factory>(dlsym(lib, "VoiceIsolatorEntryPoint"));
    if (!factory) {
        std::fprintf(stderr, "driver entry point missing\n");
        return 2;
    }
    gDriver = static_cast<AudioServerPlugInDriverRef>(factory(kCFAllocatorDefault, kAudioServerPlugInTypeUUID));
    if (!gDriver || (*gDriver)->Initialize(gDriver, &gHost) != 0) {
        std::fprintf(stderr, "driver did not initialise\n");
        return 2;
    }

    std::printf("At load\n");
    CHECK(DeviceList().empty(), "device absent until the first ping");
    {
        auto a = Addr(kHeartbeat);
        Boolean settable = false;
        OSStatus st = (*gDriver)->IsPropertySettable(gDriver, kAudioObjectPlugInObject, 0, &a, &settable);
        CHECK(st == 0 && settable, "heartbeat property is settable on the plugin object");
        a = Addr(kGoodbye);
        settable = false;
        st = (*gDriver)->IsPropertySettable(gDriver, kAudioObjectPlugInObject, 0, &a, &settable);
        CHECK(st == 0 && settable, "goodbye property is settable on the plugin object");
    }

    std::printf("First ping\n");
    ClearNotes();
    CHECK(SetSignal(kHeartbeat) == 0, "ping accepted");
    CHECK(WaitForCount(1, 0.5), "device present within 0.5 s of the ping");
    CHECK(DeviceListNotified(), "HAL told the device list changed");
    const auto ids = DeviceList();
    const AudioObjectID device = ids.empty() ? kAudioObjectUnknown : ids[0];

    std::printf("Another app starts listening\n");
    AudioServerPlugInClientInfo client = {};
    client.mClientID = 42;
    client.mProcessID = 4242;
    client.mIsNativeEndian = true;
    client.mBundleID = CFSTR("com.example.listener");
    CHECK((*gDriver)->AddDeviceClient(gDriver, device, &client) == 0, "client added");
    CHECK((*gDriver)->StartIO(gDriver, device, client.mClientID) == 0, "client IO started");
    CHECK(ActiveUsers(device) == 1, "listener count is 1");

    std::printf("Pings keep it alive\n");
    for (int i = 0; i < 3; i++) {
        Sleep(1.0);
        SetSignal(kHeartbeat);
    }
    CHECK(DeviceList().size() == 1, "still present after 3 s of pings");

    std::printf("Pings stop (app quit or killed)\n");
    ClearNotes();
    Sleep(3.0);
    CHECK(DeviceList().size() == 1, "still present 3 s after the last ping");
    CHECK(WaitForCount(0, 3.0), "gone within 6 s of the last ping");
    CHECK(DeviceListNotified(), "HAL told the device list changed");
    CHECK(ActiveUsers(device) == 0, "listener count reset to 0 on removal");
    CHECK((*gDriver)->StopIO(gDriver, device, client.mClientID) == 0, "late StopIO on the removed device is harmless");
    CHECK((*gDriver)->RemoveDeviceClient(gDriver, device, &client) == 0, "late client removal is harmless");

    std::printf("A client starts I/O on the removed device (late or racing StartIO)\n");
    AudioServerPlugInClientInfo late = client;
    late.mClientID = 43;
    late.mProcessID = 4343;
    (*gDriver)->AddDeviceClient(gDriver, device, &late);
    (*gDriver)->StartIO(gDriver, device, late.mClientID);
    CHECK(ActiveUsers(device) == 0, "not counted while the device is removed");

    std::printf("App comes back\n");
    ClearNotes();
    SetSignal(kHeartbeat);
    CHECK(WaitForCount(1, 0.5), "device back within 0.5 s");
    CHECK(!DeviceList().empty() && DeviceList()[0] == device, "same device object id");
    CHECK(ActiveUsers(device) == 0, "listener count still 0 (no phantom listener)");
    (*gDriver)->StopIO(gDriver, device, late.mClientID);
    (*gDriver)->RemoveDeviceClient(gDriver, device, &late);
    {
        bool aliveNoted = false;
        std::lock_guard<std::mutex> lock(gMutex);
        for (auto& [obj, sel] : gNotes) {
            aliveNoted |= obj == device && sel == kAudioDevicePropertyDeviceIsAlive;
        }
        CHECK(aliveNoted, "HAL told the device is alive again");
    }
    {
        auto a = Addr(kAudioDevicePropertyDeviceIsAlive);
        UInt32 alive = 0, size = sizeof(alive);
        (*gDriver)->GetPropertyData(gDriver, device, 0, &a, 0, nullptr, size, &size, &alive);
        CHECK(alive == 1, "device reports alive");
    }
    AudioServerPlugInClientInfo fresh = client;
    fresh.mClientID = 44;
    fresh.mProcessID = 4444;
    (*gDriver)->AddDeviceClient(gDriver, device, &fresh);
    (*gDriver)->StartIO(gDriver, device, fresh.mClientID);
    CHECK(ActiveUsers(device) == 1, "a new listener after the re-add is counted");
    (*gDriver)->StopIO(gDriver, device, fresh.mClientID);
    (*gDriver)->RemoveDeviceClient(gDriver, device, &fresh);
    CHECK(ActiveUsers(device) == 0, "and uncounted when it stops");

    std::printf("Another app instance quits while this one keeps pinging\n");
    SetSignal(kHeartbeat);
    ClearNotes();
    CHECK(SetSignal(kGoodbye) == 0, "goodbye accepted");
    Sleep(0.3);
    CHECK(DeviceList().size() == 1, "still present 0.3 s after the other instance's goodbye");
    Sleep(0.7);
    SetSignal(kHeartbeat); // the running instance's next ping
    Sleep(1.0);
    CHECK(DeviceList().size() == 1, "still present 2 s after the other instance's goodbye");
    CHECK(!DeviceListNotified(), "never removed in between");

    std::printf("Clean quit (no more pings)\n");
    SetSignal(kHeartbeat);
    SetSignal(kGoodbye);
    Sleep(1.0);
    CHECK(DeviceList().size() == 1, "still present 1 s after goodbye (grace for another instance)");
    CHECK(WaitForCount(0, 1.0), "gone within 2 s of goodbye");
    SetSignal(kHeartbeat);
    CHECK(WaitForCount(1, 0.5), "a ping after goodbye brings it back");

    std::printf(gFailures ? "%d FAILED\n" : "driver heartbeat ok\n", gFailures);
    // Skip static destructors: the driver lives for the life of coreaudiod.
    std::fflush(stdout);
    std::_Exit(gFailures ? 1 : 0);
}

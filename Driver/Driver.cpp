// Voice Isolator virtual microphone.
//
// A CoreAudio Audio Server Plug-In (HAL driver) built on libASPL. It creates one
// device, "Voice Isolator Microphone", with an output stream and an input stream.
// The Voice Isolator app plays the cleaned-up voice into the output side, and any
// app that picks the device as its microphone (Zoom, Meet, Discord, Teams, ...)
// reads it back from the input side.
//
// Samples are stored in a ring buffer indexed by the HAL sample time, the same way
// a hardware loopback works. Every frame remembers the sample time it was written
// at, so a reader only gets audio that is actually there: when the app is not
// running, the microphone side returns silence instead of looping stale audio.
//
// Fork (Promostrat): the device exists only while the app is running. The app
// pings a custom property on the plugin object about once a second; with no ping
// for 5 s (app quit, crashed or killed) the device is removed, so other apps see
// it disappear and fall back to their next microphone. See HeartbeatMonitor.

#include "HeartbeatPolicy.hpp"

#include <aspl/Driver.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <memory>
#include <mutex>
#include <os/log.h>
#include <set>
#include <string>
#include <thread>
#include <time.h>
#include <vector>

namespace {

constexpr UInt32 kSampleRate = 48000;
constexpr UInt32 kChannels = 2;
constexpr UInt64 kRingFrames = 1 << 15; // ~0.68 s at 48 kHz, power of two.

constexpr const char* kDeviceName = "Voice Isolator Microphone";
constexpr const char* kDeviceUID = "VoiceIsolatorDevice_UID";
constexpr const char* kModelUID = "VoiceIsolatorModel_UID";
constexpr const char* kManufacturer = "Prompt Digital";

// Bundle ID of the Mac Voice Isolator app. Its own I/O (playing the cleaned
// voice into the device) does not count as someone using the microphone.
constexpr const char* kAppBundleID = "agency.prompt-digital.VoiceIsolator";

// Custom property: number of other apps currently doing I/O on the device
// (a CFNumber). The app listens to it and only opens the real microphone
// while it is above zero, so macOS shows the mic as in use only during calls.
constexpr AudioObjectPropertySelector kActiveUsersSelector = 'viUs';

// Custom properties on the plugin object (which, unlike the device, always exists).
// Setting 'viHb' to any value is a ping from the app: "I'm running". Setting 'viBy'
// to any value says an app instance is quitting: the device goes 1.5 s later
// instead of after the timeout, unless another ping arrives (a second instance
// quitting must not remove the mic under the one still running). The values are ignored: any process may set them, and the
// worst it can do is show or hide the virtual mic. Reading 'viHb' gives a CFBoolean
// saying whether the device is present now (for diagnostics).
constexpr AudioObjectPropertySelector kHeartbeatSelector = 'viHb';
constexpr AudioObjectPropertySelector kGoodbyeSelector = 'viBy';

AudioStreamBasicDescription FloatFormat()
{
    AudioStreamBasicDescription fmt = {};
    fmt.mSampleRate = kSampleRate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags =
        kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    fmt.mBitsPerChannel = 32;
    fmt.mChannelsPerFrame = kChannels;
    fmt.mBytesPerFrame = sizeof(Float32) * kChannels;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = fmt.mBytesPerFrame;
    return fmt;
}

class LoopbackHandler : public aspl::ControlRequestHandler, public aspl::IORequestHandler
{
public:
    LoopbackHandler()
        : samples_(kRingFrames * kChannels, 0.0f)
        , stamps_(kRingFrames, -1)
    {
    }

    OSStatus OnStartIO() override
    {
        std::fill(samples_.begin(), samples_.end(), 0.0f);
        std::fill(stamps_.begin(), stamps_.end(), -1);
        return kAudioHardwareNoError;
    }

    // Realtime thread: the app's processed voice arrives here.
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        const void* bytes,
        UInt32 bytesCount) override
    {
        const auto* src = static_cast<const Float32*>(bytes);
        const UInt32 frames = bytesCount / (sizeof(Float32) * kChannels);
        const SInt64 start = static_cast<SInt64>(timestamp);

        for (UInt32 i = 0; i < frames; i++) {
            const SInt64 t = start + i;
            const UInt64 slot = static_cast<UInt64>(t) & (kRingFrames - 1);
            std::memcpy(&samples_[slot * kChannels], &src[i * kChannels],
                sizeof(Float32) * kChannels);
            stamps_[slot] = t;
        }
    }

    // Realtime thread: apps using the microphone read from here.
    void OnReadClientInput(const std::shared_ptr<aspl::Client>& client,
        const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        void* bytes,
        UInt32 bytesCount) override
    {
        auto* dst = static_cast<Float32*>(bytes);
        const UInt32 frames = bytesCount / (sizeof(Float32) * kChannels);
        const SInt64 start = static_cast<SInt64>(timestamp);

        for (UInt32 i = 0; i < frames; i++) {
            const SInt64 t = start + i;
            const UInt64 slot = static_cast<UInt64>(t) & (kRingFrames - 1);
            if (stamps_[slot] == t) {
                std::memcpy(&dst[i * kChannels], &samples_[slot * kChannels],
                    sizeof(Float32) * kChannels);
            } else {
                std::memset(&dst[i * kChannels], 0, sizeof(Float32) * kChannels);
            }
        }
    }

private:
    std::vector<Float32> samples_;
    std::vector<SInt64> stamps_;
};

// Device that counts the apps (other than ours) that are running I/O on it.
class VoiceIsolatorDevice : public aspl::Device
{
public:
    VoiceIsolatorDevice(std::shared_ptr<const aspl::Context> context,
        const aspl::DeviceParameters& params)
        : aspl::Device(context, params)
    {
        RegisterCustomProperty(kActiveUsersSelector, [this]() -> CFPropertyListRef {
            int count = ActiveUsers();
            return static_cast<CFPropertyListRef>(
                CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &count));
        });
    }

    bool GetIsAlive() const override
    {
        return alive_.load();
    }

    // Called just before the device is removed from the plugin (non-realtime
    // thread). Tells clients the device is dead and forgets who was listening:
    // the HAL tears down their I/O with the device, and when the device comes
    // back its listener count must start from zero, never from stale clients.
    // While not alive, StartIO is not counted (see Track), so a StartIO racing
    // the removal or arriving after it can't leave a phantom listener.
    void WillBeRemoved()
    {
        bool changed;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            alive_.store(false);
            changed = !users_.empty();
            users_.clear();
        }
        NotifyPropertyChanged(kAudioDevicePropertyDeviceIsAlive);
        if (changed) {
            NotifyPropertyChanged(kActiveUsersSelector);
        }
    }

    // Called just before the device is added back: starts the listener count
    // from zero. No notification here: the HAL doesn't know the device yet
    // (DidAppear() tells it once the device is back).
    void WillBeAdded()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        users_.clear();
        alive_.store(true);
    }

    // Called right after the device is added back: in case the HAL cached
    // "not alive" from before the removal.
    void DidAppear()
    {
        NotifyPropertyChanged(kAudioDevicePropertyDeviceIsAlive);
    }

    OSStatus StartIO(AudioObjectID objectID, UInt32 clientID) override
    {
        OSStatus status = aspl::Device::StartIO(objectID, clientID);
        if (status == kAudioHardwareNoError) {
            Track(clientID, true);
        }
        return status;
    }

    OSStatus StopIO(AudioObjectID objectID, UInt32 clientID) override
    {
        OSStatus status = aspl::Device::StopIO(objectID, clientID);
        Track(clientID, false);
        return status;
    }

    OSStatus RemoveClient(AudioObjectID objectID,
        const AudioServerPlugInClientInfo* rawClientInfo) override
    {
        if (rawClientInfo) {
            Track(rawClientInfo->mClientID, false);
        }
        return aspl::Device::RemoveClient(objectID, rawClientInfo);
    }

private:
    int ActiveUsers() const
    {
        std::lock_guard<std::mutex> lock(mutex_);
        return static_cast<int>(users_.size());
    }

    void Track(UInt32 clientID, bool running)
    {
        if (running) {
            auto client = GetClientByID(clientID);
            if (client && client->GetBundleID() == kAppBundleID) {
                return;
            }
        }
        bool changed;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (running && !alive_.load()) {
                return; // removed (or being removed): nobody can be listening
            }
            changed = running ? users_.insert(clientID).second : users_.erase(clientID) > 0;
        }
        if (changed) {
            NotifyPropertyChanged(kActiveUsersSelector);
        }
    }

    mutable std::mutex mutex_;
    std::set<UInt32> users_;
    std::atomic<bool> alive_ {true};
};

// Nanoseconds on a clock that stops while the Mac sleeps, so sleep never counts
// as a missed ping (the app can't ping while asleep either).
uint64_t UptimeNs()
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

// Adds and removes the device as the app's pings come and go.
//
// Threads: Ping() and Goodbye() run on HAL property threads (never realtime);
// they only store a time and wake the worker. All AddDevice/RemoveDevice calls
// happen on the worker, one at a time. The worker is an ordinary thread that
// never touches the realtime I/O path. libASPL's Plugin::AddDevice/RemoveDevice
// take the plugin's write mutex, then (via Device::RequestOwnershipChange) the
// device's write mutex and the base-object write mutexes of both the plugin and
// the device (Object::AddOwnedObject/RemoveOwnedObject, AttachOwner/DetachOwner).
// The I/O calls (DoIOOperation and the IORequestHandler) take none of these. The
// device object stays alive (owned here), so HAL calls still in flight on it
// remain valid after removal.
class HeartbeatMonitor
{
public:
    HeartbeatMonitor(std::shared_ptr<aspl::Plugin> plugin,
        std::shared_ptr<VoiceIsolatorDevice> device)
        : plugin_(std::move(plugin))
        , device_(std::move(device))
    {
    }

    void Ping()
    {
        lastPing_.store(vi::PingStamp(UptimeNs()));
        Wake();
    }

    // Ages the last ping instead of forgetting it (see vi::AfterGoodbye).
    void Goodbye()
    {
        const uint64_t now = UptimeNs();
        uint64_t last = lastPing_.load();
        while (!lastPing_.compare_exchange_weak(last, vi::AfterGoodbye(last, now))) {
        }
        Wake();
    }

    bool IsPresent() const
    {
        return present_.load();
    }

private:
    // Runs on a HAL thread: no exception may escape into coreaudiod.
    void Wake()
    {
        try {
            // Started on the first signal, so the HAL host is already set up and
            // the device-list notifications reach it. If starting the thread
            // throws, the flag stays unset and the next ping tries again.
            std::call_once(started_, [this] { std::thread([this] { Run(); }).detach(); });
            {
                std::lock_guard<std::mutex> lock(mutex_);
                wake_ = true;
            }
            cv_.notify_one();
        } catch (const std::exception& e) {
            os_log_error(OS_LOG_DEFAULT, "VoiceIsolator driver: heartbeat worker failed: %{public}s", e.what());
        } catch (...) {
            os_log_error(OS_LOG_DEFAULT, "VoiceIsolator driver: heartbeat worker failed");
        }
    }

    void Run()
    {
        std::unique_lock<std::mutex> lock(mutex_);
        for (;;) {
            const uint64_t last = lastPing_.load();
            const uint64_t now = UptimeNs();
            const bool want = vi::DeviceShouldBePresent(last, now);

            if (want != present_.load()) {
                lock.unlock();
                if (want) {
                    device_->WillBeAdded();
                    plugin_->AddDevice(device_);
                    device_->DidAppear();
                } else {
                    device_->WillBeRemoved();
                    plugin_->RemoveDevice(device_);
                }
                present_.store(want);
                lock.lock();
                continue; // a ping may have landed meanwhile: decide again
            }

            // Sleep until the timeout could expire, at most 1 s at a time (the
            // wait's own clock may run during sleep; the decision above doesn't).
            const uint64_t untilChange = vi::NsUntilChange(last, now);
            if (untilChange == vi::kNoChange) {
                cv_.wait(lock, [this] { return wake_; });
            } else {
                const auto wait = std::chrono::nanoseconds(
                    std::min<uint64_t>(untilChange, 1'000'000'000ull));
                cv_.wait_for(lock, wait, [this] { return wake_; });
            }
            wake_ = false;
        }
    }

    const std::shared_ptr<aspl::Plugin> plugin_;
    const std::shared_ptr<VoiceIsolatorDevice> device_;
    std::atomic<uint64_t> lastPing_ {vi::kNoPing};
    std::atomic<bool> present_ {false};
    std::once_flag started_;
    std::mutex mutex_;
    std::condition_variable cv_;
    bool wake_ = false;
};

std::shared_ptr<aspl::Driver> CreateDriver()
{
    auto context = std::make_shared<aspl::Context>();

    aspl::DeviceParameters deviceParams;
    deviceParams.Name = kDeviceName;
    deviceParams.Manufacturer = kManufacturer;
    deviceParams.DeviceUID = kDeviceUID;
    deviceParams.ModelUID = kModelUID;
    deviceParams.SampleRate = kSampleRate;
    deviceParams.ChannelCount = kChannels;
    deviceParams.EnableMixing = true;
    deviceParams.CanBeDefault = true;
    deviceParams.CanBeDefaultForSystemSounds = false;

    auto device = std::make_shared<VoiceIsolatorDevice>(context, deviceParams);

    aspl::StreamParameters outParams;
    outParams.Direction = aspl::Direction::Output;
    outParams.Format = FloatFormat();
    outParams.StartingChannel = 1;
    device->AddStreamAsync(outParams);

    aspl::StreamParameters inParams;
    inParams.Direction = aspl::Direction::Input;
    inParams.Format = FloatFormat();
    inParams.StartingChannel = 1;
    device->AddStreamWithControlsAsync(inParams);

    auto handler = std::make_shared<LoopbackHandler>();
    device->SetControlHandler(handler);
    device->SetIOHandler(handler);

    auto plugin = std::make_shared<aspl::Plugin>(context);

    // The device starts absent and appears on the app's first ping. The monitor
    // is never freed: the driver lives as long as coreaudiod, and its detached
    // worker thread must never outlive it at process exit.
    auto* monitor = new HeartbeatMonitor(plugin, device);
    plugin->RegisterCustomProperty(
        kHeartbeatSelector,
        [monitor]() -> CFPropertyListRef {
            return CFRetain(monitor->IsPresent() ? kCFBooleanTrue : kCFBooleanFalse);
        },
        [monitor](CFPropertyListRef) { monitor->Ping(); });
    plugin->RegisterCustomProperty(
        kGoodbyeSelector,
        []() -> CFPropertyListRef { return CFRetain(kCFBooleanFalse); },
        [monitor](CFPropertyListRef) { monitor->Goodbye(); });

    return std::make_shared<aspl::Driver>(context, plugin);
}

} // namespace

extern "C" void* VoiceIsolatorEntryPoint(CFAllocatorRef allocator, CFUUIDRef typeUUID)
{
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }

    static std::shared_ptr<aspl::Driver> driver = CreateDriver();

    return driver->GetReference();
}

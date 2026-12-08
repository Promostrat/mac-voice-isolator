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

#include <aspl/Driver.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <memory>
#include <mutex>
#include <set>
#include <string>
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
            changed = running ? users_.insert(clientID).second : users_.erase(clientID) > 0;
        }
        if (changed) {
            NotifyPropertyChanged(kActiveUsersSelector);
        }
    }

    mutable std::mutex mutex_;
    std::set<UInt32> users_;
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
    plugin->AddDevice(device);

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

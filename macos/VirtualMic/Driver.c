// Fixed-format, in-process AudioServerPlugIn. No client HAL calls, files or IPC.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { Plugin = kAudioObjectPlugInObject, Device, Input, Output };
enum { Rate = 48000, Capacity = 16384, Period = 16384, BytesPerFrame = 8 };
#define DEVICE_UID CFSTR("org.quant-community.mac.virtual-mic")

static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *driver = &interface;
static AudioServerPlugInHostRef host;
static _Atomic UInt32 references, runningStarts;
static _Atomic bool active[] = { true, true };
static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
// Host lifecycle callbacks are serialized here. The IO path only reads
// runningStarts and never takes this lock or accesses this list.
typedef struct Client {
    UInt32 id;
    UInt32 starts;
    struct Client *next;
} Client;
static Client *registeredClients;
static void notify(AudioObjectID id, AudioObjectPropertySelector selector);
static double ticksPerFrame;
static _Atomic UInt64 origin, generation = 1;

// A slot contains a complete stereo frame. Sequence protects the association
// between timestamp, session and payload when a reader overlaps a wraparound.
// All fields are atomic, including the payload. No retries on the IO thread.
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 &&
               ATOMIC_BOOL_LOCK_FREE == 2, "Lock-free audio state required");
typedef struct {
    _Atomic UInt64 sequence, generation, timestamp, samples;
} Slot;
static Slot ring[Capacity];

static bool validDevice(AudioServerPlugInDriverRef ref, AudioObjectID id) {
    return ref == &driver && id == Device;
}

static ULONG retainDriver(void *ref) {
    return ref == &driver ? atomic_fetch_add(&references, 1) + 1 : 0;
}

static ULONG releaseDriver(void *ref) {
    if (ref != &driver) return 0;
    UInt32 n = atomic_load(&references);
    while (n && !atomic_compare_exchange_weak(&references, &n, n - 1)) {}
    return n ? n - 1 : 0;
}

static HRESULT query(void *ref, REFIID iid, LPVOID *result) {
    if (!result) return E_POINTER;
    *result = NULL;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, iid);
    bool supported = ref == &driver &&
        (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID));
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;
    retainDriver(ref);
    *result = ref;
    return S_OK;
}

__attribute__((visibility("default")))
void *QUANTMicrophoneFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    retainDriver(&driver);
    return &driver;
}

static OSStatus initialize(AudioServerPlugInDriverRef ref, AudioServerPlugInHostRef server) {
    if (ref != &driver || !server) return kAudioHardwareBadObjectError;
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.numer || !timebase.denom)
        return kAudioHardwareUnspecifiedError;
    ticksPerFrame = 1e9 * timebase.denom / (timebase.numer * (double)Rate);
    host = server;
    atomic_store(&origin, mach_absolute_time());
    return noErr;
}

static OSStatus create(AudioServerPlugInDriverRef ref, CFDictionaryRef description,
                       const AudioServerPlugInClientInfo *client, AudioObjectID *id) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroy(AudioServerPlugInDriverRef ref, AudioObjectID id) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus configure(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

// Call only while holding lifecycle.
static Client **findClient(UInt32 id) {
    Client **entry = &registeredClients;
    while (*entry && (*entry)->id != id) entry = &(*entry)->next;
    return entry;
}

static OSStatus addClient(AudioServerPlugInDriverRef ref, AudioObjectID id,
                          const AudioServerPlugInClientInfo *client) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    if (!client) return kAudioHardwareIllegalOperationError;
    Client *entry = calloc(1, sizeof(*entry));
    if (!entry) return kAudioHardwareUnspecifiedError;
    entry->id = client->mClientID;
    pthread_mutex_lock(&lifecycle);
    Client **slot = findClient(client->mClientID);
    bool duplicate = *slot != NULL;
    if (!duplicate) *slot = entry;
    pthread_mutex_unlock(&lifecycle);
    if (duplicate) {
        free(entry);
        return kAudioHardwareIllegalOperationError;
    }
    return noErr;
}

static OSStatus removeClient(AudioServerPlugInDriverRef ref, AudioObjectID id,
                             const AudioServerPlugInClientInfo *client) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    if (!client) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&lifecycle);
    Client **slot = findClient(client->mClientID);
    Client *entry = *slot;
    if (!entry) {
        pthread_mutex_unlock(&lifecycle);
        return kAudioHardwareIllegalOperationError;
    }
    *slot = entry->next;
    UInt32 count = atomic_load(&runningStarts);
    bool becameStopped = entry->starts && count == entry->starts;
    if (entry->starts) {
        atomic_store(&runningStarts, count - entry->starts);
        // WriteMix is collective. Discard audio from a disconnected sender.
        atomic_fetch_add(&generation, 1);
    }
    pthread_mutex_unlock(&lifecycle);
    free(entry);
    if (becameStopped) notify(Device, kAudioDevicePropertyDeviceIsRunning);
    return noErr;
}

static void notify(AudioObjectID id, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {
        selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    host->PropertiesChanged(host, id, 1, &address);
}

static OSStatus start(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&lifecycle);
    Client *entry = *findClient(client);
    UInt32 count = atomic_load(&runningStarts);
    if (!entry || count == UINT32_MAX || entry->starts == UINT32_MAX) {
        pthread_mutex_unlock(&lifecycle);
        return kAudioHardwareIllegalOperationError;
    }
    if (count == 0) {
        atomic_store(&origin, mach_absolute_time());
        atomic_fetch_add(&generation, 1);
    }
    ++entry->starts;
    atomic_store(&runningStarts, count + 1);
    pthread_mutex_unlock(&lifecycle);
    if (!count) notify(Device, kAudioDevicePropertyDeviceIsRunning);
    return noErr;
}

static OSStatus stop(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&lifecycle);
    Client *entry = *findClient(client);
    UInt32 count = atomic_load(&runningStarts);
    if (!entry || !entry->starts) {
        OSStatus status = entry ? kAudioHardwareNotRunningError : kAudioHardwareIllegalOperationError;
        pthread_mutex_unlock(&lifecycle);
        return status;
    }
    --entry->starts;
    atomic_store(&runningStarts, count - 1);
    atomic_fetch_add(&generation, 1);
    pthread_mutex_unlock(&lifecycle);
    if (count == 1) notify(Device, kAudioDevicePropertyDeviceIsRunning);
    return noErr;
}

static OSStatus zeroTime(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client,
                         Float64 *sample, UInt64 *time, UInt64 *seed) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    UInt64 base = atomic_load(&origin);
    UInt64 elapsed = mach_absolute_time() - base;
    // Derive the latest completed period directly, even after skipped polls.
    *sample = floor(elapsed / (Period * ticksPerFrame)) * Period;
    *time = base + (UInt64)round(*sample * ticksPerFrame);
    *seed = base;
    return noErr;
}

static OSStatus willDo(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client,
                       UInt32 operation, Boolean *enabled, Boolean *inPlace) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    *enabled = operation == kAudioServerPlugInIOOperationReadInput ||
               operation == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return noErr;
}

static OSStatus boundary(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client,
                         UInt32 operation, UInt32 count, const AudioServerPlugInIOCycleInfo *cycle) {
    return validDevice(ref, id) ? noErr : kAudioHardwareBadDeviceError;
}

static bool frameTime(const AudioTimeStamp *stamp, int64_t *frame) {
    // HAL's sample time is the exact frame on our mach_absolute_time timeline.
    // Avoid re-quantizing the host clock if the host provides both fields.
    double value;
    if (stamp->mFlags & kAudioTimeStampSampleTimeValid) {
        value = stamp->mSampleTime;
    } else if (stamp->mFlags & kAudioTimeStampHostTimeValid) {
        UInt64 base = atomic_load(&origin), time = stamp->mHostTime;
        value = (time >= base ? (double)(time - base) : -(double)(base - time)) / ticksPerFrame;
    } else {
        return false;
    }
    if (!isfinite(value) || fabs(value) >= 0x1p53) return false;
    *frame = (int64_t)round(value);
    return true;
}

static void publish(Slot *slot, UInt64 session, UInt64 frame, UInt64 bits) {
    UInt64 version = atomic_load(&slot->sequence);
    if ((version & 1) || !atomic_compare_exchange_strong(&slot->sequence, &version, version + 1))
        return;
    atomic_store(&slot->generation, session);
    atomic_store(&slot->timestamp, frame);
    atomic_store(&slot->samples, bits);
    atomic_store(&slot->sequence, version + 2);
}

static UInt64 fetch(const Slot *slot, UInt64 session, UInt64 frame) {
    UInt64 version = atomic_load(&slot->sequence);
    if ((version & 1) || atomic_load(&slot->generation) != session ||
        atomic_load(&slot->timestamp) != frame) return 0;
    UInt64 bits = atomic_load(&slot->samples);
    return atomic_load(&slot->sequence) == version ? bits : 0;
}

static OSStatus transfer(AudioServerPlugInDriverRef ref, AudioObjectID id, AudioObjectID stream,
                         UInt32 client, UInt32 operation, UInt32 count,
                         const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) {
    if (!validDevice(ref, id)) return kAudioHardwareBadDeviceError;
    bool read = operation == kAudioServerPlugInIOOperationReadInput;
    if (!read && operation != kAudioServerPlugInIOOperationWriteMix)
        return kAudioHardwareUnsupportedOperationError;
    if (stream != (read ? Input : Output)) return kAudioHardwareBadObjectError;
    if (!count) return noErr;
    if (!main || !cycle) return kAudioHardwareIllegalOperationError;
    size_t bytes = (size_t)count * BytesPerFrame;
    UInt64 session = atomic_load(&generation);
    int64_t frame;
    if (count > Capacity || !atomic_load(&runningStarts) ||
        !atomic_load(&active[0]) || !atomic_load(&active[1]) ||
        !frameTime(read ? &cycle->mInputTime : &cycle->mOutputTime, &frame)) {
        if (read) memset(main, 0, bytes);
        else atomic_fetch_add(&generation, 1);
        return noErr;
    }
    for (UInt32 i = 0; i < count; ++i, ++frame) {
        Slot *slot = &ring[(UInt64)frame % Capacity];
        uint8_t *pair = (uint8_t *)main + i * BytesPerFrame;
        UInt64 bits;
        if (read) {
            bits = fetch(slot, session, frame);
            memcpy(pair, &bits, BytesPerFrame);
        } else {
            memcpy(&bits, pair, BytesPerFrame);
            publish(slot, session, frame, bits);
        }
    }
    if (read && session != atomic_load(&generation)) memset(main, 0, bytes);
    return noErr;
}

// A single property description serves HasProperty, size, read and write checks.
typedef struct {
    UInt32 size;
    bool writable, isString;
    union {
        UInt32 words[2];
        CFStringRef string;
        Float64 rate;
        AudioValueRange range;
        AudioStreamRangedDescription format;
        AudioChannelLayout layout;
    } data;
} Property;

static const AudioStreamBasicDescription pcm = {
    .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = BytesPerFrame, .mFramesPerPacket = 1,
    .mBytesPerFrame = BytesPerFrame, .mChannelsPerFrame = 2, .mBitsPerChannel = 32
};

static const AudioClassID classes[] = {
    0, kAudioPlugInClassID, kAudioDeviceClassID, kAudioStreamClassID, kAudioStreamClassID
};

static OSStatus word(Property *value, UInt32 number) {
    value->size = sizeof(UInt32);
    value->data.words[0] = number;
    return noErr;
}

static OSStatus string(Property *value, CFStringRef text) {
    value->size = sizeof(CFStringRef);
    value->isString = true;
    value->data.string = text;
    return noErr;
}

static OSStatus children(AudioObjectID id, AudioObjectPropertyScope scope, UInt32 size,
                         const void *qualifier, Property *value) {
    if (size && (!qualifier || size % sizeof(AudioClassID))) return kAudioHardwareBadPropertySizeError;
    if (id > Device) return noErr;
    if (size) {
        bool include = false;
        for (UInt32 pos = 0; pos < size; pos += sizeof(AudioClassID)) {
            AudioClassID type;
            memcpy(&type, (const uint8_t *)qualifier + pos, sizeof(type));
            if (type == kAudioObjectClassID || type == kAudioObjectClassIDWildcard ||
                type == classes[id + 1]) include = true;
        }
        if (!include) return noErr;
    }
    if (id == Plugin) return word(value, Device);
    if (scope == kAudioObjectPropertyScopeInput) return word(value, Input);
    if (scope == kAudioObjectPropertyScopeOutput) return word(value, Output);
    value->size = sizeof(value->data.words);
    value->data.words[0] = Input;
    value->data.words[1] = Output;
    return noErr;
}

static OSStatus describe(AudioServerPlugInDriverRef ref, AudioObjectID id,
                         const AudioObjectPropertyAddress *address, UInt32 size,
                         const void *qualifier, Property *value) {
    if (ref != &driver || id < Plugin || id > Output) return kAudioHardwareBadObjectError;
    if (!address || address->mElement != kAudioObjectPropertyElementMain)
        return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertyScope scope = address->mScope;
    AudioObjectPropertySelector key = address->mSelector;
    bool global = scope == kAudioObjectPropertyScopeGlobal;
    if (!global && (id != Device || (scope != kAudioObjectPropertyScopeInput &&
                                    scope != kAudioObjectPropertyScopeOutput)))
        return kAudioHardwareUnknownPropertyError;
    *value = (Property){0};
    if (key == kAudioObjectPropertyOwnedObjects)
        return children(id, scope, size, qualifier, value);
    if (id == Device) {
        switch (key) {
            case kAudioDevicePropertyStreams: return children(id, scope, 0, NULL, value);
            case kAudioObjectPropertyControlList: return noErr;
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyLatency: return word(value, 0);
            case kAudioDevicePropertyPreferredChannelsForStereo:
                value->size = sizeof(value->data.words);
                value->data.words[0] = 1;
                value->data.words[1] = 2;
                return noErr;
            case kAudioDevicePropertyPreferredChannelLayout:
                value->size = offsetof(AudioChannelLayout, mChannelDescriptions);
                value->data.layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                return noErr;
        }
    }
    if (!global) return kAudioHardwareUnknownPropertyError;
    switch (key) {
        case kAudioObjectPropertyBaseClass: return word(value, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return word(value, classes[id]);
        case kAudioObjectPropertyOwner:
            return word(value, id == Plugin ? kAudioObjectUnknown : id == Device ? Plugin : Device);
        case kAudioObjectPropertyManufacturer: return string(value, CFSTR("QUANT Community"));
        case kAudioObjectPropertyName:
            return string(value, id == Input ? CFSTR("QUANT Microphone Input") :
                                 id == Output ? CFSTR("QUANT Microphone Output") : CFSTR("QUANT Microphone"));
    }
    if (id == Plugin) {
        switch (key) {
            case kAudioPlugInPropertyBundleID:
                return string(value, CFSTR("org.quant-community.mac.virtual-mic.driver"));
            case kAudioPlugInPropertyResourceBundle: return string(value, CFSTR(""));
            case kAudioPlugInPropertyDeviceList: return word(value, Device);
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList: return noErr;
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyTranslateUIDToBox:
            case kAudioPlugInPropertyTranslateUIDToClockDevice:
                return word(value, kAudioObjectUnknown); // Resolved only when read.
        }
    } else if (id == Device) {
        switch (key) {
            case kAudioDevicePropertyDeviceUID: return string(value, DEVICE_UID);
            case kAudioDevicePropertyModelUID:
                return string(value, CFSTR("org.quant-community.mac.virtual-mic.stereo"));
            case kAudioDevicePropertyTransportType: return word(value, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: return word(value, Device);
            case kAudioDevicePropertyClockDomain:
            // The macOS 27 SDK names this selector kAudioDevicePropertyWantsStreamFormatsRestored.
            // Answer the same query when the fixed 48 kHz driver is built with an older SDK.
            case 'resf':
            case kAudioDevicePropertyIsHidden: return word(value, 0);
            case kAudioDevicePropertyClockIsStable:
            case kAudioDevicePropertyDeviceIsAlive: return word(value, 1);
            case kAudioDevicePropertyDeviceIsRunning: return word(value, atomic_load(&runningStarts) != 0);
            case kAudioDevicePropertyClockAlgorithm: return word(value, kAudioDeviceClockAlgorithmRaw);
            case kAudioDevicePropertyZeroTimeStampPeriod: return word(value, Period);
            case kAudioDevicePropertyNominalSampleRate:
                value->size = sizeof(Float64);
                value->data.rate = Rate;
                return noErr;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                value->size = sizeof(AudioValueRange);
                value->data.range = (AudioValueRange){Rate, Rate};
                return noErr;
        }
    } else {
        switch (key) {
            case kAudioStreamPropertyIsActive:
                value->writable = true;
                return word(value, atomic_load(&active[id - Input]));
            case kAudioStreamPropertyDirection: return word(value, id == Input);
            case kAudioStreamPropertyTerminalType:
                return word(value, id == Input ? kAudioStreamTerminalTypeMicrophone :
                                                   kAudioStreamTerminalTypeLine);
            case kAudioStreamPropertyStartingChannel: return word(value, 1);
            case kAudioStreamPropertyLatency: return word(value, 0);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                value->size = sizeof(pcm);
                value->data.format.mFormat = pcm;
                return noErr;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                value->size = sizeof(AudioStreamRangedDescription);
                value->data.format = (AudioStreamRangedDescription){pcm, {Rate, Rate}};
                return noErr;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static Boolean has(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t pid,
                   const AudioObjectPropertyAddress *address) {
    Property value;
    return describe(ref, id, address, 0, NULL, &value) == noErr;
}

static OSStatus settable(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t pid,
                         const AudioObjectPropertyAddress *address, Boolean *result) {
    Property value;
    OSStatus status = describe(ref, id, address, 0, NULL, &value);
    if (!status) *result = value.writable;
    return status;
}

static OSStatus dataSize(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t pid,
                         const AudioObjectPropertyAddress *address, UInt32 size,
                         const void *qualifier, UInt32 *result) {
    Property value;
    OSStatus status = describe(ref, id, address, size, qualifier, &value);
    if (!status) *result = value.size;
    return status;
}

static OSStatus get(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t pid,
                    const AudioObjectPropertyAddress *address, UInt32 size, const void *qualifier,
                    UInt32 capacity, UInt32 *written, void *data) {
    Property value;
    *written = 0;
    OSStatus status = describe(ref, id, address, size, qualifier, &value);
    if (status) return status;
    if (value.size > capacity) return kAudioHardwareBadPropertySizeError;
    if (address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) {
        CFStringRef uid;
        if (!qualifier || size != sizeof(uid)) return kAudioHardwareBadPropertySizeError;
        memcpy(&uid, qualifier, sizeof(uid));
        if (uid && CFEqual(uid, DEVICE_UID)) value.data.words[0] = Device;
    }
    if (value.isString) CFRetain(value.data.string);
    if (value.size) memcpy(data, &value.data, value.size);
    *written = value.size;
    return noErr;
}

static OSStatus set(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t pid,
                    const AudioObjectPropertyAddress *address, UInt32 size, const void *qualifier,
                    UInt32 length, const void *data) {
    Property value;
    OSStatus status = describe(ref, id, address, size, qualifier, &value);
    if (status) return status;
    if (!value.writable) return kAudioHardwareIllegalOperationError;
    UInt32 enabled;
    if (length != sizeof(enabled)) return kAudioHardwareBadPropertySizeError;
    memcpy(&enabled, data, sizeof(enabled));
    if (atomic_exchange(&active[id - Input], enabled != 0) != (enabled != 0)) {
        atomic_fetch_add(&generation, 1);
        notify(id, kAudioStreamPropertyIsActive);
    }
    return noErr;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = query, .AddRef = retainDriver, .Release = releaseDriver,
    .Initialize = initialize, .CreateDevice = create, .DestroyDevice = destroy,
    .AddDeviceClient = addClient, .RemoveDeviceClient = removeClient,
    .PerformDeviceConfigurationChange = configure, .AbortDeviceConfigurationChange = configure,
    .HasProperty = has, .IsPropertySettable = settable, .GetPropertyDataSize = dataSize,
    .GetPropertyData = get, .SetPropertyData = set,
    .StartIO = start, .StopIO = stop, .GetZeroTimeStamp = zeroTime,
    .WillDoIOOperation = willDo, .BeginIOOperation = boundary,
    .DoIOOperation = transfer, .EndIOOperation = boundary
};

// Exercise the actual bundle through its CFPlugIn factory, without the HAL.
#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static AudioServerPlugInDriverRef ref;
static AudioObjectID device, input, output;
static UInt32 changes;
enum { Global = kAudioObjectPropertyScopeGlobal, In = kAudioObjectPropertyScopeInput,
       Out = kAudioObjectPropertyScopeOutput, Read = kAudioServerPlugInIOOperationReadInput,
       Write = kAudioServerPlugInIOOperationWriteMix, Frames = 256 };

static OSStatus changed(AudioServerPlugInHostRef host, AudioObjectID id,
                        UInt32 count, const AudioObjectPropertyAddress *addresses) {
    assert(count == 1 && (id == device || id == output));
    ++changes;
    return noErr;
}

static void property(AudioObjectID id, UInt32 scope, UInt32 selector, void *data, UInt32 length) {
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    UInt32 size;
    assert((*ref)->HasProperty(ref, id, 0, &address));
    assert(!(*ref)->GetPropertyDataSize(ref, id, 0, &address, 0, NULL, &size) && length == size);
    assert(!(*ref)->GetPropertyData(ref, id, 0, &address, 0, NULL, length, &size, data) && size == length);
}

static UInt32 number(AudioObjectID id, UInt32 scope, UInt32 selector) {
    UInt32 result;
    property(id, scope, selector, &result, sizeof(result));
    return result;
}

static void inspect(void) {
    device = number(kAudioObjectPlugInObject, Global, kAudioPlugInPropertyDeviceList);
    assert(device && number(device, Global, kAudioObjectPropertyClass) == kAudioDeviceClassID);
#if defined(__MAC_27_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_27_0
    assert(!number(device, Global, kAudioDevicePropertyWantsStreamFormatsRestored));
#else
    assert(!number(device, Global, 'resf'));
#endif
    CFStringRef uid, name;
    property(device, Global, kAudioDevicePropertyDeviceUID, &uid, sizeof(uid));
    property(device, Global, kAudioObjectPropertyName, &name, sizeof(name));
    assert(CFEqual(uid, CFSTR("org.quant-community.mac.virtual-mic")));
    assert(CFEqual(name, CFSTR("QUANT Microphone")));
    AudioObjectPropertyAddress translate = {kAudioPlugInPropertyTranslateUIDToDevice, Global, 0};
    UInt32 n, mapped;
    assert(!(*ref)->GetPropertyData(ref, kAudioObjectPlugInObject, 0, &translate, sizeof(uid),
                                    &uid, sizeof(mapped), &n, &mapped) && mapped == device);
    assert(!(*ref)->GetPropertyData(ref, kAudioObjectPlugInObject, 0, &translate, sizeof(name),
                                    &name, sizeof(mapped), &n, &mapped) && mapped == kAudioObjectUnknown);
    CFRelease(uid);
    CFRelease(name);
    input = number(device, In, kAudioDevicePropertyStreams);
    output = number(device, Out, kAudioDevicePropertyStreams);
    assert(input != output && !number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    for (int i = 0; i < 2; i++) {
        UInt32 scope = i ? In : Out;
        AudioObjectID stream = i ? input : output;
        assert(number(stream, Global, kAudioStreamPropertyDirection) == (UInt32)i);
        assert(!number(device, scope, kAudioDevicePropertyDeviceCanBeDefaultDevice));
        assert(!number(device, scope, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice));
        AudioStreamBasicDescription fmt;
        property(stream, Global, kAudioStreamPropertyPhysicalFormat, &fmt, sizeof(fmt));
        assert(fmt.mSampleRate == 48000 && fmt.mChannelsPerFrame == 2 && fmt.mBytesPerFrame == 8);
        assert(fmt.mFormatID == kAudioFormatLinearPCM && fmt.mFormatFlags == kAudioFormatFlagsNativeFloatPacked);
        Boolean enabled, inplace;
        assert(!(*ref)->WillDoIOOperation(ref, device, 0, i ? Read : Write, &enabled, &inplace));
        assert(enabled && inplace);
    }
    AudioObjectPropertyAddress rate = {kAudioDevicePropertyNominalSampleRate, Global, 0};
    assert((*ref)->GetPropertyData(ref, device, 0, &rate, 0, NULL, sizeof(n), &n, &mapped)
           == kAudioHardwareBadPropertySizeError);

    AudioObjectPropertyAddress owned = {kAudioObjectPropertyOwnedObjects, Global, 0};
    AudioClassID filter = kAudioStreamClassID;
    AudioObjectID streams[2] = {0};
    assert(!(*ref)->GetPropertyDataSize(ref, device, 0, &owned, sizeof(filter), &filter, &n));
    assert(n == sizeof(streams));
    assert(!(*ref)->GetPropertyData(ref, device, 0, &owned, sizeof(filter), &filter,
                                    sizeof(streams), &n, streams));
    assert(n == sizeof(streams) && streams[0] == input && streams[1] == output);
    assert(!(*ref)->GetPropertyDataSize(ref, kAudioObjectPlugInObject, 0, &owned,
                                      sizeof(filter), &filter, &n) && n == 0);
    assert((*ref)->GetPropertyDataSize(ref, device, 0, &owned, 1, &filter, &n)
           == kAudioHardwareBadPropertySizeError);
    AudioObjectPropertyAddress invalid = {kAudioStreamPropertyIsActive, In, 0};
    assert(!(*ref)->HasProperty(ref, input, 0, &invalid));
    invalid.mScope = Global;
    Boolean writable = true;
    assert(!(*ref)->IsPropertySettable(ref, input, 0, &invalid, &writable) && writable);
    UInt32 enabled = 1;
    assert((*ref)->SetPropertyData(ref, input, 0, &invalid, 0, NULL, 1, &enabled)
           == kAudioHardwareBadPropertySizeError);
}

static void io(UInt32 op, AudioTimeStamp time, float *buffer, UInt32 count) {
    AudioServerPlugInIOCycleInfo cycle = {.mNominalIOBufferFrameSize = count};
    if (op == Read) cycle.mInputTime = time;
    else cycle.mOutputTime = time;
    assert(!(*ref)->BeginIOOperation(ref, device, 0, op, count, &cycle));
    assert(!(*ref)->DoIOOperation(ref, device, op == Read ? input : output,
                                   0, op, count, &cycle, buffer, NULL));
    assert(!(*ref)->EndIOOperation(ref, device, 0, op, count, &cycle));
}

static AudioTimeStamp sample(double frame) {
    return (AudioTimeStamp){.mFlags = kAudioTimeStampSampleTimeValid, .mSampleTime = frame};
}

static void expect(AudioTimeStamp stamp, const float *expected) {
    float buffer[Frames * 2];
    memset(buffer, 0xff, sizeof(buffer));
    io(Read, stamp, buffer, Frames);
    if (memcmp(buffer, expected, sizeof(buffer))) {
        for (int i = 0; i < Frames * 2; ++i) {
            if (buffer[i] != expected[i]) {
                fprintf(stderr, "Loopback mismatch at sample time %.0f, channel sample %d: %g != %g\n",
                        stamp.mSampleTime, i, buffer[i], expected[i]);
                break;
            }
        }
    }
    assert(!memcmp(buffer, expected, sizeof(buffer)));
}

// Continually replace the same slots while checking the old timestamp.
// Only silence or the requested stereo pair is valid, never the newer pair.
static void *overwrite(void *unused) {
    float a[2 * Frames], b[2 * Frames];
    for (int i = 0; i < Frames; ++i) {
        a[2*i] = 0.25f; a[2*i+1] = -0.5f;
        b[2*i] = 0.75f; b[2*i+1] = -1;
    }
    for (int i = 0; i < 512; ++i) {
        io(Write, sample(0), a, Frames);
        io(Write, sample(16384), b, Frames);
    }
    return NULL;
}

static void concurrentIO(void) {
    pthread_t writer;
    assert(!pthread_create(&writer, NULL, overwrite, NULL));
    float result[2 * Frames];
    for (int i = 0; i < 1024; ++i) {
        io(Read, sample(0), result, Frames);
        for (int j = 0; j < Frames; ++j) {
            float l = result[2*j], r = result[2*j+1];
            assert((l == 0 && r == 0) || (l == 0.25f && r == -0.5f));
        }
    }
    assert(!pthread_join(writer, NULL));
}

static void exercise(void) {
    AudioServerPlugInClientInfo client = {.mClientID = 42};
    AudioServerPlugInClientInfo receiver = {.mClientID = 43};
    assert(!(*ref)->AddDeviceClient(ref, device, &client));
    assert(!(*ref)->AddDeviceClient(ref, device, &receiver));
    assert(!(*ref)->StartIO(ref, device, 42));
    assert(!(*ref)->StartIO(ref, device, 43));
    assert(number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    UInt64 host, seed, later, same;
    double initial, next;
    UInt32 period = number(device, Global, kAudioDevicePropertyZeroTimeStampPeriod);
    assert(period >= 10923);
    assert(!(*ref)->GetZeroTimeStamp(ref, device, 0, &initial, &host, &seed));
    assert(host <= mach_absolute_time() && fmod(initial, period) == 0);
    mach_timebase_info_data_t base;
    assert(!mach_timebase_info(&base));
    double ticks = 1e9 * base.denom / (48000.0 * base.numer);
    struct timespec pause = {0, 360000000};
    nanosleep(&pause, NULL);
    assert(!(*ref)->GetZeroTimeStamp(ref, device, 0, &next, &later, &same));
    assert(same == seed && next >= initial + period && later <= mach_absolute_time());
    assert(fabs((later - host) - (next - initial) * ticks) < 1.1);

    float tone[2 * Frames], zero[2 * Frames] = {0};
    for (int i = 0; i < Frames; ++i) {
        tone[2 * i] = (float)(i + 1) / Frames;
        tone[2 * i + 1] = -tone[2 * i];
    }
    double position = next + period - Frames / 2;
    AudioTimeStamp here = sample(position);
    AudioTimeStamp absolute = {.mFlags = kAudioTimeStampHostTimeValid,
                               .mHostTime = later + (UInt64)round((position - next) * ticks)};
    expect(here, zero);
    io(Write, absolute, tone, Frames);
    expect(here, tone);  // Same frame through the other timestamp representation.
    expect(absolute, tone);
    expect(sample(position + Frames), zero);
    expect(sample(NAN), zero);
    expect((AudioTimeStamp){0}, zero);
    io(Write, sample(position + period), tone, Frames);
    expect(here, zero);  // Overrun.
    io(Write, here, tone, Frames / 2);
    float partial[2 * Frames] = {0};
    memcpy(partial, tone, sizeof(tone) / 2);
    expect(here, partial);

    AudioObjectPropertyAddress active = {kAudioStreamPropertyIsActive, Global, 0};
    for (UInt32 value = 0; value < 2; ++value) {
        assert(!(*ref)->SetPropertyData(ref, output, 0, &active, 0, NULL, sizeof(value), &value));
        expect(here, zero);
    }
    io(Write, here, tone, Frames);
    assert(!(*ref)->StopIO(ref, device, 42));
    assert(number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    expect(here, zero);
    io(Write, here, tone, Frames);
    assert(!(*ref)->RemoveDeviceClient(ref, device, &client));
    expect(here, tone);  // This client had already stopped.
    io(Write, here, tone, Frames);
    assert(!(*ref)->StopIO(ref, device, 43));
    assert(!(*ref)->StartIO(ref, device, 43));
    assert(!(*ref)->GetZeroTimeStamp(ref, device, 0, &next, &later, &same) && same != seed);
    expect(here, zero);
    concurrentIO();
    assert(!(*ref)->StopIO(ref, device, 43));
    assert(!(*ref)->RemoveDeviceClient(ref, device, &receiver));
    assert(!number(device, Global, kAudioDevicePropertyDeviceIsRunning) && changes == 6);
}

static void lifecycleEdges(void) {
    AudioServerPlugInClientInfo a = {.mClientID = 90, .mBundleID = CFSTR("test.sender")};
    AudioServerPlugInClientInfo b = {.mClientID = 91};
    AudioServerPlugInClientInfo idle = {.mClientID = 92};
    AudioServerPlugInClientInfo unknown = {.mClientID = 12345};
    assert((*ref)->StartIO(ref, device, a.mClientID) == kAudioHardwareIllegalOperationError);
    assert(!(*ref)->AddDeviceClient(ref, device, &a));
    assert((*ref)->AddDeviceClient(ref, device, &a) == kAudioHardwareIllegalOperationError);
    assert(!(*ref)->AddDeviceClient(ref, device, &b));
    assert(!(*ref)->AddDeviceClient(ref, device, &idle));
    assert((*ref)->StopIO(ref, device, a.mClientID) == kAudioHardwareNotRunningError);
    assert(!(*ref)->StartIO(ref, device, a.mClientID));
    assert(!(*ref)->StartIO(ref, device, a.mClientID));
    assert(!(*ref)->StartIO(ref, device, b.mClientID));
    assert((*ref)->StopIO(ref, device, idle.mClientID) == kAudioHardwareNotRunningError);
    assert((*ref)->StopIO(ref, device, 12345) == kAudioHardwareIllegalOperationError);
    assert((*ref)->RemoveDeviceClient(ref, device, &unknown) == kAudioHardwareIllegalOperationError);

    float tone[2 * Frames], zero[2 * Frames] = {0};
    for (int i = 0; i < Frames; ++i) {
        tone[2 * i] = 0.5f;
        tone[2 * i + 1] = -0.25f;
    }
    io(Write, sample(-128), tone, Frames);  // Cross the zero frame.
    expect(sample(-128), tone);
    assert(!(*ref)->RemoveDeviceClient(ref, device, &idle));
    expect(sample(-128), tone);  // Removing an idle client does not discard the mix.
    assert(!(*ref)->RemoveDeviceClient(ref, device, &b));
    expect(sample(-128), zero);
    assert(number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    assert(!(*ref)->StopIO(ref, device, a.mClientID));
    assert(number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    assert(!(*ref)->RemoveDeviceClient(ref, device, &a));  // Drops the remaining start.
    assert(!number(device, Global, kAudioDevicePropertyDeviceIsRunning));
    assert((*ref)->StopIO(ref, device, a.mClientID) == kAudioHardwareIllegalOperationError);
    assert((*ref)->RemoveDeviceClient(ref, device, &a) == kAudioHardwareIllegalOperationError);
    assert(changes == 8);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    assert(plugin);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(factories && CFArrayGetCount(factories) == 1);
    CFUUIDRef factory = CFArrayGetValueAtIndex(factories, 0);
    AudioServerPlugInDriverRef object = CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    assert(object);
    void *result;
    assert(!(*object)->QueryInterface(object, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &result));
    ref = result;
    (*object)->Release(object);
    AudioServerPlugInHostInterface server = {.PropertiesChanged = changed};
    assert(!(*ref)->Initialize(ref, &server));
    inspect();
    exercise();
    lifecycleEdges();
    assert((*ref)->Release(ref) == 0);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    puts("PASS: CFPlugIn factory, properties, clock, stereo loopback, gaps, wraparound, client lifecycle and concurrent IO");
    return 0;
}

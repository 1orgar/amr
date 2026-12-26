//
//  AMRHiResBridge.c
//  AMRHiResBridge.driver
//
//  Minimal, Zero-DSP, Lock-Free User-Space CoreAudio HAL AudioServerPlugIn (44.1 – 384 kHz).
//  Provides a bit-transparent virtual stereo clock target for Music.app + CATapDescription
//  when the physical external USB/Thunderbolt DAC is held in Exclusive Hog Mode (DoP / HQ NOS).
//

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>

//==================================================================================================
//  Constants & Object IDs
//==================================================================================================

enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject, // 1
    kObjectID_Device        = 2,
    kObjectID_Stream_Output = 3
};

enum {
    kChangeAction_SetSampleRate = 1
};

#define kAMRDeviceUID           "com.amraudio.hires-bridge"
#define kAMRDeviceModelUID      "com.amraudio.hires-bridge.v1"
#define kAMRDeviceName          "AMR Hi-Res Virtual Transport"
#define kAMRManufacturerName    "AMR Audio"
#define kZeroTimeStampPeriod    16384U

static const Float64 kSupportedSampleRates[] = {
    44100.0,
    48000.0,
    88200.0,
    96000.0,
    176400.0,
    192000.0,
    352800.0,
    384000.0
};
static const UInt32 kNumSupportedSampleRates = (UInt32)(sizeof(kSupportedSampleRates) / sizeof(kSupportedSampleRates[0]));

//==================================================================================================
//  Driver State (Mutex for Control Plane + SeqLock for Wait-Free Realtime Clock)
//==================================================================================================

static pthread_mutex_t              gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static _Atomic UInt32               gPlugInRefCount = 0;
static AudioServerPlugInHostRef     gPlugInHost = NULL;

static Float64                      gNominalSampleRate = 48000.0;
static Float64                      gPendingSampleRate = 48000.0;
static UInt32                       gIOClientCount = 0;

// Lock-free seqlock snapshot read by CA_REALTIME_API GetZeroTimeStamp()
static _Atomic UInt32               gClockSeq = 0;
static UInt64                       gClockAnchorHostTime = 0;
static Float64                      gClockHostTicksPerFrame = 0.0;
static UInt64                       gClockSeed = 1;

static Float64 ComputeHostTicksPerFrame(Float64 sampleRate) {
    mach_timebase_info_data_t tb = { 0, 0 };
    mach_timebase_info(&tb);
    if (tb.numer == 0) {
        tb.numer = 1;
        tb.denom = 1;
    }
    Float64 rate = (sampleRate >= 44100.0) ? sampleRate : 48000.0;
    return (1000000000.0 / rate) * ((Float64)tb.denom / (Float64)tb.numer);
}

static void UpdateRealtimeClockLocked(Float64 sampleRate, Boolean resetAnchor, Boolean bumpSeed) {
    UInt32 seq = atomic_load_explicit(&gClockSeq, memory_order_relaxed);
    atomic_store_explicit(&gClockSeq, seq + 1U, memory_order_release); // odd = writing

    gClockHostTicksPerFrame = ComputeHostTicksPerFrame(sampleRate);
    if (resetAnchor || gClockAnchorHostTime == 0) {
        gClockAnchorHostTime = mach_absolute_time();
    }
    if (bumpSeed) {
        gClockSeed += 1ULL;
    }

    atomic_store_explicit(&gClockSeq, seq + 2U, memory_order_release); // even = consistent
}

static Boolean MatchSupportedSampleRate(Float64 candidate, Float64* outMatched) {
    for (UInt32 i = 0; i < kNumSupportedSampleRates; ++i) {
        if (fabs(candidate - kSupportedSampleRates[i]) <= 1.0) {
            if (outMatched != NULL) {
                *outMatched = kSupportedSampleRates[i];
            }
            return true;
        }
    }
    return false;
}

static void FillStreamFormat(AudioStreamBasicDescription* outFormat, Float64 sampleRate) {
    memset(outFormat, 0, sizeof(AudioStreamBasicDescription));
    outFormat->mSampleRate       = sampleRate;
    outFormat->mFormatID         = kAudioFormatLinearPCM;
    outFormat->mFormatFlags      = kAudioFormatFlagsNativeFloatPacked;
    outFormat->mBytesPerPacket   = 8;
    outFormat->mFramesPerPacket  = 1;
    outFormat->mBytesPerFrame    = 8;
    outFormat->mChannelsPerFrame = 2;
    outFormat->mBitsPerChannel   = 32;
}

//==================================================================================================
//  Forward Declarations & VTable
//==================================================================================================

static HRESULT AMR_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG   AMR_AddRef(void* inDriver);
static ULONG   AMR_Release(void* inDriver);
static OSStatus AMR_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus AMR_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus AMR_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus AMR_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus AMR_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus AMR_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus AMR_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  AMR_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus AMR_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus AMR_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus AMR_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus AMR_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus AMR_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus AMR_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus AMR_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus AMR_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus AMR_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus AMR_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus AMR_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    AMR_QueryInterface,
    AMR_AddRef,
    AMR_Release,
    AMR_Initialize,
    AMR_CreateDevice,
    AMR_DestroyDevice,
    AMR_AddDeviceClient,
    AMR_RemoveDeviceClient,
    AMR_PerformDeviceConfigurationChange,
    AMR_AbortDeviceConfigurationChange,
    AMR_HasProperty,
    AMR_IsPropertySettable,
    AMR_GetPropertyDataSize,
    AMR_GetPropertyData,
    AMR_SetPropertyData,
    AMR_StartIO,
    AMR_StopIO,
    AMR_GetZeroTimeStamp,
    AMR_WillDoIOOperation,
    AMR_BeginIOOperation,
    AMR_DoIOOperation,
    AMR_EndIOOperation
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;

//==================================================================================================
//  Factory & IUnknown
//==================================================================================================

__attribute__((visibility("default")))
void* AMRHiResBridgeFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL) {
        return NULL;
    }
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        AMR_AddRef(&gDriverInterfacePtr);
        return &gDriverInterfacePtr;
    }
    return NULL;
}

static HRESULT AMR_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != &gDriverInterfacePtr || outInterface == NULL) {
        return E_INVALIDARG;
    }
    CFUUIDRef reqUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (reqUUID == NULL) {
        *outInterface = NULL;
        return E_UNEXPECTED;
    }
    CFUUIDRef iunknownUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46);
    Boolean matched = CFEqual(reqUUID, iunknownUUID) || CFEqual(reqUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(reqUUID);

    if (matched) {
        AMR_AddRef(&gDriverInterfacePtr);
        *outInterface = &gDriverInterfacePtr;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG AMR_AddRef(void* inDriver) {
    if (inDriver != &gDriverInterfacePtr) {
        return 0;
    }
    return atomic_fetch_add_explicit(&gPlugInRefCount, 1U, memory_order_relaxed) + 1U;
}

static ULONG AMR_Release(void* inDriver) {
    if (inDriver != &gDriverInterfacePtr) {
        return 0;
    }
    UInt32 prev = atomic_load_explicit(&gPlugInRefCount, memory_order_relaxed);
    while (prev > 0) {
        if (atomic_compare_exchange_weak_explicit(&gPlugInRefCount, &prev, prev - 1U, memory_order_relaxed, memory_order_relaxed)) {
            return prev - 1U;
        }
    }
    return 0;
}

//==================================================================================================
//  Lifecycle & Configuration Change
//==================================================================================================

static OSStatus AMR_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != &gDriverInterfacePtr || inHost == NULL) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&gStateMutex);
    gPlugInHost = inHost;
    UpdateRealtimeClockLocked(gNominalSampleRate, true, false);
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus AMR_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus AMR_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus AMR_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus AMR_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus AMR_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    // Per AudioServerPlugIn.h, coreaudiod holds its device configuration lock during PerformDeviceConfigurationChange
    // and automatically diffs NominalSampleRate / VirtualFormat / PhysicalFormat upon return; never call
    // host->PropertiesChanged() from inside PerformDeviceConfigurationChange.
    pthread_mutex_lock(&gStateMutex);
    if (inChangeAction == kChangeAction_SetSampleRate && fabs(gNominalSampleRate - gPendingSampleRate) >= 0.5) {
        gNominalSampleRate = gPendingSampleRate;
        UpdateRealtimeClockLocked(gNominalSampleRate, true, true);
    }
    pthread_mutex_unlock(&gStateMutex);

    return kAudioHardwareNoError;
}

static OSStatus AMR_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&gStateMutex);
    gPendingSampleRate = gNominalSampleRate;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

//==================================================================================================
//  Properties: HasProperty
//==================================================================================================

static Boolean AMR_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != &gDriverInterfacePtr || inAddress == NULL) {
        return false;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyClockDeviceList:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyRelatedDevices:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertyStreams:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                    return true;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                    return (inAddress->mScope == kAudioObjectPropertyScopeOutput || inAddress->mScope == kAudioObjectPropertyScopeGlobal);
                default:
                    return false;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    return true;
                default:
                    return false;
            }

        default:
            return false;
    }
}

//==================================================================================================
//  Properties: IsPropertySettable
//==================================================================================================

static OSStatus AMR_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    if (inDriver != &gDriverInterfacePtr || inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!AMR_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    *outIsSettable = false;
    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Stream_Output &&
               (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
    }
    return kAudioHardwareNoError;
}

//==================================================================================================
//  Properties: GetPropertyDataSize
//==================================================================================================

static OSStatus AMR_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != &gDriverInterfacePtr || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!AMR_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyClockDeviceList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal || inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = (UInt32)offsetof(AudioChannelLayout, mChannelDescriptions);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioStreamRangedDescription);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

//==================================================================================================
//  Properties: GetPropertyData
//==================================================================================================

static OSStatus AMR_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDriver != &gDriverInterfacePtr || inAddress == NULL || outDataSize == NULL || (inDataSize > 0 && outData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!AMR_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kAMRManufacturerName);
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR("");
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;

                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    if (inQualifierData == NULL || inQualifierDataSize < sizeof(CFStringRef)) {
                        return kAudioHardwareBadPropertySizeError;
                    }
                    CFStringRef uidStr = *((const CFStringRef*)inQualifierData);
                    AudioObjectID found = kAudioObjectUnknown;
                    if (uidStr != NULL && CFStringCompare(uidStr, CFSTR(kAMRDeviceUID), 0) == kCFCompareEqualTo) {
                        found = kObjectID_Device;
                    }
                    *((AudioObjectID*)outData) = found;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }

                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyClockDeviceList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;

                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyName:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kAMRDeviceName);
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kAMRManufacturerName);
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyDeviceUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kAMRDeviceUID);
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyModelUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kAMRDeviceModelUID);
                    CFRetain(*((CFStringRef*)outData));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyTransportType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyRelatedDevices:
                    if (inDataSize < sizeof(AudioObjectID)) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwnedObjects:
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal || inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        if (inDataSize < sizeof(AudioObjectID)) {
                            *outDataSize = 0;
                            return kAudioHardwareNoError;
                        }
                        *((AudioObjectID*)outData) = kObjectID_Stream_Output;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyClockIsStable:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyDeviceIsRunning: {
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    UInt32 running = (gIOClientCount > 0) ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *((UInt32*)outData) = running;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                }

                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kZeroTimeStampPeriod;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyClockAlgorithm:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioDeviceClockAlgorithmSimpleIIR;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyNominalSampleRate: {
                    if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    Float64 rate = gNominalSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *((Float64*)outData) = rate;
                    *outDataSize = sizeof(Float64);
                    return kAudioHardwareNoError;
                }

                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    UInt32 count = inDataSize / (UInt32)sizeof(AudioValueRange);
                    if (count > kNumSupportedSampleRates) {
                        count = kNumSupportedSampleRates;
                    }
                    AudioValueRange* ranges = (AudioValueRange*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        ranges[i].mMinimum = kSupportedSampleRates[i];
                        ranges[i].mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * (UInt32)sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                }

                case kAudioDevicePropertyPreferredChannelsForStereo: {
                    if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    UInt32* ch = (UInt32*)outData;
                    ch[0] = 1;
                    ch[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32);
                    return kAudioHardwareNoError;
                }

                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 layoutSize = (UInt32)offsetof(AudioChannelLayout, mChannelDescriptions);
                    if (inDataSize < layoutSize) return kAudioHardwareBadPropertySizeError;
                    memset(outData, 0, layoutSize);
                    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                    *outDataSize = layoutSize;
                    return kAudioHardwareNoError;
                }

                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyControlList:
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 0;
                    return kAudioHardwareNoError;

                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyStartingChannel:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0; // 0 = output stream, 0 latency frames
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioStreamPropertyTerminalType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioStreamTerminalTypeDigitalAudioInterface;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;

                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat: {
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    Float64 rate = gNominalSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    FillStreamFormat((AudioStreamBasicDescription*)outData, rate);
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return kAudioHardwareNoError;
                }

                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    UInt32 count = inDataSize / (UInt32)sizeof(AudioStreamRangedDescription);
                    if (count > kNumSupportedSampleRates) {
                        count = kNumSupportedSampleRates;
                    }
                    AudioStreamRangedDescription* descs = (AudioStreamRangedDescription*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        FillStreamFormat(&descs[i].mFormat, kSupportedSampleRates[i]);
                        descs[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                        descs[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * (UInt32)sizeof(AudioStreamRangedDescription);
                    return kAudioHardwareNoError;
                }

                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

//==================================================================================================
//  Properties: SetPropertyData
//==================================================================================================

static OSStatus AMR_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != &gDriverInterfacePtr || inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!AMR_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    Float64 requestedRate = 0.0;
    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) {
            return kAudioHardwareBadPropertySizeError;
        }
        requestedRate = *((const Float64*)inData);
    } else if (inObjectID == kObjectID_Stream_Output &&
               (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) {
            return kAudioHardwareBadPropertySizeError;
        }
        const AudioStreamBasicDescription* asbd = (const AudioStreamBasicDescription*)inData;
        if (asbd->mFormatID != kAudioFormatLinearPCM || asbd->mChannelsPerFrame != 2) {
            return kAudioDeviceUnsupportedFormatError;
        }
        requestedRate = asbd->mSampleRate;
    } else {
        return kAudioHardwareUnsupportedOperationError;
    }

    Float64 matchedRate = 0.0;
    if (!MatchSupportedSampleRate(requestedRate, &matchedRate)) {
        return kAudioDeviceUnsupportedFormatError;
    }

    AudioServerPlugInHostRef host = NULL;
    Boolean needsChange = false;
    pthread_mutex_lock(&gStateMutex);
    host = gPlugInHost;
    if (fabs(gNominalSampleRate - matchedRate) >= 0.5) {
        gPendingSampleRate = matchedRate;
        needsChange = true;
    }
    pthread_mutex_unlock(&gStateMutex);

    if (needsChange && host != NULL) {
        host->RequestDeviceConfigurationChange(host, kObjectID_Device, kChangeAction_SetSampleRate, NULL);
    }
    return kAudioHardwareNoError;
}

//==================================================================================================
//  Real-Time IO & Precision Mach Clock
//==================================================================================================

static OSStatus AMR_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    AudioServerPlugInHostRef host = NULL;
    Boolean becameRunning = false;

    pthread_mutex_lock(&gStateMutex);
    host = gPlugInHost;
    if (gIOClientCount == 0) {
        UpdateRealtimeClockLocked(gNominalSampleRate, true, false);
        becameRunning = true;
    }
    gIOClientCount += 1U;
    pthread_mutex_unlock(&gStateMutex);

    if (becameRunning && host != NULL) {
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        host->PropertiesChanged(host, kObjectID_Device, 1, &addr);
    }
    return kAudioHardwareNoError;
}

static OSStatus AMR_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    AudioServerPlugInHostRef host = NULL;
    Boolean becameStopped = false;

    pthread_mutex_lock(&gStateMutex);
    host = gPlugInHost;
    if (gIOClientCount > 0) {
        gIOClientCount -= 1U;
        if (gIOClientCount == 0) {
            becameStopped = true;
        }
    }
    pthread_mutex_unlock(&gStateMutex);

    if (becameStopped && host != NULL) {
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        host->PropertiesChanged(host, kObjectID_Device, 1, &addr);
    }
    return kAudioHardwareNoError;
}

static OSStatus AMR_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    UInt64 anchor = 0;
    Float64 ticksPerFrame = 0.0;
    UInt64 seed = 1;
    UInt32 seq1 = 0;
    UInt32 seq2 = 0;

    do {
        seq1 = atomic_load_explicit(&gClockSeq, memory_order_acquire);
        if ((seq1 & 1U) != 0U) {
            continue;
        }
        anchor = gClockAnchorHostTime;
        ticksPerFrame = gClockHostTicksPerFrame;
        seed = gClockSeed;
        atomic_thread_fence(memory_order_acquire);
        seq2 = atomic_load_explicit(&gClockSeq, memory_order_relaxed);
    } while (seq1 != seq2);

    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = ticksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 elapsed = (now > anchor) ? (now - anchor) : 0ULL;
    UInt64 periods = (ticksPerPeriod > 1.0) ? (UInt64)((Float64)elapsed / ticksPerPeriod) : 0ULL;

    *outSampleTime = (Float64)(periods * (UInt64)kZeroTimeStampPeriod);
    *outHostTime = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = seed;
    return kAudioHardwareNoError;
}

static OSStatus AMR_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    *outWillDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix);
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus AMR_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus AMR_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inDriver; (void)inDeviceObjectID; (void)inStreamObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo; (void)ioMainBuffer; (void)ioSecondaryBuffer;
    return kAudioHardwareNoError;
}

static OSStatus AMR_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

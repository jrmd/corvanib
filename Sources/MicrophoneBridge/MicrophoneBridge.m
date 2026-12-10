#import "MicrophoneBridge.h"

@implementation CorvanibMicrophone
+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
           deviceID:(AudioDeviceID)deviceID
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error {
    return [self startEngine:engine
                  bufferSize:size
                    deviceID:deviceID
             voiceProcessing:NO
  maxVoiceProcessingChannels:0
       voiceProcessingActive:NULL
                         tap:tap
                       error:error];
}

+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
           deviceID:(AudioDeviceID)deviceID
    voiceProcessing:(BOOL)voiceProcessing
maxVoiceProcessingChannels:(AVAudioChannelCount)maxVPChannels
voiceProcessingActive:(nullable BOOL *)voiceProcessingActive
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error {
    if (voiceProcessingActive) *voiceProcessingActive = NO;
    AVAudioInputNode *input = nil;
    BOOL installed = NO;
    BOOL vpEnabled = NO;
    // On macOS 26 a route change or voice processing switch can raise an Objective-C exception during
    // setup or tap installation. Swift's do/catch cannot handle that exception.
    @try {
        input = engine.inputNode;
        // Must happen before the format is read, which is when the engine binds the input to a device.
        if (deviceID != kAudioObjectUnknown) {
            AudioUnit unit = input.audioUnit;
            OSStatus status = unit ? AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, sizeof(deviceID)) : -1;
            if (status != noErr) {
                if (error) *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:3 userInfo:@{
                    NSLocalizedDescriptionKey: @"The selected microphone could not be opened."
                }];
                return NO;
            }
        }
        AVAudioFormat *hardware = [input inputFormatForBus:0];
        if (hardware.sampleRate > 0 && hardware.channelCount > 0) {
            if (voiceProcessing && hardware.channelCount <= maxVPChannels) {
                NSError *vpError = nil;
                BOOL didEnable = NO;
                @try {
                    didEnable = [input setVoiceProcessingEnabled:YES error:&vpError];
                } @catch (NSException *vpException) {
                    didEnable = NO;
                }
                if (didEnable && input.isVoiceProcessingEnabled) {
                    input.voiceProcessingAGCEnabled = YES;
                    input.voiceProcessingBypassed = NO;
                    // Re-apply pinned device if switching to VPIO swapped the underlying AudioUnit.
                    BOOL deviceOK = YES;
                    if (deviceID != kAudioObjectUnknown) {
                        AudioUnit unit = input.audioUnit;
                        OSStatus status = unit ? AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, sizeof(deviceID)) : -1;
                        deviceOK = (status == noErr);
                    }
                    AVAudioFormat *vpFormat = [input inputFormatForBus:0];
                    if (deviceOK && vpFormat.sampleRate > 0 && vpFormat.channelCount > 0) {
                        vpEnabled = YES;
                    } else {
                        @try { [input setVoiceProcessingEnabled:NO error:nil]; } @catch (NSException *ignored) {}
                    }
                }
            }
            if (voiceProcessingActive) *voiceProcessingActive = vpEnabled;
            [input installTapOnBus:0 bufferSize:size format:nil block:tap];
            installed = YES;
            [engine prepare];
            if ([engine startAndReturnError:error]) return YES;
            if (vpEnabled) {
                // Signal Swift caller to retry cleanly on a fresh engine without voice processing.
                if (error) *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:4 userInfo:@{
                    NSLocalizedDescriptionKey: (*error).localizedDescription ?: @"Voice processing could not start on this input."
                }];
            }
        } else if (error) {
            *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"The microphone format is unavailable."
            }];
        }
    } @catch (NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:(vpEnabled ? 4 : 2) userInfo:@{
            NSLocalizedDescriptionKey: exception.reason ?: @"The microphone could not be opened."
        }];
    }
    if (installed) [input removeTapOnBus:0];
    if (vpEnabled && input) {
        @try { [input setVoiceProcessingEnabled:NO error:nil]; } @catch (NSException *ignored) {}
    }
    if (voiceProcessingActive) *voiceProcessingActive = NO;
    return NO;
}
@end

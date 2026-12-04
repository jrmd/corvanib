#import "MicrophoneBridge.h"

@implementation CorvanibMicrophone
+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
           deviceID:(AudioDeviceID)deviceID
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error {
    AVAudioInputNode *input = nil;
    BOOL installed = NO;
    // On macOS 26 a route change can raise an Objective-C exception during
    // tap installation. Swift's do/catch cannot handle that exception.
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
            [input installTapOnBus:0 bufferSize:size format:nil block:tap];
            installed = YES;
            [engine prepare];
            if ([engine startAndReturnError:error]) return YES;
        } else if (error) {
            *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"The microphone format is unavailable."
            }];
        }
    } @catch (NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"CorvanibMicrophone" code:2 userInfo:@{
            NSLocalizedDescriptionKey: exception.reason ?: @"The microphone could not be opened."
        }];
    }
    if (installed) [input removeTapOnBus:0];
    return NO;
}
@end

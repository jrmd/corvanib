#import "MicrophoneBridge.h"

@implementation MurmurMicrophone
+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error {
    AVAudioInputNode *input = nil;
    BOOL installed = NO;
    // On macOS 26 a route change can raise an Objective-C exception during
    // tap installation. Swift's do/catch cannot handle that exception.
    @try {
        input = engine.inputNode;
        AVAudioFormat *hardware = [input inputFormatForBus:0];
        if (hardware.sampleRate > 0 && hardware.channelCount > 0) {
            [input installTapOnBus:0 bufferSize:size format:nil block:tap];
            installed = YES;
            [engine prepare];
            if ([engine startAndReturnError:error]) return YES;
        } else if (error) {
            *error = [NSError errorWithDomain:@"MurmurMicrophone" code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"The microphone format is unavailable."
            }];
        }
    } @catch (NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"MurmurMicrophone" code:2 userInfo:@{
            NSLocalizedDescriptionKey: exception.reason ?: @"The microphone could not be opened."
        }];
    }
    if (installed) [input removeTapOnBus:0];
    return NO;
}
@end

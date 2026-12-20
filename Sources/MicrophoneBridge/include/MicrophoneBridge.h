#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>

NS_ASSUME_NONNULL_BEGIN
@interface CorvanibMicrophone : NSObject
+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
           deviceID:(AudioDeviceID)deviceID
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error NS_SWIFT_NAME(start(_:bufferSize:deviceID:tap:));

+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
           deviceID:(AudioDeviceID)deviceID
    voiceProcessing:(BOOL)voiceProcessing
maxVoiceProcessingChannels:(AVAudioChannelCount)maxVPChannels
voiceProcessingActive:(nullable BOOL *)voiceProcessingActive
voiceProcessingFallbackCode:(nullable NSInteger *)voiceProcessingFallbackCode
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error NS_SWIFT_NAME(start(_:bufferSize:deviceID:voiceProcessing:maxVoiceProcessingChannels:voiceProcessingActive:voiceProcessingFallbackCode:tap:));
@end
NS_ASSUME_NONNULL_END

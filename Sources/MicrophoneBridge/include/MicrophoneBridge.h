#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface MurmurMicrophone : NSObject
+ (BOOL)startEngine:(AVAudioEngine *)engine
         bufferSize:(AVAudioFrameCount)size
                tap:(AVAudioNodeTapBlock)tap
              error:(NSError **)error NS_SWIFT_NAME(start(_:bufferSize:tap:));
@end
NS_ASSUME_NONNULL_END

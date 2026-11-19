import AVFoundation
import MicrophoneBridge

public enum MicrophoneInput {
    public static func start(_ engine: AVAudioEngine, bufferSize: AVAudioFrameCount, tap: @escaping AVAudioNodeTapBlock) throws {
        do {
            try MurmurMicrophone.start(engine, bufferSize: bufferSize, tap: tap)
        } catch let error as NSError where error.domain == "MurmurMicrophone" && error.code == 1 {
            throw DictationError(.noMicrophone, error.localizedDescription)
        }
    }
}

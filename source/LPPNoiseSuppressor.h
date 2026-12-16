//
//  LPPNoiseSuppressor.h
//  LivePusherPro
//
//  RNNoise 实时降噪封装。
//  由 HaishinKit-lpp 的 IOStream.audioSampleBufferProcessor 钩子驱动，
//  处理发生在采集线程、进入编码器之前。
//

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

@interface LPPNoiseSuppressor : NSObject

/// 全局单例。RNNoise 的模型状态是有记忆的，必须全程复用同一个实例。
+ (instancetype)shared;

/// 总开关，默认 YES。
/// 关掉后 processSampleBuffer: 立即返回 NO，采集链路不受任何影响。
@property (nonatomic, assign, getter=isEnabled) BOOL enabled;

/// 原地处理一帧采集音频。
///
/// 只处理 48kHz / 32bit float 的 PCM；其它格式原样放过并返回 NO，
/// 保证任何机型上都不会因为格式不符而把声音弄没。
///
/// 返回 YES 表示这一帧确实被处理过。
- (BOOL)processSampleBuffer:(CMSampleBufferRef)sampleBuffer;

@end

NS_ASSUME_NONNULL_END
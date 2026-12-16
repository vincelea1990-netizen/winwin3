//
//  LPPNoiseSuppressor.m
//  LivePusherPro
//
//  RNNoise（xiph.org，MIT）的落地封装。
//  模型是内置的，不读外部文件，首次处理时才创建状态，避免启动即占内存。
//

#import "LPPNoiseSuppressor.h"
#import <AVFoundation/AVFoundation.h>
#import "rnnoise.h"

/// RNNoise 的帧长固定 480 样本（48kHz 下 10ms），改不了。
static const int kLPPFrame = 480;
/// RNNoise 的输入输出是 int16 尺度（-32768..32767），不是 -1..1。
static const float kLPPInt16Scale = 32768.0f;

@interface LPPNoiseSuppressor () {
    DenoiseState *_state;     // 惰性创建，全生命周期复用
    float _mono[kLPPFrame];   // 混音后的单声道输入
    float _out[kLPPFrame];    // RNNoise 输出
}
@end

@implementation LPPNoiseSuppressor

+ (instancetype)shared {
    static LPPNoiseSuppressor *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LPPNoiseSuppressor alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // 默认开。用户关过就记住，重启 App 保持上次的选择。
        NSNumber *saved = [[NSUserDefaults standardUserDefaults] objectForKey:@"LPPNoiseSuppressionEnabled"];
        _enabled = (saved == nil) ? YES : [saved boolValue];
    }
    return self;
}

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    [[NSUserDefaults standardUserDefaults] setObject:@(enabled) forKey:@"LPPNoiseSuppressionEnabled"];
    NSLog(@"[LivePusherPro] AI 降噪 %@", enabled ? @"已开启" : @"已关闭");
}

- (void)dealloc {
    if (_state != NULL) {
        rnnoise_destroy(_state);
        _state = NULL;
    }
}

#pragma mark - Public

- (BOOL)processSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!self.enabled || sampleBuffer == NULL) {
        return NO;
    }
    if (!CMSampleBufferDataIsReady(sampleBuffer)) {
        return NO;
    }

    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (format == NULL) {
        return NO;
    }
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (asbd == NULL) {
        return NO;
    }

    // 只吃 48kHz / float32。iPhone 麦克风基本都是这个格式，
    // 万一不是（外接声卡之类），直接放过，绝不阻断采集。
    if (asbd->mSampleRate != 48000.0) return NO;
    if ((asbd->mFormatFlags & kAudioFormatFlagIsFloat) == 0) return NO;
    if (asbd->mBitsPerChannel != 32) return NO;

    UInt32 channels = asbd->mChannelsPerFrame;
    if (channels == 0 || channels > 8) return NO;
    BOOL planar = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;

    // AudioBufferList 是变长的，按声道数分配够用的空间
    size_t ablSize = sizeof(AudioBufferList)
                   + (channels > 1 ? (channels - 1) * sizeof(AudioBuffer) : 0);
    AudioBufferList *abl = (AudioBufferList *)malloc(ablSize);
    if (abl == NULL) return NO;

    CMBlockBufferRef blockBuffer = NULL;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        NULL,
        abl,
        ablSize,
        NULL,
        NULL,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        &blockBuffer);

    if (status != noErr) {
        free(abl);
        return NO;
    }

    // 取所有 buffer 里最小的帧数，避免越界
    UInt32 frames = UINT32_MAX;
    for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
        UInt32 bytes = (UInt32)abl->mBuffers[i].mDataByteSize;
        UInt32 f = planar ? bytes / sizeof(float)
                          : bytes / (sizeof(float) * channels);
        if (f < frames) frames = f;
    }
    if (frames == UINT32_MAX) frames = 0;

    int blocks = (int)(frames / kLPPFrame);
    if (blocks <= 0) {
        // 不足一个 RNNoise 帧，原样放过（尾部不足 10ms 的样本不处理，
        // 听感上无差别，换来的是零延迟和长度严格对齐）
        if (blockBuffer) CFRelease(blockBuffer);
        free(abl);
        return NO;
    }

    if (_state == NULL) {
        _state = rnnoise_create(NULL);
    }
    if (_state == NULL) {
        if (blockBuffer) CFRelease(blockBuffer);
        free(abl);
        return NO;
    }

    for (int b = 0; b < blocks; b++) {
        UInt32 base = (UInt32)b * kLPPFrame;
        [self mixDown:abl planar:planar channels:channels base:base];
        rnnoise_process_frame(_state, _out, _mono);
        [self writeBack:abl planar:planar channels:channels base:base];
    }

    if (blockBuffer) CFRelease(blockBuffer);
    free(abl);
    return YES;
}

#pragma mark - 内部

/// 把第 base 帧起的 480 个样本混成单声道，放大到 int16 尺度喂给 RNNoise。
- (void)mixDown:(AudioBufferList *)abl
         planar:(BOOL)planar
       channels:(UInt32)channels
           base:(UInt32)base {
    if (planar) {
        UInt32 bufferCount = abl->mNumberBuffers;
        for (int i = 0; i < kLPPFrame; i++) {
            float sum = 0.0f;
            for (UInt32 buf = 0; buf < bufferCount; buf++) {
                const float *p = (const float *)abl->mBuffers[buf].mData;
                sum += p[base + i];
            }
            if (bufferCount > 1) sum /= (float)bufferCount;
            _mono[i] = sum * kLPPInt16Scale;
        }
    } else {
        const float *p = (const float *)abl->mBuffers[0].mData;
        for (int i = 0; i < kLPPFrame; i++) {
            float sum = 0.0f;
            UInt32 idx = (base + (UInt32)i) * channels;
            for (UInt32 c = 0; c < channels; c++) {
                sum += p[idx + c];
            }
            if (channels > 1) sum /= (float)channels;
            _mono[i] = sum * kLPPInt16Scale;
        }
    }
}

/// 把降噪结果写回所有声道（人声本来就是中间声像，复制到各声道语义正确）。
- (void)writeBack:(AudioBufferList *)abl
           planar:(BOOL)planar
         channels:(UInt32)channels
             base:(UInt32)base {
    if (planar) {
        UInt32 bufferCount = abl->mNumberBuffers;
        for (int i = 0; i < kLPPFrame; i++) {
            float v = _out[i] / kLPPInt16Scale;
            if (v > 1.0f) v = 1.0f;
            else if (v < -1.0f) v = -1.0f;
            for (UInt32 buf = 0; buf < bufferCount; buf++) {
                float *p = (float *)abl->mBuffers[buf].mData;
                p[base + i] = v;
            }
        }
    } else {
        float *p = (float *)abl->mBuffers[0].mData;
        for (int i = 0; i < kLPPFrame; i++) {
            float v = _out[i] / kLPPInt16Scale;
            if (v > 1.0f) v = 1.0f;
            else if (v < -1.0f) v = -1.0f;
            UInt32 idx = (base + (UInt32)i) * channels;
            for (UInt32 c = 0; c < channels; c++) {
                p[idx + c] = v;
            }
        }
    }
}

@end
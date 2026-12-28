// Puts the parts of each video frame together, mixes the audio, and writes the mp4 file.
#import "bs_record_objc.h"
#include <pthread.h>

static pthread_mutex_t g_error_lock = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_error = @"";

int bs_record_fail(NSString *message) {
    pthread_mutex_lock(&g_error_lock);
    g_error = [message copy];
    pthread_mutex_unlock(&g_error_lock);
    return -1;
}

NSString *bs_record_string(const uint8_t *p, size_t n) {
    return n ? [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"" : @"";
}

int64_t bs_record_last_error(uint8_t *buf, size_t cap) {
    pthread_mutex_lock(&g_error_lock);
    NSData *d = [g_error dataUsingEncoding:NSUTF8StringEncoding];
    pthread_mutex_unlock(&g_error_lock);
    size_t n = MIN(d.length, cap);
    memcpy(buf, d.bytes, n);
    return (int64_t)n;
}

typedef struct { CGPoint at; int button; double time; } Click; // time is video seconds

enum { RATE = 48000, CLICKS = 32, CHUNK = 1024 };
static const double AUDIO_WAIT = 0.4; // seconds that late audio has to arrive

@implementation BSRecordEngine {
    BSRecordOpts _opts;
    NSString *_path;
    BOOL _live;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_video, *_sound;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    CVPixelBufferRef _base;
    CGImageRef _cam;
    CGRect _content, _screen;
    CGPoint _cursor;
    BOOL _hasCursor;
    Click _clicks[CLICKS];
    int _clickAt;
    NSString *_keys;
    double _keysTime;
    double _start;
    NSMutableData *_pauses; // double pairs
    int64_t _last;
    BSMix _mix;
    AVAudioConverter *_convert[2];
    int64_t _next[2];
    CMAudioFormatDescriptionRef _soundFormat;
}
@synthesize opts = _opts;

- (instancetype)initWithOpts:(BSRecordOpts)o path:(NSString *)path width:(int)w height:(int)h live:(BOOL)live {
    if (!(self = [super init])) return nil;
    _opts = o; _path = [path copy]; _width = w; _height = h; _live = live;
    _queue = dispatch_queue_create("capillary.record", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    _pauses = [NSMutableData data];
    _last = -1;
    _next[0] = _next[1] = -1;
    for (int i = 0; i < CLICKS; i++) _clicks[i].time = -1e9;
    _keysTime = -1e9;
    return self;
}

- (void)dealloc {
    if (_base) CVPixelBufferRelease(_base);
    CGImageRelease(_cam);
    if (_soundFormat) CFRelease(_soundFormat);
    bs_record_mix_free(&_mix);
}

- (NSString *)open {
    if ([NSFileManager.defaultManager fileExistsAtPath:_path]) return @"A file with this name exists already";
    NSError *e = nil;
    _writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:_path] fileType:AVFileTypeMPEG4 error:&e];
    if (!_writer) return e.localizedDescription ?: @"Cannot make the video file";
    int fps = (int)_opts.fps;
    NSMutableDictionary *codec = [@{
        AVVideoAverageBitRateKey: @(bs_record_bitrate(_width, _height, fps, (int)_opts.hevc, (int)_opts.quality)),
        AVVideoExpectedSourceFrameRateKey: @(fps),
        AVVideoMaxKeyFrameIntervalDurationKey: @2,
        AVVideoAllowFrameReorderingKey: @NO,
    } mutableCopy];
    if (!_opts.hevc) codec[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
    NSDictionary *look = @{
        AVVideoCodecKey: _opts.hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
        AVVideoWidthKey: @(_width), AVVideoHeightKey: @(_height),
        AVVideoCompressionPropertiesKey: codec,
        AVVideoColorPropertiesKey: @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                     AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                                     AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2},
    };
    if (![_writer canApplyOutputSettings:look forMediaType:AVMediaTypeVideo]) return @"This Mac cannot encode this video size";
    _video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:look];
    _video.expectsMediaDataInRealTime = YES;
    _video.mediaTimeScale = fps * 100;
    _adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_video
        sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                      (id)kCVPixelBufferWidthKey: @(_width), (id)kCVPixelBufferHeightKey: @(_height),
                                      (id)kCVPixelBufferIOSurfacePropertiesKey: @{}}];
    [_writer addInput:_video];
    if (_opts.system_audio || _opts.microphone) {
        _sound = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000}];
        _sound.expectsMediaDataInRealTime = YES;
        [_writer addInput:_sound];
        AudioStreamBasicDescription d = {RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
        CMAudioFormatDescriptionCreate(NULL, &d, 0, NULL, 0, NULL, NULL, &_soundFormat);
    }
    if (![_writer startWriting]) return _writer.error.localizedDescription ?: @"Cannot start the video file";
    [_writer startSessionAtSourceTime:kCMTimeZero];
    return nil;
}

- (void)startAt:(double)t { _start = t; _started = YES; }

- (double)videoTime:(double)t {
    return bs_record_video_time(t, _start, _pauses.bytes, _pauses.length / sizeof(double));
}

- (void)pause:(BOOL)on at:(double)t {
    if (on == _paused || !_started) return;
    _paused = on;
    if (on) {
        double pair[2] = {t, INFINITY};
        [_pauses appendBytes:pair length:sizeof pair];
    } else {
        ((double *)_pauses.mutableBytes)[_pauses.length / sizeof(double) - 1] = t;
    }
}

- (void)setBase:(CVPixelBufferRef)b content:(CGRect)content screen:(CGRect)screen {
    CVPixelBufferRetain(b);
    if (_base) CVPixelBufferRelease(_base);
    _base = b; _content = content; _screen = screen;
}
- (void)setCam:(CGImageRef)image { CGImageRetain(image); CGImageRelease(_cam); _cam = image; }
- (void)setCursor:(CGPoint)p { _cursor = p; _hasCursor = YES; }

- (void)click:(int)button at:(CGPoint)p time:(double)t {
    if (!_started || bs_record_in_pause(t, _pauses.bytes, _pauses.length / sizeof(double))) return;
    _clicks[_clickAt] = (Click){p, button, [self videoTime:t]};
    _clickAt = (_clickAt + 1) % CLICKS;
}
- (void)keys:(NSString *)text time:(double)t {
    if (!_started || _paused) return;
    _keys = [text copy]; _keysTime = [self videoTime:t];
}

- (double)scale { return _screen.size.width > 0 ? _content.size.width / _screen.size.width : 1; }

// Screen points to video pixels. NO when the point is not in the recorded part.
- (BOOL)map:(CGPoint)p to:(CGPoint *)out {
    if (!CGRectContainsPoint(_screen, p)) return NO;
    double k = [self scale];
    *out = CGPointMake(_content.origin.x + (p.x - _screen.origin.x) * k, _content.origin.y + (p.y - _screen.origin.y) * k);
    return YES;
}

- (void)compose:(CVPixelBufferRef)to time:(double)vt {
    CVPixelBufferLockBaseAddress(to, 0);
    CGContextRef c = bs_record_context(to);
    if (_base && (int)CVPixelBufferGetWidth(_base) == _width && (int)CVPixelBufferGetHeight(_base) == _height) {
        CVPixelBufferLockBaseAddress(_base, kCVPixelBufferLock_ReadOnly);
        const uint8_t *from = CVPixelBufferGetBaseAddress(_base);
        uint8_t *dst = CVPixelBufferGetBaseAddress(to);
        size_t a = CVPixelBufferGetBytesPerRow(_base), b = CVPixelBufferGetBytesPerRow(to);
        if (a == b) memcpy(dst, from, a * (size_t)_height);
        else for (int y = 0; y < _height; y++) memcpy(dst + (size_t)y * b, from + (size_t)y * a, (size_t)_width * 4);
        CVPixelBufferUnlockBaseAddress(_base, kCVPixelBufferLock_ReadOnly);
    } else {
        CGContextSetRGBFillColor(c, 0, 0, 0, 1);
        CGContextFillRect(c, CGRectMake(0, 0, _width, _height));
        CGImageRef i = _base ? bs_record_image(_base) : NULL;
        if (i) bs_record_draw_image(c, i, CGRectMake(0, 0, _width, _height));
        CGImageRelease(i);
    }
    double scale = [self scale];
    CGPoint at;
    if (_opts.halo && _hasCursor && [self map:_cursor to:&at]) bs_record_draw_halo(c, at, &_opts, scale);
    if (_opts.clicks) for (int i = 0; i < CLICKS; i++) {
        double age = (vt - _clicks[i].time) * 1000;
        if (age >= 0 && age < _opts.ripple_ms && [self map:_clicks[i].at to:&at]) bs_record_draw_ripple(c, at, _clicks[i].button, age, &_opts, scale);
    }
    if (_opts.cam_on && _cam) {
        double r[4];
        bs_record_cam_rect(_width, _height, scale, &_opts, r, 4);
        bs_record_draw_cam(c, CGRectMake(r[0], r[1], r[2], r[3]), _cam, &_opts, scale);
    }
    double keyAge = vt - _keysTime;
    if (_opts.keys && _keys && keyAge >= 0 && keyAge < 1.5) bs_record_draw_keys(c, _keys, _width, _height, fmin(1, (1.5 - keyAge) / 0.3), scale);
    CGContextRelease(c);
    CVPixelBufferUnlockBaseAddress(to, 0);
}

- (BOOL)waitFor:(AVAssetWriterInput *)in {
    for (int i = 0; i < 5000 && !in.readyForMoreMediaData && _writer.status == AVAssetWriterStatusWriting; i++) usleep(1000);
    return in.readyForMoreMediaData;
}

- (NSString *)writerError { return _writer.error.localizedDescription ?: @"The video file cannot be written"; }

- (NSString *)tick:(double)t {
    if (!_started || _paused) return nil;
    double vt = [self videoTime:t];
    int64_t n = (int64_t)floor(vt * _opts.fps + 1e-6);
    if (n <= _last) return nil;
    if (_writer.status != AVAssetWriterStatusWriting) return [self writerError];
    [self flushAudio:(int64_t)((vt - AUDIO_WAIT) * RATE) wait:!_live];
    if (_live ? !_video.readyForMoreMediaData : ![self waitFor:_video]) { _dropped++; return _live ? nil : @"The encoder does not take frames"; }
    CVPixelBufferRef to = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, _adaptor.pixelBufferPool, &to) != kCVReturnSuccess) { _dropped++; return nil; }
    [self compose:to time:vt];
    BOOL ok = [_adaptor appendPixelBuffer:to withPresentationTime:CMTimeMake(n * 100, (int32_t)_opts.fps * 100)];
    CVPixelBufferRelease(to);
    if (!ok) return [self writerError];
    _last = n; _frames++;
    return nil;
}

// ---- audio ----

- (void)audio:(CMSampleBufferRef)s source:(int)source {
    if (!_sound || !_started) return;
    double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
    CMItemCount count = CMSampleBufferGetNumSamples(s);
    CMFormatDescriptionRef d = CMSampleBufferGetFormatDescription(s);
    if (!d || count <= 0) return;
    AVAudioFormat *from = [[AVAudioFormat alloc] initWithCMAudioFormatDescription:d];
    double length = count / from.sampleRate;
    if (t + length <= _start || bs_record_in_pause(t, _pauses.bytes, _pauses.length / sizeof(double))) { _next[source] = -1; return; }
    AVAudioPCMBuffer *in = [[AVAudioPCMBuffer alloc] initWithPCMFormat:from frameCapacity:(AVAudioFrameCount)count];
    in.frameLength = (AVAudioFrameCount)count;
    if (CMSampleBufferCopyPCMDataIntoAudioBufferList(s, 0, (int32_t)count, in.mutableAudioBufferList) != noErr) return;
    AVAudioFormat *want = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:RATE channels:2 interleaved:YES];
    AVAudioConverter *k = _convert[source];
    if (!k || ![k.inputFormat isEqual:from]) {
        k = _convert[source] = [[AVAudioConverter alloc] initFromFormat:from toFormat:want];
        if (from.channelCount == 1) k.channelMap = @[@0, @0]; // mono goes to the two sides
        k.primeMethod = AVAudioConverterPrimeMethod_None;
        _next[source] = -1;
    }
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:want frameCapacity:(AVAudioFrameCount)(length * RATE) + 256];
    __block BOOL given = NO;
    NSError *e = nil;
    [k convertToBuffer:out error:&e withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
        (void)n;
        *status = given ? AVAudioConverterInputStatus_NoDataNow : AVAudioConverterInputStatus_HaveData;
        if (given) return nil;
        given = YES;
        return in;
    }];
    const float *pcm = out.floatChannelData ? out.floatChannelData[0] : NULL;
    int64_t frames = out.frameLength;
    if (!pcm || frames <= 0) return;
    int64_t at = (int64_t)llround((t < _start ? t - _start : [self videoTime:t]) * RATE);
    if (at < 0) { int64_t skip = MIN(-at, frames); pcm += skip * 2; frames -= skip; at += skip; }
    // Small time jitter must not make clicks, so a chunk follows the last one when it is near.
    if (_next[source] >= 0 && llabs(at - _next[source]) < RATE / 50) at = _next[source];
    if (frames > 0) bs_record_mix_add(&_mix, at, pcm, frames);
    _next[source] = at + frames;
}

- (BOOL)flushAudio:(int64_t)until wait:(BOOL)wait {
    if (!_sound) return YES;
    while (_mix.base < until) {
        if (wait ? ![self waitFor:_sound] : !_sound.readyForMoreMediaData) return NO;
        float pcm[CHUNK * 2];
        int64_t at = _mix.base, n = bs_record_mix_take(&_mix, until, pcm, CHUNK);
        size_t bytes = (size_t)n * 2 * sizeof(float);
        CMBlockBufferRef block = NULL;
        CMSampleBufferRef s = NULL;
        CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block);
        CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes);
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, _soundFormat, n, CMTimeMake(at, RATE), NULL, &s);
        BOOL ok = s && [_sound appendSampleBuffer:s];
        if (s) CFRelease(s);
        if (block) CFRelease(block);
        if (!ok) return NO;
    }
    return YES;
}

- (void)finishAt:(double)t done:(void (^)(NSString *, double))done {
    double vt = _started ? [self videoTime:t] : 0;
    if (_frames == 0 || _writer.status != AVAssetWriterStatusWriting) {
        NSString *why = _writer.status == AVAssetWriterStatusFailed ? [self writerError] : @"The recording has no frames";
        [_writer cancelWriting];
        [NSFileManager.defaultManager removeItemAtPath:_path error:nil];
        done(why, 0);
        return;
    }
    vt = fmax(vt, (double)(_last + 1) / _opts.fps); // the last frame has its full time
    [self flushAudio:(int64_t)(vt * RATE) wait:YES];
    [_video markAsFinished];
    [_sound markAsFinished];
    [_writer endSessionAtSourceTime:CMTimeMakeWithSeconds(vt, 48000)];
    AVAssetWriter *w = _writer;
    [w finishWritingWithCompletionHandler:^{
        done(w.status == AVAssetWriterStatusCompleted ? nil : w.error.localizedDescription ?: @"The video file is not complete", vt * 1000);
    }];
}
@end

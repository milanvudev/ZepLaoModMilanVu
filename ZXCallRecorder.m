// Ghi âm cuộc gọi Zalo: tap PCM từ AudioUnit render callback (WebRTC audio path),
// ghi stereo WAV (trái = giọng đối phương / loa, phải = mic) vào Documents/ZaloRecordCall/.
#import "ZXCallRecorder.h"
#import "ZXConfig.h"
#import "ZXLog.h"
#import <AudioToolbox/AudioUnit.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach-o/getsect.h>
#import <mach-o/reloc.h>
#import <string.h>
#import <math.h>
#import <pthread.h>

// ---------------------------------------------------------------- fishhook (minimal, all images)

struct ZXRebinding { const char *name; void *replacement; void **replaced; };

// file scope: block add_image capture con trỏ này sau khi install() return
static struct ZXRebinding gRebindings[1];
static int gRebindingCount;

static void ZXRebindSection(struct ZXRebinding rebindings[], int count,
                            uint32_t size, uint32_t reserved1,
                            uintptr_t addr, intptr_t slide, struct nlist_64 *symtab,
                            char *strtab, uint32_t *indirectsym)
{
    uint32_t *indirect = indirectsym + reserved1;
    void **data = (void **)(addr + slide);
    for (uint32_t i = 0; i < size / sizeof(void *); i++) {
        uint32_t idx = indirect[i];
        if (idx == INDIRECT_SYMBOL_ABS || idx == INDIRECT_SYMBOL_LOCAL) continue;
        // n_strx là member đầu của nlist_64 (offset 0) trong mọi layout
        uint32_t strx;
        memcpy(&strx, (const char *)symtab + (size_t)idx * sizeof(struct nlist_64), sizeof(strx));
        char *symName = strtab + strx;
        for (int j = 0; j < count; j++) {
            if (symName[0] && strcmp(symName, rebindings[j].name) == 0) {
                if (data[i] != rebindings[j].replacement) {
                    if (rebindings[j].replaced && *rebindings[j].replaced == NULL)
                        *rebindings[j].replaced = data[i];
                    data[i] = rebindings[j].replacement;
                }
                break;
            }
        }
    }
}

static void ZXRebindImage(const struct mach_header *header, intptr_t slide,
                          struct ZXRebinding rebindings[], int count)
{
    if (header->magic != MH_MAGIC_64) return;
    // arm64: symtab dùng nlist_64
    struct load_command *cmd = (struct load_command *)((uintptr_t)header + sizeof(struct mach_header_64));
    struct segment_command_64 *linkedit = NULL;
    struct symtab_command *symtabCmd = NULL;
    struct dysymtab_command *dysymtabCmd = NULL;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0) linkedit = seg;
        } else if (cmd->cmd == LC_SYMTAB) {
            symtabCmd = (struct symtab_command *)cmd;
        } else if (cmd->cmd == LC_DYSYMTAB) {
            dysymtabCmd = (struct dysymtab_command *)cmd;
        }
        cmd = (struct load_command *)((uintptr_t)cmd + cmd->cmdsize);
    }
    if (!linkedit || !symtabCmd || !dysymtabCmd) return;
    uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    struct nlist_64 *symtab = (struct nlist_64 *)(linkeditBase + symtabCmd->symoff);
    char *strtab = (char *)(linkeditBase + symtabCmd->stroff);
    uint32_t *indirectsym = (uint32_t *)(linkeditBase + dysymtabCmd->indirectsymoff);
    cmd = (struct load_command *)((uintptr_t)header + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            for (uint32_t s = 0; s < seg->nsects; s++) {
                struct section_64 *s64 = (struct section_64 *)((uintptr_t)seg + sizeof(struct segment_command_64)) + s;
                // sectname là char[16] không null-terminate khi đủ 16 ký tự
                // ("__la_symbol_ptr" = 16) -> phải strncmp, không strcmp
                BOOL isPtr = strncmp(s64->sectname, "__la_symbol_ptr", 16) == 0 ||
                             strncmp(s64->sectname, "__nl_symbol_ptr", 16) == 0 ||
                             strncmp(s64->sectname, "__got", 16) == 0;
                // chỉ __DATA (ghi được); __DATA_CONST/__got bị bảo vệ trên arm64e
                BOOL inData = strncmp(seg->segname, "__DATA", 16) == 0;
                if (!isPtr || !inData) continue;
                ZXRebindSection(rebindings, count, s64->size,
                                s64->reserved1, s64->addr, slide, symtab, strtab, indirectsym);
            }
        }
        cmd = (struct load_command *)((uintptr_t)cmd + cmd->cmdsize);
    }
}

static void ZXRebindImageAdded(const struct mach_header *h, intptr_t slide)
{
    ZXRebindImage(h, slide, gRebindings, gRebindingCount);
}

static void ZXRebindAll(void)
{
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        ZXRebindImage(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i),
                      gRebindings, gRebindingCount);
    }
    // nhận C function pointer, KHÔNG phải block
    _dyld_register_func_for_add_image(ZXRebindImageAdded);
}

// ---------------------------------------------------------------- tap context

typedef OSStatus (*AURenderProc)(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                 const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                 UInt32 inNumberFrames, AudioBufferList *ioData);

typedef struct ZXTap {
    AURenderProc orig;
    void *origRefCon;
    AudioUnit unit;
    AudioUnitScope scope;
    AudioUnitElement element;
    BOOL isRemote;      // YES = loa/đối phương, NO = mic
    double sampleRate;
    UInt32 channels;
    BOOL floatFmt;
    BOOL gotFormat;
} ZXTap;

static NSMutableArray *gTaps;
static pthread_mutex_t gTapsLock = PTHREAD_MUTEX_INITIALIZER;

// PCM đệm chờ ghi (int16 mono), theo hướng
static NSMutableData *gRemotePCM, *gLocalPCM;
static double gRemoteRate = 48000, gLocalRate = 48000;
static volatile BOOL gTapEnabled; // cache config cho RT thread
static pthread_mutex_t gPCMLock = PTHREAD_MUTEX_INITIALIZER;
static const NSUInteger kMaxPCMSamples = 48000 * 60 * 20; // ~20 phút mỗi chiều

// trạng thái file đang ghi
static NSFileHandle *gFile;
static NSString *gFilePath;
static uint64_t gFramesWritten;
static BOOL gRecording;
static NSTimeInterval gLastCallSeen;
static dispatch_source_t gWriterTimer;

static NSString *ZXRecordingsDir(void)
{
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"ZaloRecordCall"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static BOOL ZXConfigEnabled(void)
{
    return [ZXConfig boolForKey:ZXK_CALL_RECORD];
}

static BOOL ZXCallUIActive(void)
{
    // ZaloCallWindow là UIWindow riêng tồn tại suốt cuộc gọi (kể cả khi thu nhỏ).
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if ([NSStringFromClass(w.class) containsString:@"ZaloCall"]) return YES;
    }
    return NO;
}

static void ZXEnsureFormat(ZXTap *t)
{
    if (t->gotFormat) return;
    AudioStreamBasicDescription fmt;
    UInt32 sz = sizeof(fmt);
    OSStatus st = AudioUnitGetProperty(t->unit, kAudioUnitProperty_StreamFormat,
                                      t->scope, t->element, &fmt, &sz);
    if (st == noErr && fmt.mSampleRate > 0 && fmt.mChannelsPerFrame > 0) {
        t->sampleRate = fmt.mSampleRate;
        t->channels = fmt.mChannelsPerFrame;
        t->floatFmt = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    } else {
        t->sampleRate = 48000; t->channels = 1; t->floatFmt = YES;
    }
    t->gotFormat = YES;
    if (t->isRemote) gRemoteRate = t->sampleRate; else gLocalRate = t->sampleRate;
}

// convert buffer đầu tiên (kênh 0) -> int16 mono rồi append
static void ZXAppendPCM(ZXTap *t, AudioBufferList *ioData, UInt32 frames)
{
    AudioBuffer *buf = &ioData->mBuffers[0];
    if (!buf->mData || buf->mDataByteSize == 0 || frames == 0) return;
    NSUInteger bytesPerSample = t->floatFmt ? sizeof(float) : sizeof(int16_t);
    NSUInteger maxFrames = buf->mDataByteSize / bytesPerSample / MAX(1, t->channels);
    if (frames > maxFrames) frames = (UInt32)maxFrames;
    if (frames == 0) return;

    int16_t stackBuf[4096];
    int16_t *out = frames <= 4096 ? stackBuf : malloc(frames * sizeof(int16_t));
    if (t->floatFmt) {
        const float *f = (const float *)buf->mData;
        if (t->channels > 1) {
            // non-interleaved: buffer chỉ chứa 1 kênh -> lấy trực tiếp
            for (UInt32 i = 0; i < frames; i++) {
                float v = f[i]; if (v > 1) v = 1; if (v < -1) v = -1;
                out[i] = (int16_t)(v * 32767.0f);
            }
        } else {
            for (UInt32 i = 0; i < frames; i++) {
                float v = f[i]; if (v > 1) v = 1; if (v < -1) v = -1;
                out[i] = (int16_t)(v * 32767.0f);
            }
        }
    } else {
        const int16_t *s = (const int16_t *)buf->mData;
        if (t->channels > 1) {
            for (UInt32 i = 0; i < frames; i++) out[i] = s[i * t->channels]; // interleaved kênh 0
        } else {
            memcpy(out, s, frames * sizeof(int16_t));
        }
    }

    NSMutableData *dst = t->isRemote ? gRemotePCM : gLocalPCM;
    pthread_mutex_lock(&gPCMLock);
    if (dst.length / 2 + frames < kMaxPCMSamples) {
        [dst appendBytes:out length:frames * sizeof(int16_t)];
    }
    pthread_mutex_unlock(&gPCMLock);
    if (out != stackBuf) free(out);
}

static OSStatus ZXTapRender(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                            const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                            UInt32 inNumberFrames, AudioBufferList *ioData)
{
    ZXTap *t = (ZXTap *)inRefCon;
    OSStatus st = t->orig(t->origRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    if (st == noErr && ioData && ioData->mNumberBuffers > 0 && inNumberFrames > 0 && gTapEnabled) {
        @try {
            ZXEnsureFormat(t);
            ZXAppendPCM(t, ioData, inNumberFrames);
        } @catch (NSException *e) {}
    }
    return st;
}

static BOOL ZXIsCallbackProp(UInt32 prop)
{
    return prop == kAudioUnitProperty_SetRenderCallback ||
           prop == kAudioOutputUnitProperty_SetInputCallback;
}

static OSStatus (*orig_AudioUnitSetProperty)(AudioUnit, AudioUnitScope, AudioUnitElement,
                                             UInt32, const void *, UInt32);

static OSStatus ZXHookedAudioUnitSetProperty(AudioUnit unit, AudioUnitScope scope,
                                             AudioUnitElement element, UInt32 propID,
                                             const void *inData, UInt32 inDataSize)
{
    if (ZXIsCallbackProp(propID) && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
        AURenderCallbackStruct *cb = (AURenderCallbackStruct *)inData;
        if (cb->inputProc != (AURenderCallback)ZXTapRender) {
            ZXTap *t = calloc(1, sizeof(ZXTap));
            t->orig = (AURenderProc)cb->inputProc;
            t->origRefCon = cb->inputProcRefCon;
            t->unit = unit; t->scope = scope; t->element = element;
            t->sampleRate = 48000; t->channels = 1; t->floatFmt = YES;
            // SetInputCallback hoặc render callback scope Output = dữ liệu đẩy VÀO unit (loa/remote)
            // SetOutputCallback hoặc scope Input = dữ liệu mic
            if (propID == kAudioOutputUnitProperty_SetInputCallback ||
                (propID == kAudioUnitProperty_SetRenderCallback && scope == kAudioUnitScope_Output)) {
                t->isRemote = YES;
            } else {
                t->isRemote = NO;
            }
            AURenderCallbackStruct wrapped;
            wrapped.inputProc = (AURenderCallback)ZXTapRender;
            wrapped.inputProcRefCon = t; // malloc, sống suốt process
            OSStatus st = orig_AudioUnitSetProperty(unit, scope, element, propID, &wrapped, sizeof(wrapped));
            if (st == noErr) {
                pthread_mutex_lock(&gTapsLock);
                [gTaps addObject:[NSValue valueWithPointer:t]];
                pthread_mutex_unlock(&gTapsLock);
                return st;
            }
            free(t);
            return st;
        }
    }
    return orig_AudioUnitSetProperty(unit, scope, element, propID, inData, inDataSize);
}

// ---------------------------------------------------------------- WAV writer

static void ZXWriteWAVHeader(uint64_t dataBytes, uint32_t rate)
{
    uint8_t h[44] = {0};
    uint32_t byteRate = rate * 4;
    uint32_t blockAlign = 4;
    uint32_t riffSize = 36 + (uint32_t)dataBytes;
    uint32_t dsz = (uint32_t)dataBytes;
    uint32_t fmtSize = 16;
    uint16_t audioFmt = 1, channels = 2, bits = 16;
    memcpy(h + 0, "RIFF", 4);   memcpy(h + 4, &riffSize, 4);
    memcpy(h + 8, "WAVEfmt ", 8); memcpy(h + 16, &fmtSize, 4);
    memcpy(h + 20, &audioFmt, 2); memcpy(h + 22, &channels, 2);
    memcpy(h + 24, &rate, 4);  memcpy(h + 28, &byteRate, 4);
    memcpy(h + 32, &blockAlign, 2); memcpy(h + 34, &bits, 2);
    memcpy(h + 36, "data", 4); memcpy(h + 40, &dsz, 4);
    [gFile writeData:[NSData dataWithBytes:h length:44]];
}

static NSData *ZXResample(NSData *src, double srcRate, double dstRate)
{
    if (srcRate <= 0 || dstRate <= 0 || fabs(srcRate - dstRate) < 1) return src;
    const int16_t *s = (const int16_t *)src.bytes;
    NSUInteger n = src.length / 2;
    double ratio = srcRate / dstRate;
    NSUInteger outN = (NSUInteger)(n / ratio) + 2;
    NSMutableData *out = [NSMutableData dataWithLength:outN * 2];
    int16_t *o = (int16_t *)out.mutableBytes;
    double pos = 0;
    for (NSUInteger i = 0; i < outN; i++) {
        NSUInteger idx = (NSUInteger)pos;
        double frac = pos - idx;
        if (idx + 1 < n) {
            o[i] = (int16_t)(s[idx] * (1 - frac) + s[idx + 1] * frac);
        } else if (idx < n) {
            o[i] = s[idx];
        }
        pos += ratio;
    }
    return out;
}

static void ZXStartRecording(void)
{
    if (gRecording) return;
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *name = [NSString stringWithFormat:@"call_%@.wav", [f stringFromDate:[NSDate date]]];
    gFilePath = [[ZXRecordingsDir() stringByAppendingPathComponent:name] copy];
    gFile = [NSFileHandle fileHandleForWritingAtPath:gFilePath];
    if (!gFile) { ZXLog(@"callrec: cannot create %@", gFilePath); return; }
    ZXWriteWAVHeader(0, (uint32_t)gRemoteRate);
    gFramesWritten = 0;
    gRecording = YES;
    gLastCallSeen = [NSDate date].timeIntervalSince1970;
    ZXLog(@"callrec: recording -> %@", gFilePath);
}

static void ZXFlushAudio(void)
{
    if (!gRecording) return;
    NSData *remote, *local;
    pthread_mutex_lock(&gPCMLock);
    remote = [gRemotePCM copy]; [gRemotePCM setLength:0];
    local = [gLocalPCM copy]; [gLocalPCM setLength:0];
    pthread_mutex_unlock(&gPCMLock);
    if (remote.length == 0 && local.length == 0) return;

    double rate = gRemoteRate > 0 ? gRemoteRate : 48000;
    NSData *r = ZXResample(remote, gRemoteRate, rate);
    NSData *l = ZXResample(local, gLocalRate, rate);
    const int16_t *rp = (const int16_t *)r.bytes;
    const int16_t *lp = (const int16_t *)l.bytes;
    NSUInteger nr = r.length / 2, nl = l.length / 2, n = MAX(nr, nl);
    if (n == 0) return;
    NSMutableData *stereo = [NSMutableData dataWithLength:n * 4];
    int16_t *sp = (int16_t *)stereo.mutableBytes;
    for (NSUInteger i = 0; i < n; i++) {
        sp[i * 2]     = i < nr ? rp[i] : 0; // trái: đối phương
        sp[i * 2 + 1] = i < nl ? lp[i] : 0; // phải: mic
    }
    [gFile writeData:stereo];
    gFramesWritten += n;
}

static void ZXStopRecording(void)
{
    if (!gRecording) return;
    ZXFlushAudio();
    uint64_t dataBytes = gFramesWritten * 4;
    uint32_t rate = (uint32_t)gRemoteRate;
    [gFile seekToFileOffset:0];
    ZXWriteWAVHeader(dataBytes, rate);
    [gFile closeFile];
    gFile = nil; gRecording = NO;
    ZXLog(@"callrec: saved %@ (%llu frames)", gFilePath, (unsigned long long)gFramesWritten);
}

static void ZXWriterTick(void)
{
    @try {
        gTapEnabled = ZXConfigEnabled();
        if (!gTapEnabled) { if (gRecording) ZXStopRecording(); return; }
        BOOL active = ZXCallUIActive();
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (active) gLastCallSeen = now;
        if (!gRecording && active) {
            pthread_mutex_lock(&gPCMLock);
            BOOL has = gRemotePCM.length + gLocalPCM.length > 9600; // ~100ms @48k
            pthread_mutex_unlock(&gPCMLock);
            if (has) ZXStartRecording();
        } else if (!gRecording && !active) {
            // không có call UI (vd ghi tin thoại) -> vứt PCM cũ, tránh ghi nhầm
            pthread_mutex_lock(&gPCMLock);
            [gRemotePCM setLength:0]; [gLocalPCM setLength:0];
            pthread_mutex_unlock(&gPCMLock);
        }
        if (gRecording) {
            if (!active && now - gLastCallSeen > 8) ZXStopRecording();
            else ZXFlushAudio();
        }
    } @catch (NSException *e) {}
}

@implementation ZXCallRecorder

+ (NSString *)recordingsDir { return ZXRecordingsDir(); }

+ (void)install
{
    gRemotePCM = [NSMutableData data];
    gLocalPCM = [NSMutableData data];
    gTaps = [NSMutableArray new];

    gRebindings[0] = (struct ZXRebinding){ "AudioUnitSetProperty",
                                         (void *)ZXHookedAudioUnitSetProperty,
                                         (void **)&orig_AudioUnitSetProperty };
    gRebindingCount = 1;
    ZXRebindAll();
    ZXLog(@"callrec: installed (dir=%@)", ZXRecordingsDir());

    gWriterTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                          dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gWriterTimer, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                              100 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gWriterTimer, ^{ ZXWriterTick(); });
    dispatch_resume(gWriterTimer);

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillTerminateNotification
                                                      object:nil queue:nil
                                                  usingBlock:^(NSNotification *n) { ZXStopRecording(); }];
}

@end

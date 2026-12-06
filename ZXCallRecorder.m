// Ghi âm cuộc gọi Zalo: tap PCM từ AudioUnit render callback (WebRTC audio path),
// ghi stereo WAV (trái = giọng đối phương / loa, phải = mic) vào Documents/ZaloRecordCall/.
#import "ZXCallRecorder.h"
#import "ZXConfig.h"
#import "ZXLog.h"
#import <AudioToolbox/AudioUnit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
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
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

// ---------------------------------------------------------------- fishhook (minimal, all images)

struct ZXRebinding { const char *name; void *replacement; void **replaced; };

// file scope: block add_image capture con trỏ này sau khi install() return
static struct ZXRebinding gRebindings[2];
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

// DSP helpers trong rust/zxpcm (staticlib, build bằng cargo) — resample +
// interleave stereo chạy ngoài ObjC runtime cho nhẹ.
NSUInteger zx_resample_i16(const int16_t *src, NSUInteger n, double srcRate,
                           double dstRate, int16_t *dst, NSUInteger cap);
NSUInteger zx_interleave_stereo(const int16_t *r, NSUInteger nr,
                                const int16_t *l, NSUInteger nl,
                                int16_t *dst, NSUInteger cap);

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

// Post-render tap (port từ ZaloTool: AudioUnitAddRenderNotify trên mọi unit
// sau AudioUnitInitialize) — bắt PCM loa/remote sau khi unit render xong.
typedef struct ZXPostSlot {
    AudioUnit unit;
    double sampleRate;
    UInt32 channels;
    BOOL floatFmt;
    BOOL gotFormat;
} ZXPostSlot;

// AudioUnitAddRenderNotify runtime gọi theo AURenderNotify (5 tham số) dù
// header SDK khai báo AURenderCallback — sai signature = đọc con trỏ rác -> crash.
static OSStatus ZXPostRenderNotify(void *inRefCon, AudioUnit unit, UInt32 frames,
                                   const AudioTimeStamp *ts, AudioBufferList *ioData);
static OSStatus ZXHookedAudioUnitInitialize(AudioUnit unit);

static NSMutableArray *gTaps;
static pthread_mutex_t gTapsLock = PTHREAD_MUTEX_INITIALIZER;

// PCM đệm chờ ghi (int16 mono), theo hướng. Remote có 2 nguồn: post-render
// notify (loa, ưu tiên) và SetProperty tap (fallback khi post-render câm).
static NSMutableData *gRemotePCM, *gLocalPCM, *gRemoteTapPCM;
static double gRemoteRate = 48000, gLocalRate = 48000, gRemoteTapRate = 48000;
static volatile BOOL gTapEnabled; // cache config cho RT thread
static volatile BOOL gCallActive; // có call UI đang hiện (cho pre-roll)
static pthread_mutex_t gPCMLock = PTHREAD_MUTEX_INITIALIZER;
static const NSUInteger kMaxPCMSamples = 48000 * 60 * 20; // ~20 phút mỗi chiều

// trạng thái file đang ghi
static NSFileHandle *gFile;
static NSString *gFilePath;
static uint64_t gFramesWritten;
static volatile BOOL gRecording;
static NSTimeInterval gLastCallSeen;
static dispatch_source_t gWriterTimer;
static volatile int32_t gRecCmd; // 0 none, 1 start, 2 stop (set từ nút nổi)
static volatile NSTimeInterval gRecCmdTime; // hết hạn sau 5s nếu chưa thực hiện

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

// ---- CallKit call detection --------------------------------------------------
// Zalo báo cuộc gọi qua CallKit (CXProvider — ZaloTool hook reportNewIncomingCall
// là bằng chứng) nên CXCallObserver bắt được mọi call, kể cả khi class-name
// sniff trật. Observer phải tạo trên main thread -> lazy qua dispatch ở install.

@interface ZXCallKitObserver : NSObject <CXCallObserverDelegate> {
    CXCallObserver *_observer;
    NSMutableSet<CXCall *> *_calls;
    volatile BOOL _active; // đọc từ thread khác main -> không đọc _calls.count
}
+ (instancetype)shared;
- (BOOL)hasActiveCall;
@end

static ZXCallKitObserver *gKitObs;

@implementation ZXCallKitObserver

+ (instancetype)shared
{
    static ZXCallKitObserver *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [ZXCallKitObserver new];
        gKitObs = s;
    });
    return s;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _calls = [NSMutableSet new];
        _observer = [[CXCallObserver alloc] init];
        [_observer setDelegate:self queue:dispatch_get_main_queue()];
    }
    return self;
}

- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call
{
    if (call.hasEnded) [_calls removeObject:call];
    else [_calls addObject:call];
    _active = _calls.count > 0;
    ZXLog(@"callrec: CXCall end=%d conn=%d out=%d -> %lu active",
          call.hasEnded, call.hasConnected, call.isOutgoing,
          (unsigned long)_calls.count);
}

- (BOOL)hasActiveCall { return _active; }

@end

static BOOL ZXVCIsCall(UIViewController *vc)
{
    if (!vc) return NO;
    NSString *lc = NSStringFromClass(vc.class).lowercaseString;
    // "ZaloCall" là tên cũ; Zalo có thể đặt *Call*ViewController / *Voip*Call*...
    // -> chấp nhận mọi VC có "call" trong tên class, trừ recall/callback
    // ("recall"/"callback" đều chứa "call" -> false positive).
    if ([lc containsString:@"call"] && ![lc containsString:@"recall"] &&
        ![lc containsString:@"callback"]) return YES;
    if (ZXVCIsCall(vc.presentedViewController)) return YES;
    for (UIViewController *c in vc.childViewControllers)
        if (ZXVCIsCall(c)) return YES;
    return NO;
}

static BOOL ZXCallUIActive(void)
{
    // được gọi từ writer queue — UIKit chỉ được đụng trên main thread
    if (![NSThread isMainThread]) {
        __block BOOL r = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{ r = ZXCallUIActive(); });
        return r;
    }
    // Nguồn 1: CallKit — Zalo report call qua CXProvider nên CXCallObserver
    // bắt được kể cả khi UI class đổi tên.
    ZXCallKitObserver *kit = gKitObs;
    if (kit && kit.hasActiveCall) return YES;
    // Nguồn 2 (fallback): ZaloCallWindow là UIWindow riêng tồn tại suốt cuộc gọi
    // (kể cả khi thu nhỏ); một số màn call là presented VC trong window chính.
    // Nới detect: chấp nhận mọi window có "call" trong tên class.
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        NSString *wlc = NSStringFromClass(w.class).lowercaseString;
        if ([wlc containsString:@"call"] && ![wlc containsString:@"recall"] &&
            ![wlc containsString:@"callback"]) {
            static NSString *lastWin;
            if (![NSStringFromClass(w.class) isEqualToString:lastWin]) {
                lastWin = NSStringFromClass(w.class);
                ZXLog(@"callrec: call window = %@", lastWin);
            }
            return YES;
        }
        if (ZXVCIsCall(w.rootViewController)) return YES;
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
    // remote tap giờ chỉ là fallback -> rate riêng, không đè rate post-render
    if (t->isRemote) gRemoteTapRate = t->sampleRate; else gLocalRate = t->sampleRate;
}

// convert buffer đầu tiên (kênh 0) -> int16 mono rồi append vào dst
static void ZXAppendRaw(const void *data, NSUInteger byteSize, UInt32 frames,
                        UInt32 channels, BOOL floatFmt, NSMutableData *dst)
{
    if (!data || byteSize == 0 || frames == 0) return;
    NSUInteger bytesPerSample = floatFmt ? sizeof(float) : sizeof(int16_t);
    NSUInteger maxFrames = byteSize / bytesPerSample / MAX(1, channels);
    if (frames > maxFrames) frames = (UInt32)maxFrames;
    if (frames == 0) return;

    int16_t stackBuf[4096];
    int16_t *out = frames <= 4096 ? stackBuf : malloc(frames * sizeof(int16_t));
    if (floatFmt) {
        const float *f = (const float *)data;
        // non-interleaved: buffer chỉ chứa 1 kênh -> lấy trực tiếp
        for (UInt32 i = 0; i < frames; i++) {
            float v = f[i]; if (v > 1) v = 1; if (v < -1) v = -1;
            out[i] = (int16_t)(v * 32767.0f);
        }
    } else {
        const int16_t *s = (const int16_t *)data;
        if (channels > 1) {
            for (UInt32 i = 0; i < frames; i++) out[i] = s[i * channels]; // interleaved kênh 0
        } else {
            memcpy(out, s, frames * sizeof(int16_t));
        }
    }

    pthread_mutex_lock(&gPCMLock);
    if (dst.length / 2 + frames < kMaxPCMSamples) {
        [dst appendBytes:out length:frames * sizeof(int16_t)];
    }
    pthread_mutex_unlock(&gPCMLock);
    if (out != stackBuf) free(out);
}

static void ZXAppendPCM(ZXTap *t, AudioBufferList *ioData, UInt32 frames)
{
    AudioBuffer *buf = &ioData->mBuffers[0];
    if (!buf->mData || buf->mDataByteSize == 0 || frames == 0) return;
    NSMutableData *dst = t->isRemote ? gRemoteTapPCM : gLocalPCM;
    ZXAppendRaw(buf->mData, buf->mDataByteSize, frames, t->channels, t->floatFmt, dst);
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

// ---- post-render tap (port từ ZaloTool/BVN) ---------------------------------
// Mọi AudioUnit sau khi Initialize đều được gắn AudioUnitAddRenderNotify ->
// callback chạy SAU mỗi lần unit render, ioData là buffer vừa xuất ra (loa).
// Đây là nguồn remote chính; SetProperty tap chỉ còn làm fallback.

static void ZXPostEnsureFormat(ZXPostSlot *t)
{
    if (t->gotFormat) return;
    AudioStreamBasicDescription fmt;
    UInt32 sz = sizeof(fmt);
    // RemoteIO: output bus thường là element 1; thử 1 rồi fallback 0.
    OSStatus st = AudioUnitGetProperty(t->unit, kAudioUnitProperty_StreamFormat,
                                     kAudioUnitScope_Output, 1, &fmt, &sz);
    if (st != noErr || fmt.mSampleRate <= 0) {
        sz = sizeof(fmt);
        st = AudioUnitGetProperty(t->unit, kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Output, 0, &fmt, &sz);
    }
    if (st == noErr && fmt.mSampleRate > 0 && fmt.mChannelsPerFrame > 0) {
        t->sampleRate = fmt.mSampleRate;
        t->channels = fmt.mChannelsPerFrame;
        t->floatFmt = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    } else {
        t->sampleRate = 48000; t->channels = 1; t->floatFmt = YES;
    }
    t->gotFormat = YES;
    gRemoteRate = t->sampleRate;
}

static OSStatus ZXPostRenderNotify(void *inRefCon, AudioUnit unit, UInt32 frames,
                                   const AudioTimeStamp *ts, AudioBufferList *ioData)
{
    ZXPostSlot *t = (ZXPostSlot *)inRefCon;
    // chỉ gom PCM khi đang trong/cuộc gọi sắp ghi — tránh lock mutex trên mọi
    // AudioUnit của process (nhạc, thông báo...) khi không cần
    if (!t || !gTapEnabled || (!gCallActive && !gRecording) ||
        !ioData || ioData->mNumberBuffers == 0 || frames == 0)
        return noErr;
    @try {
        ZXPostEnsureFormat(t);
        ZXAppendRaw(ioData->mBuffers[0].mData, ioData->mBuffers[0].mDataByteSize,
                    frames, t->channels, t->floatFmt, gRemotePCM);
    } @catch (NSException *e) {}
    return noErr;
}

// AudioUnitInitialize có thể bị gọi lặp trên cùng unit -> dedupe, tránh
// notify trùng (PCM ghi 2 lần) và slot leak.
static NSMutableSet<NSValue *> *gNotifiedUnits;

static BOOL ZXPostClaimUnit(AudioUnit unit)
{
    NSValue *key = [NSValue valueWithPointer:(void *)unit];
    pthread_mutex_lock(&gTapsLock);
    BOOL isNew = ![gNotifiedUnits containsObject:key];
    if (isNew) {
        if (gNotifiedUnits.count < 512) [gNotifiedUnits addObject:key];
        else isNew = NO; // đầy -> bỏ qua unit mới, fallback tap vẫn còn
    }
    pthread_mutex_unlock(&gTapsLock);
    return isNew;
}

static OSStatus (*orig_AudioUnitInitialize)(AudioUnit);

static OSStatus ZXHookedAudioUnitInitialize(AudioUnit unit)
{
    OSStatus st = orig_AudioUnitInitialize(unit);
    if (st == noErr && unit != NULL && ZXPostClaimUnit(unit)) {
        ZXPostSlot *slot = calloc(1, sizeof(ZXPostSlot));
        slot->unit = unit;
        slot->sampleRate = 48000; slot->channels = 1; slot->floatFmt = YES;
        // notify slot sống suốt process cùng unit — không free
        if (AudioUnitAddRenderNotify(unit, (AURenderCallback)ZXPostRenderNotify, slot) != noErr)
            free(slot);
    }
    return st;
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
    NSUInteger cap = (NSUInteger)(n / ratio) + 2;
    NSMutableData *out = [NSMutableData dataWithLength:cap * 2];
    NSUInteger written = zx_resample_i16(s, n, srcRate, dstRate,
                                         (int16_t *)out.mutableBytes, cap);
    return written == cap ? out : [out subdataWithRange:NSMakeRange(0, written * 2)];
}

static void ZXStartRecording(void)
{
    if (gRecording) return;
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *name = [NSString stringWithFormat:@"call_%@.wav", [f stringFromDate:[NSDate date]]];
    gFilePath = [[ZXRecordingsDir() stringByAppendingPathComponent:name] copy];
    // fileHandleForWritingAtPath trả nil nếu file chưa tồn tại — tạo trước bằng
    // POSIX open(O_CREAT|O_TRUNC) cho chắc (createFileAtPath có lúc fail lặng).
    int fd = open(gFilePath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) close(fd);
    else ZXLog(@"callrec: open() failed errno=%d path=%@", errno, gFilePath);
    gFile = [NSFileHandle fileHandleForWritingAtPath:gFilePath];
    if (!gFile) { ZXLog(@"callrec: cannot create %@ (errno=%d)", gFilePath, errno); return; }
    ZXWriteWAVHeader(0, (uint32_t)gRemoteRate);
    gFramesWritten = 0;
    gRecording = YES;
    gLastCallSeen = [NSDate date].timeIntervalSince1970;
    ZXLog(@"callrec: recording -> %@", gFilePath);
}

static void ZXFlushAudio(void)
{
    if (!gRecording) return;
    NSMutableData *remoteBuf, *local;
    double remoteRate;
    pthread_mutex_lock(&gPCMLock);
    // remote ưu tiên post-render (loa); câm thì fallback SetProperty tap
    BOOL post = gRemotePCM.length > 0;
    remoteBuf = [(post ? gRemotePCM : gRemoteTapPCM) copy];
    local = [gLocalPCM copy];
    [gRemotePCM setLength:0]; [gRemoteTapPCM setLength:0]; [gLocalPCM setLength:0];
    pthread_mutex_unlock(&gPCMLock);
    if (remoteBuf.length == 0 && local.length == 0) return;
    remoteRate = post ? gRemoteRate : gRemoteTapRate;

    double rate = remoteRate > 0 ? remoteRate : 48000;
    NSData *r = ZXResample(remoteBuf, remoteRate, rate);
    NSData *l = ZXResample(local, gLocalRate, rate);
    const int16_t *rp = (const int16_t *)r.bytes;
    const int16_t *lp = (const int16_t *)l.bytes;
    NSUInteger nr = r.length / 2, nl = l.length / 2, n = MAX(nr, nl);
    if (n == 0) return;
    NSMutableData *stereo = [NSMutableData dataWithLength:n * 4];
    NSUInteger written = zx_interleave_stereo(rp, nr, lp, nl,
                                              (int16_t *)stereo.mutableBytes, n * 2);
    if (written < n) [stereo setLength:written * 4];
    [gFile writeData:stereo];
    gFramesWritten += written;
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

// ---------------------------------------------------------------- floating record button
// Cùng pattern ZXBubble: UIWindow nhỏ + gesture recognizer trên root.view.

@interface ZXRecBtnHost : NSObject
+ (void)onTap:(UITapGestureRecognizer *)g;
+ (void)onPan:(UIPanGestureRecognizer *)g;
@end

static UIWindow *gRecWin;
static UIView *gRecCircle;
static UIImageView *gRecIcon;
static BOOL gRecUIVisible;
static BOOL gRecUIState;
static BOOL gRecUIStateValid;
static CGRect ZXScreenBounds(void);

@implementation ZXRecBtnHost

+ (void)onTap:(UITapGestureRecognizer *)g
{
    gRecCmd = gRecording ? 2 : 1;
    gRecCmdTime = [NSDate date].timeIntervalSince1970;
}

+ (void)onPan:(UIPanGestureRecognizer *)g
{
    if (!gRecWin) return;
    CGPoint t = [g translationInView:gRecWin];
    [g setTranslation:CGPointZero inView:gRecWin];
    CGRect f = gRecWin.frame;
    CGRect b = ZXScreenBounds();
    f.origin.x = MAX(0, MIN(b.size.width - f.size.width, f.origin.x + t.x));
    f.origin.y = MAX(0, MIN(b.size.height - f.size.height, f.origin.y + t.y));
    gRecWin.frame = f;
}

@end

static void ZXApplyRecUI(BOOL visible, BOOL rec)
{
    if (!visible) {
        if (gRecWin) gRecWin.hidden = YES;
        return;
    }
    if (!gRecWin) {
        CGFloat size = 56;
        UIWindow *w = nil;
        CGRect b = ZXScreenBounds();
        CGRect frame = CGRectMake(b.size.width - size - 12, 56, size, size);
        if (@available(iOS 13.0, *)) {
            UIWindowScene *sc = nil;
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]] &&
                    ((UIWindowScene *)s).activationState == UISceneActivationStateForegroundActive) {
                    sc = (UIWindowScene *)s; break;
                }
            }
            w = sc ? [[UIWindow alloc] initWithWindowScene:sc] : [[UIWindow alloc] initWithFrame:frame];
        } else {
            w = [[UIWindow alloc] initWithFrame:frame];
        }
        w.frame = frame;
        w.windowLevel = UIWindowLevelAlert + 120;
        w.backgroundColor = UIColor.clearColor;
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        w.rootViewController = root;

        UIView *circle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
        circle.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.85];
        circle.layer.cornerRadius = size / 2;
        circle.layer.borderWidth = 1.5;
        circle.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        circle.layer.shadowColor = UIColor.blackColor.CGColor;
        circle.layer.shadowOpacity = 0.3;
        circle.layer.shadowRadius = 4;
        circle.layer.shadowOffset = CGSizeMake(0, 2);

        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectInset(circle.bounds, 15, 15)];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.tintColor = UIColor.whiteColor;
        iv.image = [UIImage systemImageNamed:@"mic.fill"];
        iv.userInteractionEnabled = NO;
        [circle addSubview:iv];
        gRecIcon = iv;
        gRecCircle = circle;
        [root.view addSubview:circle];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:[ZXRecBtnHost class] action:@selector(onTap:)];
        [root.view addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:[ZXRecBtnHost class] action:@selector(onPan:)];
        [root.view addGestureRecognizer:pan];

        gRecWin = w;
    }
    gRecWin.hidden = NO;
    if (rec != gRecUIState || !gRecUIStateValid) {
        gRecUIState = rec;
        gRecUIStateValid = YES;
        if (rec) {
            gRecCircle.backgroundColor = [UIColor colorWithRed:0.85 green:0.1 blue:0.1 alpha:0.9];
            gRecIcon.image = [UIImage systemImageNamed:@"stop.fill"];
        } else {
            gRecCircle.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.85];
            gRecIcon.image = [UIImage systemImageNamed:@"mic.fill"];
        }
    }
}

static CGRect ZXScreenBounds(void)
{
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] &&
                ((UIWindowScene *)s).activationState == UISceneActivationStateForegroundActive)
                return ((UIWindowScene *)s).coordinateSpace.bounds;
        }
    }
    return UIScreen.mainScreen.bounds;
}

// gọi từ writer thread; chỉ dispatch khi trạng thái hiển thị/icon đổi
static void ZXSyncRecUI(BOOL visible)
{
    BOOL st = gRecording;
    if (visible == gRecUIVisible && gRecUIStateValid && st == gRecUIState) return;
    gRecUIVisible = visible;
    dispatch_async(dispatch_get_main_queue(), ^{ ZXApplyRecUI(visible, st); });
}

// giữ tối đa ~2 giây PCM trước khi bắt đầu ghi (pre-roll)
static void ZXCapPCM(NSMutableData *d, NSUInteger maxBytes)
{
    if (d.length > maxBytes) {
        NSData *tail = [d subdataWithRange:NSMakeRange(d.length - maxBytes, maxBytes)];
        [d setData:tail];
    }
}

static void ZXWriterTick(void)
{
    @try {
        gTapEnabled = ZXConfigEnabled();
        if (!gTapEnabled) {
            if (gRecording) ZXStopRecording();
            ZXSyncRecUI(NO);
            return;
        }
        BOOL active = ZXCallUIActive();
        gCallActive = active;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (active) gLastCallSeen = now;

        int cmd = gRecCmd;
        // không nuốt lệnh khi call UI flicker; hết hạn sau 5s
        if (cmd && now - gRecCmdTime > 5) { gRecCmd = 0; cmd = 0; }
        if (cmd == 1 && !gRecording && active) { gRecCmd = 0; ZXStartRecording(); }
        else if (cmd == 2 && gRecording) { gRecCmd = 0; ZXStopRecording(); }

        if (!gRecording && active) {
            // chưa ghi: chỉ giữ pre-roll ~2s, không tự động ghi
            pthread_mutex_lock(&gPCMLock);
            NSUInteger cap = (NSUInteger)(gRemoteRate * 2 * 2);
            ZXCapPCM(gRemotePCM, cap);
            ZXCapPCM(gRemoteTapPCM, cap);
            ZXCapPCM(gLocalPCM, cap);
            pthread_mutex_unlock(&gPCMLock);
        } else if (!gRecording && !active) {
            // không có call UI (vd ghi tin thoại) -> vứt PCM cũ, tránh ghi nhầm
            pthread_mutex_lock(&gPCMLock);
            [gRemotePCM setLength:0]; [gRemoteTapPCM setLength:0]; [gLocalPCM setLength:0];
            pthread_mutex_unlock(&gPCMLock);
        }
        if (gRecording) {
            if (!active && now - gLastCallSeen > 8) ZXStopRecording();
            else ZXFlushAudio();
        }
        ZXSyncRecUI(gTapEnabled && active);
    } @catch (NSException *e) {}
}

@implementation ZXCallRecorder

+ (NSString *)recordingsDir { return ZXRecordingsDir(); }

+ (void)install
{
    gRemotePCM = [NSMutableData data];
    gLocalPCM = [NSMutableData data];
    gRemoteTapPCM = [NSMutableData data];
    gTaps = [NSMutableArray new];
    gNotifiedUnits = [NSMutableSet new];

    gRebindings[0] = (struct ZXRebinding){ "AudioUnitSetProperty",
                                         (void *)ZXHookedAudioUnitSetProperty,
                                         (void **)&orig_AudioUnitSetProperty };
    gRebindings[1] = (struct ZXRebinding){ "AudioUnitInitialize",
                                         (void *)ZXHookedAudioUnitInitialize,
                                         (void **)&orig_AudioUnitInitialize };
    gRebindingCount = 2;
    ZXRebindAll();
    ZXLog(@"callrec: installed (dir=%@)", ZXRecordingsDir());

    // CallKit observer phải tạo trên main thread
    dispatch_async(dispatch_get_main_queue(), ^{ [ZXCallKitObserver shared]; });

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

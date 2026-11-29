#import <Foundation/Foundation.h>

@interface ZXCallRecorder : NSObject
+ (void)install;
/// Documents/ZaloRecordCall (created on demand)
+ (NSString *)recordingsDir;
@end

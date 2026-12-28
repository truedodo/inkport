#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
NSArray * _Nullable InkReadPaper(NSString *bundlePath, NSString *snapshotRoot, NSError **error);
void * _Nullable InkCreatePaperContext(NSString *bundlePath, NSString *snapshotRoot, NSError **error);
NS_ASSUME_NONNULL_END
